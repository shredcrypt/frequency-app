package engine

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"frequency/core/internal/ai"
)

// runGenerate is the OpenRouter call. Tests swap it so a draft check never touches the network.
var runGenerate = ai.Generate

// freeAllowance reads today's free requests left; tests swap it.
var freeAllowance = ai.FreeAllowance

const (
	aiAllowanceEvery = 15 * time.Minute
	// Below this many free requests left today, one model answers instead of several.
	aiAllowanceLow = 120
)

// aiLowMark is how many free requests left count as "nearly used up": 120 of 1000, and the same
// share of a smaller daily allowance (6 of 50), so a small account still gets checked drafts.
func aiLowMark(limit int) int {
	if limit > 0 && limit*12/100 < aiAllowanceLow {
		return limit * 12 / 100
	}
	return aiAllowanceLow
}

// aiWave is how many models answer this draft: the setting (default 2, capped at 2 to stay well
// inside free per-minute rate limits), or 1 when today's free allowance is nearly used up.
func (e *Engine) aiWave(key string, cfg ai.Config) (int, string) {
	wave := cfg.Answers
	if wave <= 0 || wave > 2 {
		wave = 2
	}
	e.ai.allowMu.Lock()
	left, limit, ok, at := e.ai.allowLeft, e.ai.allowLimit, e.ai.allowOK, e.ai.allowAt
	now := time.Now()
	stale := now.Sub(at) > aiAllowanceEvery
	if !at.IsZero() && at.UTC().YearDay() != now.UTC().YearDay() {
		stale, ok = true, false // counted before midnight UTC: the free requests are back since
	}
	if stale {
		e.ai.allowAt = time.Now() // one refresh at a time
	}
	e.ai.allowMu.Unlock()
	if stale && key != "" {
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()
			l, limit, ok := freeAllowance(ctx, key)
			e.ai.allowMu.Lock()
			e.ai.allowLeft, e.ai.allowLimit, e.ai.allowOK = l, limit, ok
			e.ai.allowMu.Unlock()
			if ok {
				slog.Info("ai free allowance", "left", l, "limit", limit)
			}
		}()
	}
	if ok && left < aiLowMark(limit) {
		return 1, "allowance_low" // also skips photo descriptions, whatever the setting
	}
	return wave, ""
}

// The draft reads the whole current conversation: newest first, it keeps going while messages
// are less than aiContextGap apart (one conversation), always at least the configured number
// (so a new conversation still sees what came before), and never more than aiContextCap.
const (
	aiContextCap = 250
	aiContextGap = 6 * time.Hour
)

// aiContextKeep returns how many of n messages (newest first, tsAt gives each one's time in ms) to read.
func aiContextKeep(floor, n int, tsAt func(int) int64) int {
	if floor <= 0 {
		floor = 50
	}
	conv := min(n, 1)
	for conv < n && conv < aiContextCap {
		if time.Duration(tsAt(conv-1)-tsAt(conv))*time.Millisecond > aiContextGap {
			break
		}
		conv++
	}
	return min(n, aiContextCap, max(floor, conv))
}

// aiIncomingDebounce waits out a single message briefly; aiBurstDebounce extends the wait when
// multiple messages arrive rapidly (or a draft is already in flight) so bursts share one draft.
var (
	aiIncomingDebounce = 650 * time.Millisecond
	aiBurstDebounce    = 3500 * time.Millisecond
	aiBurstWindow      = 8 * time.Second
)

type aiState struct {
	// Free requests left today, read from OpenRouter at most every aiAllowanceEvery.
	allowMu   sync.Mutex
	allowLeft int
	// allowLimit is today's whole free allowance (1000, or 50 on an account without credits).
	allowLimit int
	allowOK    bool
	allowAt    time.Time
	mu         sync.Mutex
	timers     map[int64]*time.Timer
	// timerDue is when each chat's waiting draft starts (the app asks, so it doesn't start a second one).
	timerDue     map[int64]time.Time
	lastIncoming map[int64]time.Time
	// runs is the draft being written for each chat; a newer one stops it (see aiStartRun).
	runs      map[int64]*aiRun
	runSeq    uint64
	cachedCfg      *ai.Config
	cachedPersona  *aiPersona
	personaGen     uint64
	cachedContacts []aiContact
	contactsLoaded bool
	contactsGen    uint64
	hasKey         atomic.Bool
	acctNet        map[int64]string
	// queue: drafts across chats take turns (see aiqueue.go).
	queue aiQueue
	// retries: a failed draft asked again at its time (see airetry.go). Under mu.
	retries   map[int64]*aiRetry
	retryLoop bool
}

func (e *Engine) aiInvalidate() {
	e.ai.mu.Lock()
	e.ai.cachedCfg = nil
	e.ai.mu.Unlock()
}

func (e *Engine) aiInvalidatePersona() {
	e.ai.mu.Lock()
	e.ai.cachedPersona = nil
	e.ai.personaGen++
	e.ai.mu.Unlock()
}

func (e *Engine) aiInvalidateContacts() {
	e.ai.mu.Lock()
	e.ai.cachedContacts = nil
	e.ai.contactsLoaded = false
	e.ai.contactsGen++
	e.ai.mu.Unlock()
}

func (e *Engine) aiConfig(ctx context.Context) ai.Config {
	e.ai.mu.Lock()
	if e.ai.cachedCfg != nil {
		cfg := *e.ai.cachedCfg
		e.ai.mu.Unlock()
		return cfg
	}
	e.ai.mu.Unlock()

	cfg := ai.DefaultConfig()
	hadSaved := false
	if v, ok, _ := e.store.Setting(ctx, "ai.config"); ok {
		hadSaved = true
		_ = json.Unmarshal([]byte(v), &cfg)
	}
	if migrated, changed := ai.MigrateRetiredModels(cfg.Models); changed {
		cfg.Models = migrated
		if hadSaved {
			if b, err := json.Marshal(cfg); err == nil {
				_ = e.store.SetSetting(ctx, "ai.config", string(b))
				slog.Info("ai config migrated retired free models", "models", cfg.Models)
			}
		}
	}
	if len(cfg.Networks) == 0 {
		cfg.Networks = []string{"signal"}
	}
	if cfg.Context <= 0 {
		cfg.Context = 50
	}
	e.ai.mu.Lock()
	copyCfg := cfg
	e.ai.cachedCfg = &copyCfg
	e.ai.mu.Unlock()
	return cfg
}

func (e *Engine) aiInit() {
	_, _ = e.store.DB.Exec(`CREATE TABLE IF NOT EXISTS ai_drafts (
		chat_id INTEGER PRIMARY KEY, text TEXT NOT NULL, model TEXT NOT NULL,
		for_message INTEGER NOT NULL, created_at INTEGER NOT NULL)`)
	if _, err := e.store.DB.Exec(`CREATE TABLE IF NOT EXISTS ai_feedback (
		id INTEGER PRIMARY KEY AUTOINCREMENT,
		chat_id INTEGER NOT NULL,
		network TEXT NOT NULL,
		drafted TEXT NOT NULL,
		sent TEXT NOT NULL,
		created_at INTEGER NOT NULL)`); err != nil {
		slog.Warn("ai feedback table", "err", err)
	}
	if _, err := e.store.DB.Exec(`ALTER TABLE ai_drafts ADD COLUMN options_json TEXT NOT NULL DEFAULT '[]'`); err != nil &&
		!strings.Contains(err.Error(), "duplicate column") {
		slog.Warn("ai drafts options column", "err", err)
	}
	for _, col := range []string{`checked INTEGER NOT NULL DEFAULT 0`, `check_problem TEXT NOT NULL DEFAULT ''`, `based_on INTEGER NOT NULL DEFAULT 0`, `based_mark INTEGER NOT NULL DEFAULT -1`} {
		if _, err := e.store.DB.Exec(`ALTER TABLE ai_drafts ADD COLUMN ` + col); err != nil && !strings.Contains(err.Error(), "duplicate column") {
			slog.Warn("ai drafts check column", "col", col, "err", err)
		}
	}
	if _, err := e.store.DB.Exec(`CREATE INDEX IF NOT EXISTS ai_feedback_chat ON ai_feedback (chat_id, created_at DESC)`); err != nil {
		slog.Warn("ai feedback chat index", "err", err)
	}
	if _, err := e.store.DB.Exec(`CREATE INDEX IF NOT EXISTS ai_feedback_network ON ai_feedback (network, created_at DESC)`); err != nil {
		slog.Warn("ai feedback network index", "err", err)
	}
	if key, _ := e.store.Secret(context.Background(), 0, "openrouter_key"); key != "" {
		e.ai.hasKey.Store(true)
	}
	_ = e.aiConfig(context.Background())
	e.aiBackupsLoad(context.Background())
	e.aiEventsInit(context.Background())
}

func (e *Engine) aiShouldDraft(accountID int64) bool {
	if !e.ai.hasKey.Load() {
		return false
	}
	cfg := e.aiConfig(context.Background())
	if !cfg.Enabled {
		return false
	}
	net := e.networkOf(context.Background(), accountID)
	return net != "" && contains(cfg.Networks, net)
}

const aiQuietChat = "the chat is muted, low priority or archived"

// aiAutoBlocked says why automatic drafts don't cover this chat ("" when they do): turned off, its
// app not one AI drafts are on for, or a muted, low-priority or archived chat (one that
// stays archived when a message comes): the free requests are few, and go to the chats you answer.
// Opening one (or New draft) still writes one. accountID 0: read from the chat.
func (e *Engine) aiAutoBlocked(ctx context.Context, chatID, accountID int64) string {
	cfg := e.aiConfig(ctx)
	if !cfg.Enabled {
		return "automatic drafts are off"
	}
	var acct, muted, low, archived int64
	if err := e.store.DB.QueryRowContext(ctx, `SELECT account_id, muted_until, low_priority, archived FROM chats WHERE id = ?`, chatID).Scan(&acct, &muted, &low, &archived); err != nil {
		slog.Warn("ai draft: couldn't read the chat", "chat", chatID, "err", err)
		return "" // not knowing is no reason to leave a message without a draft
	}
	if accountID == 0 {
		accountID = acct
	}
	if !contains(cfg.Networks, e.networkOf(ctx, accountID)) {
		return "its app isn't one AI drafts are on for"
	}
	if muted == -1 || muted > time.Now().UnixMilli() || low != 0 || archived != 0 {
		return aiQuietChat
	}
	return ""
}

// onIncoming schedules a draft for a new incoming message (debounced so a burst gets one draft).
func (e *Engine) onIncoming(accountID, chatID, messageID int64) {
	ctx := context.Background()
	cfg := e.aiConfig(ctx)
	if !e.ai.hasKey.Load() {
		return
	}
	if why := e.aiAutoBlocked(ctx, chatID, accountID); why != "" {
		if why == aiQuietChat {
			slog.Info("ai draft not started: "+why, "chat", chatID)
		}
		return
	}
	// The app shows "drafting" from now on, whatever the chat looks like there (open, muted, in a
	// card). Every start ends in ai_draft or ai_error, from this run or the one that replaces it.
	_ = e.ui.Emit("ai_drafting", map[string]any{"chat_id": chatID, "for_message": messageID})
	e.ai.mu.Lock()
	if e.ai.timers == nil {
		e.ai.timers = map[int64]*time.Timer{}
		e.ai.timerDue = map[int64]time.Time{}
		e.ai.lastIncoming = map[int64]time.Time{}
	}
	now := time.Now()
	wait := aiIncomingDebounce
	if e.ai.timers[chatID] != nil || e.ai.runs[chatID] != nil || (!e.ai.lastIncoming[chatID].IsZero() && now.Sub(e.ai.lastIncoming[chatID]) <= aiBurstWindow) {
		wait = aiBurstDebounce
	}
	e.ai.lastIncoming[chatID] = now
	e.ai.timerDue[chatID] = now.Add(wait)
	if t := e.ai.timers[chatID]; t != nil {
		t.Stop()
	}
	e.ai.timers[chatID] = time.AfterFunc(wait, func() {
		defer func() { // this wait is over (a newer message's wait stays)
			e.ai.mu.Lock()
			if !time.Now().Before(e.ai.timerDue[chatID]) {
				delete(e.ai.timerDue, chatID)
				delete(e.ai.timers, chatID)
			}
			e.ai.mu.Unlock()
		}()
		if _, err := e.draftNow(context.Background(), chatID, cfg.Popup, "", "", "auto"); errors.Is(err, errAIDraftReplaced) || errors.Is(err, errAIDraftMovedOn) {
			return // logged; a newer draft for this chat is on its way, or the chat no longer needs this one
		} else if err != nil {
			e.aiFailed(chatID, err, aiRequest{popup: cfg.Popup, trigger: "auto"})
		}
	})
	e.ai.mu.Unlock()
}

// aiFailed tells the app why there is no draft: the reason in plain words, when one can work again,
// and whether a key is missing. What each model said goes to the log.
// A failure that time fixes is asked again by the engine itself (airetry.go): "retrying" says so.
func (e *Engine) aiFailed(chatID int64, err error, req aiRequest) {
	var plain *ai.Failure
	shown := err.Error()
	if !errors.As(err, &plain) && !errors.Is(err, errNothingToReply) {
		// Not the AI's: something on this Mac (the chat couldn't be read). Plain words on the card,
		// what happened in the log.
		shown = "The draft couldn't be written because this chat couldn't be read on the Mac. Ask for a new draft to try again."
	}
	text := []rune(shown)
	if len(text) > 0 {
		text[0] = unicode.ToUpper(text[0])
	}
	ev := map[string]any{"chat_id": chatID, "error": string(text)}
	detail, logged := "", ai.LogSafe(err)
	var f *ai.Failure
	if errors.As(err, &f) {
		logged = f.LogText()
		detail = ai.LogSafe(f)
		ev["private"] = f.Private
		ev["needs_key"] = f.NeedsKey
		ev["reason"] = f.Reason
		if !f.RetryAt.IsZero() {
			ev["retry_at"] = f.RetryAt.UnixMilli()
		}
		ev["retrying"] = e.aiScheduleRetry(chatID, f, req)
	}
	slog.Warn("ai draft", "chat", chatID, "err", logged, "detail", detail)
	_ = e.ui.Emit("ai_error", ev)
}

func contains(l []string, v string) bool {
	for _, x := range l {
		if x == v {
			return true
		}
	}
	return false
}

// A draft that answers a moment that has passed is dropped with one of these: a newer draft for
// the same chat started (that one will report), or a message came in while it was written.
var (
	errAIDraftReplaced = errors.New("replaced by a newer draft for this chat")
	errNothingToReply  = errors.New("nothing to reply to yet")
	// errAIDraftBlocked: asked for in place of the engine, for a chat automatic drafts don't cover.
	errAIDraftBlocked = errors.New("automatic drafts don't cover this chat")
	errAIDraftMovedOn = errors.New("the chat moved on while this draft was written")
)

type aiRun struct {
	id       uint64
	cancel   context.CancelFunc
	replaced atomic.Bool
}

// aiStartRun makes this the chat's only draft in progress: an older one still running is stopped,
// so a slow answer to an earlier message can never land on top of a newer one.
func (e *Engine) aiStartRun(ctx context.Context, chatID int64) (context.Context, *aiRun, func()) {
	rctx, cancel := context.WithCancel(ctx)
	e.ai.mu.Lock()
	if e.ai.runs == nil {
		e.ai.runs = map[int64]*aiRun{}
	}
	if old := e.ai.runs[chatID]; old != nil {
		old.replaced.Store(true)
		old.cancel()
	}
	e.aiStopRetry(chatID) // this run is the newer ask
	e.ai.runSeq++
	run := &aiRun{id: e.ai.runSeq, cancel: cancel}
	e.ai.runs[chatID] = run
	e.ai.mu.Unlock()
	return rctx, run, func() {
		cancel()
		e.ai.mu.Lock()
		if e.ai.runs[chatID] == run {
			delete(e.ai.runs, chatID)
		}
		e.ai.mu.Unlock()
	}
}

// aiBusy lists the chats that have a draft being written, or about to start after their message.
func (e *Engine) aiBusy(ids []int64) []int64 {
	out := []int64{}
	now := time.Now()
	e.ai.mu.Lock()
	defer e.ai.mu.Unlock()
	for _, id := range ids {
		if e.ai.runs[id] != nil || now.Before(e.ai.timerDue[id].Add(250*time.Millisecond)) {
			out = append(out, id)
		}
	}
	return out
}

// aiNewestMessage is the moment a chat is at: the id of its newest message (theirs or mine; 0 =
// none) and a mark that changes when one of their last messages is edited or unsent (the last edit's
// time and how many are gone). The app asks the same question (AIDrafts.newest): a draft written for
// another moment is never shown.
func (e *Engine) aiNewestMessage(ctx context.Context, chatID int64) (id, mark int64, err error) {
	err = e.store.DB.QueryRowContext(ctx, `SELECT id, (SELECT IFNULL(MAX(CASE WHEN deleted = 0 THEN edited_ts END), 0) * 100 + IFNULL(SUM(deleted != 0), 0) FROM
			(SELECT edited_ts, deleted, is_from_me FROM messages WHERE chat_id = ? ORDER BY ts DESC, id DESC LIMIT 30) WHERE is_from_me = 0)
		FROM messages WHERE chat_id = ? AND deleted = 0 AND NOT (is_from_me != 0 AND status = 'failed') ORDER BY ts DESC, id DESC LIMIT 1`, chatID, chatID).Scan(&id, &mark)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, 0, nil
	}
	return id, mark, err
}

func (e *Engine) draftNow(ctx context.Context, chatID int64, popup bool, tone, currentDraft, trigger string) (ai.Draft, error) {
	ctx, run, done := e.aiStartRun(ctx, chatID)
	defer done()
	// The app asks for "new messages" in place of the engine: never for a chat automatic drafts don't
	// cover (muted, archived, its app off). Asking yourself (opening it, New draft) always works.
	if trigger == "new_messages" {
		if why := e.aiAutoBlocked(ctx, chatID, 0); why != "" {
			slog.Info("ai draft not started", "chat", chatID, "trigger", trigger, "why", why)
			_ = e.ui.Emit("ai_error", map[string]any{"chat_id": chatID, "error": errAIDraftMovedOn.Error(), "dropped": true, "blocked": true})
			return ai.Draft{}, errAIDraftBlocked
		}
	}
	// Its turn first (drafts across chats take turns); a newer draft for this chat ends the wait.
	waited := e.ai.queue.queued() > 0 || e.ai.queue.full()
	if waited { // other chats' drafts first: the app waits without counting this as no answer
		_ = e.ui.Emit("ai_drafting", map[string]any{"chat_id": chatID, "queued": true})
	}
	release, err := e.ai.queue.acquire(ctx, trigger != "auto" && trigger != "new_messages", chatID)
	if err != nil {
		if run.replaced.Load() {
			return ai.Draft{}, errAIDraftReplaced
		}
		return ai.Draft{}, err
	}
	defer release()
	if waited { // its turn came: the app's "no answer" clock starts now, not when it joined the line
		slog.Info("ai draft's turn came", "chat", chatID)
		_ = e.ui.Emit("ai_drafting", map[string]any{"chat_id": chatID})
	}
	started := time.Now() // what the draft was written for: the chat and the clock as they were then
	runCtx := ctx
	// Saving and recording use a context that a newer run can't stop halfway.
	ctx = context.WithoutCancel(ctx)
	cfg := e.aiConfig(ctx)
	key, _ := e.store.Secret(ctx, 0, "openrouter_key")
	chat, err := e.store.Chat(ctx, chatID)
	if err != nil {
		return ai.Draft{}, err
	}
	net := e.networkOf(ctx, chat.AccountID)
	// Read before the messages: a change that comes in between makes this draft out of date, never the
	// other way round.
	_, basedMark, err := e.aiNewestMessage(ctx, chatID)
	if err != nil {
		return ai.Draft{}, err
	}
	rows, err := e.store.DB.QueryContext(ctx, `
		SELECT id, is_from_me, sender_name, body, kind, ts FROM messages
		WHERE chat_id = ? AND deleted = 0 AND NOT (is_from_me != 0 AND status = 'failed') ORDER BY ts DESC, id DESC LIMIT ?`, chatID, aiContextCap+1)
	if err != nil {
		return ai.Draft{}, err
	}
	defer rows.Close()
	type row struct {
		id, ts       int64
		fromMe       bool
		sender, body string
		kind         string
	}
	var list []row
	skipped := 0
	for rows.Next() {
		var r row
		if err := rows.Scan(&r.id, &r.fromMe, &r.sender, &r.body, &r.kind, &r.ts); err != nil {
			skipped++
			continue
		}
		list = append(list, r)
	}
	if err := rows.Err(); err != nil {
		// Part of the chat is no ground for a draft that has to fit all of it.
		return ai.Draft{}, fmt.Errorf("the chat couldn't be read in full: %w", err)
	}
	rows.Close()
	if skipped > 0 {
		slog.Warn("ai draft: messages couldn't be read and are left out", "chat", chatID, "skipped", skipped)
	}
	keep := aiContextKeep(cfg.Context, len(list), func(i int) int64 { return list[i].ts })
	historyTrimmed := len(list) > keep || skipped > 0
	list = list[:keep]
	// Every clock in the prompt is in the zone set in ai.persona, or this Mac's own when none is set.
	loc := time.Local
	if tz := e.aiPersona(ctx).TZ; tz == "" {
		// nothing set: this Mac's zone
	} else if l, err := time.LoadLocation(tz); err != nil {
		slog.Warn("ai persona time zone unknown; using this Mac's", "tz", tz, "err", err)
	} else {
		loc = l
	}
	now := time.Now().In(loc)
	// Their newest photos are looked at first, so the draft can react to what's in them.
	var photoIDs []int64
	for i, r := range list {
		if i >= aiPhotoLookback {
			break
		}
		if !r.fromMe && (r.kind == "image" || r.kind == "sticker") {
			photoIDs = append(photoIDs, r.id)
		}
	}
	notes := map[int64]string{}
	photosWaiting, photoRequests, photoProblem := 0, 0, ""
	wave, waveWhy := e.aiWave(key, cfg)
	if n := e.ai.queue.queued(); n > 0 && wave > 1 && waveWhy == "" {
		wave, waveWhy = 1, "others_waiting" // other chats wait their turn: one model each, so they come sooner
	}
	switch {
	case len(photoIDs) == 0 || key == "":
	case cfg.Photos == "on" && waveWhy == "allowance_low":
		// Free requests nearly gone: keep them for the drafts themselves.
		photoProblem = "today's free AI allowance is nearly used up, so photos are skipped until it comes back " + ai.OpenRouterBackWords(time.Now())
		slog.Info("ai photos skipped", "chat", chatID, "why", waveWhy, "photos", len(photoIDs))
	case cfg.Photos == "on":
		pctx, pcancel := context.WithTimeout(ctx, 20*time.Second)
		pr := e.aiPhotoNotes(pctx, key, photoIDs)
		pcancel()
		notes, photoRequests, photoProblem = pr.notes, pr.requests, pr.problem
	case cfg.Photos == "":
		photosWaiting = len(photoIDs) // the app asks once whether the AI may look at photos
	}
	hist := make([]ai.Msg, 0, len(list))
	// Their messages since your last reply (newest first while reading), kept with the draft.
	var burst []map[string]any
	burstOpen := true
	var lastIncoming int64
	var lastIncomingText, lastSender string
	for _, r := range list {
		body := r.body
		if r.kind != "text" && r.kind != "" {
			label := aiPhotoLabel(r.kind, notes[r.id])
			if strings.TrimSpace(body) == "" {
				body = label
			} else {
				body = label + " " + body
			}
		}
		hist = append(hist, ai.Msg{FromMe: r.fromMe, Sender: r.sender, Text: body, At: time.UnixMilli(r.ts).In(loc)})
		if r.fromMe {
			burstOpen = false
		} else if burstOpen {
			burst = append(burst, map[string]any{"id": r.id, "text": body, "ts": r.ts, "sender": r.sender})
		}
		if !r.fromMe && lastIncoming == 0 {
			lastIncoming, lastIncomingText, lastSender = r.id, body, r.sender
		}
	}
	slices.Reverse(hist)
	slices.Reverse(burst)
	if len(hist) == 0 || lastIncoming == 0 {
		return ai.Draft{}, errNothingToReply
	}
	// A draft started on its own for their message is pointless once I've replied after it
	// (anywhere, even before the short wait ended): no request is spent and nothing is shown.
	if (trigger == "auto" || trigger == "new_messages") && list[0].fromMe {
		slog.Info("ai draft dropped", "chat", chatID, "trigger", trigger, "why", "you already replied")
		_ = e.ui.Emit("ai_error", map[string]any{"chat_id": chatID, "error": errAIDraftMovedOn.Error(), "dropped": true})
		return ai.Draft{}, errAIDraftMovedOn
	}
	samples := e.myVoiceSamples(ctx, chatID)
	feedback := e.recentFeedback(ctx, chatID)
	tctx, cancel := context.WithTimeout(runCtx, 90*time.Second)
	defer cancel()
	style := styleFor(cfg, net)
	models := e.aiRankModels(ctx, cfg.Models)
	d, err := runGenerate(tctx, key, models, ai.Input{
		ChatID: fmt.Sprint(chatID), Conversation: chat.Title, IsGroup: chat.Kind == "group", History: hist, Now: now,
		Style: style, NoPeriods: cfg.NoPeriods, OneParagraph: cfg.SingleParagraph,
		MySamples: samples, Feedback: feedback, Tone: tone, CurrentDraft: currentDraft,
		Profile: e.aiProfileFor(ctx, chatID, chat.Title, time.Now()), Wave: wave,
		CheckModels: cfg.CheckModels, SaveRequests: waveWhy == "allowance_low",
		HistoryTrimmed: historyTrimmed,
	})
	if waveWhy != "" {
		slog.Info("ai draft uses one model", "chat", chatID, "why", waveWhy)
	}
	var forTS int64
	if len(burst) > 0 {
		forTS, _ = burst[len(burst)-1]["ts"].(int64)
	}
	rec := aiDraftRecord{
		ChatID: chatID, Network: net, Title: chat.Title, IsGroup: chat.Kind == "group", Trigger: trigger,
		ForMessageID: lastIncoming, ForText: lastIncomingText, ForTS: forTS, Incoming: burst,
		Draft: d, Models: cfg.Models, Tone: tone, CurrentDraft: currentDraft,
		Style: style, NoPeriods: cfg.NoPeriods, OneParagraph: cfg.SingleParagraph,
		ContextCount: len(hist), FeedbackCount: len(feedback), VoiceSamples: len(samples), Err: err,
		PhotosSeen: len(notes), PhotosAsked: len(photoIDs), PhotoRequests: photoRequests,
	}
	// Stopped by a newer draft for this chat, or a message came in (theirs or mine) while this one
	// was written: it answers a moment that has passed, so it is neither saved nor shown.
	newest, mark, nerr := e.aiNewestMessage(ctx, chatID)
	if nerr != nil {
		slog.Warn("ai draft newest message", "chat", chatID, "err", nerr)
	}
	var stale error
	switch {
	case run.replaced.Load():
		stale = errAIDraftReplaced
	case nerr == nil && (newest != list[0].id || mark != basedMark):
		stale = errAIDraftMovedOn
	}
	if stale != nil {
		if err == nil || run.replaced.Load() {
			rec.Err = stale
		}
		e.aiRecordDraft(ctx, rec)
		if stale == errAIDraftMovedOn {
			// No newer draft will report for this chat: the app reads this error as "dropped", stops
			// showing a draft in progress and takes away one that is out of date (not a failure).
			_ = e.ui.Emit("ai_error", map[string]any{"chat_id": chatID, "error": stale.Error(), "dropped": true})
		}
		slog.Info("ai draft dropped", "chat", chatID, "trigger", trigger, "why", stale, "drafted_for", list[0].id, "newest", newest, "err", ai.LogSafe(err))
		return ai.Draft{}, stale
	}
	eventID := e.aiRecordDraft(ctx, rec)
	if err != nil {
		return d, err
	}
	read := len(hist)
	if d.Read > 0 {
		read = d.Read
	}
	alts := aiAlternatives(d)
	altsJSON, _ := json.Marshal(alts)
	checked, checkProblem := aiCheckMark(d)
	if _, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_drafts (chat_id, text, model, for_message, created_at, options_json, checked, check_problem, based_on, based_mark) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (chat_id) DO UPDATE SET text = excluded.text, model = excluded.model, for_message = excluded.for_message,
		created_at = excluded.created_at, options_json = excluded.options_json, checked = excluded.checked, check_problem = excluded.check_problem,
		based_on = excluded.based_on, based_mark = excluded.based_mark`,
		chatID, d.Text, d.Model, lastIncoming, started.UnixMilli(), string(altsJSON), checked, checkProblem, list[0].id, basedMark); err != nil {
		slog.Warn("ai draft save", "chat", chatID, "err", err)
	}
	slog.Info("ai draft ready", "chat", chatID, "model", d.Model, "chars", len([]rune(d.Text)), "context", read, "latency_ms", d.LatencyMs,
		"feedback", d.FeedbackCount, "tone", d.Tone, "options", len(d.Options), "photos", len(notes), "photos_waiting", photosWaiting,
		"requests", d.Requests, "photo_requests", photoRequests, "wave", wave, "backup", d.Backup)
	_ = e.ui.Emit("ai_draft", map[string]any{
		"written_at": started.UnixMilli(), "checked": checked, "check_problem": checkProblem, "for_message": lastIncoming, "based_on": list[0].id, "based_mark": basedMark, "backup": d.Backup, "key_problem": backupKeyNote(d.Backup != ""),
		"chat_id": chatID, "text": d.Text, "model": d.Model, "popup": popup, "title": chat.Title,
		"sender": lastSender, "message": lastIncomingText, "context": read,
		"latency_ms": d.LatencyMs, "feedback_count": d.FeedbackCount, "tone": d.Tone, "event_id": eventID,
		"alternatives": alts, "photos": len(notes), "photos_waiting": photosWaiting, "photo_problem": photoProblem,
	})
	return d, nil
}

// aiCheckMark is what the draft shows about the check: checked (judged to fit), or the reason it
// may not fit, including "not checked: <why>" whenever no checker judged it.
func aiCheckMark(d ai.Draft) (bool, string) {
	c := d.Check
	switch {
	case c == nil:
		return false, "not checked"
	case c.Ran && c.Fits:
		return true, ""
	case c.Ran && c.Problem != "":
		return false, c.Problem
	case c.Skipped != "":
		return false, "not checked: " + c.Skipped
	default:
		return false, "not checked"
	}
}

// aiAlternatives are the other good answers, shown as one-click swaps (at most 2): the ones the
// checker judged to fit (so the draft's "checked" mark is true for them too), else, when nothing
// was checked, one that didn't rate far below the winner by the old scoring (a copy of my words, a
// pet name, assistant talk).
const aiAltFloor = 3.0

func aiAlternatives(d ai.Draft) []string {
	alts := []string{}
	if len(d.Options) == 0 {
		return alts
	}
	best := d.Options[0].Score
	ran := d.Check != nil && d.Check.Ran
	for _, o := range d.Options {
		if o.Text != d.Text && len(alts) < 2 && !o.Unfit && (o.Fits || !ran && o.Score >= best-aiAltFloor) {
			alts = append(alts, o.Text)
		}
	}
	return alts
}

func (e *Engine) myVoiceSamples(ctx context.Context, chatID int64) []string {
	samples, err := e.queryBodies(ctx, `
		SELECT body FROM messages
		WHERE chat_id = ? AND is_from_me != 0 AND deleted = 0 AND status != 'failed' AND TRIM(body) != ''
		ORDER BY ts DESC, id DESC LIMIT 15`, chatID)
	if err != nil {
		slog.Warn("ai voice samples", "chat", chatID, "err", err)
		return nil
	}
	// Newest first so the prompt keeps the latest lines when it caps the list.
	return samples
}

func (e *Engine) queryBodies(ctx context.Context, q string, args ...any) ([]string, error) {
	rows, err := e.store.DB.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		body = strings.TrimSpace(body)
		if body != "" {
			out = append(out, body)
		}
	}
	return out, rows.Err()
}

func (e *Engine) recentFeedback(ctx context.Context, chatID int64) []ai.FeedbackPair {
	pairs, err := e.queryFeedback(ctx, `
		SELECT drafted, sent FROM ai_feedback
		WHERE chat_id = ? ORDER BY created_at DESC, id DESC LIMIT 4`, chatID)
	if err != nil {
		slog.Warn("ai feedback load", "chat", chatID, "err", err)
		return nil
	}
	slices.Reverse(pairs)
	return pairs
}

func (e *Engine) queryFeedback(ctx context.Context, q string, args ...any) ([]ai.FeedbackPair, error) {
	rows, err := e.store.DB.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ai.FeedbackPair
	for rows.Next() {
		var p ai.FeedbackPair
		if err := rows.Scan(&p.Drafted, &p.Sent); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// recordAIFeedback stores a real edit when the sent text differs from the draft shown for
// the latest incoming message in that chat, keeping the newest 5,000 rows per network (the full
// AI reply record, with every draft and outcome, is in ai_events — see aievents.go).
// Reports whether an ai_drafts row existed for chatID so callers can skip deleting when absent.
func (e *Engine) recordAIFeedback(ctx context.Context, chatID int64, network, sent string) bool {
	var drafted string
	var forMessage int64
	err := e.store.DB.QueryRowContext(ctx, `SELECT text, for_message FROM ai_drafts WHERE chat_id = ?`, chatID).Scan(&drafted, &forMessage)
	if err != nil {
		if !errors.Is(err, sql.ErrNoRows) {
			slog.Warn("ai feedback read draft", "chat", chatID, "err", err)
		}
		return false
	}
	if forMessage > 0 {
		var latestIncoming int64
		_ = e.store.DB.QueryRowContext(ctx, `
			SELECT id FROM messages
			WHERE chat_id = ? AND is_from_me = 0 AND deleted = 0
			ORDER BY ts DESC, id DESC LIMIT 1`, chatID).Scan(&latestIncoming)
		if latestIncoming > 0 && latestIncoming != forMessage {
			return true
		}
	}
	drafted = strings.TrimSpace(drafted)
	sent = strings.TrimSpace(sent)
	if !materiallyDifferent(drafted, sent) {
		return true
	}
	if _, err := e.store.DB.ExecContext(ctx, `
		INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, ?, ?, ?, ?)`,
		chatID, network, drafted, sent, time.Now().UnixMilli()); err != nil {
		slog.Warn("ai feedback save", "chat", chatID, "err", err)
		return true
	}
	slog.Info("ai feedback saved", "chat", chatID, "network", network)
	if _, err := e.store.DB.ExecContext(ctx, `
		DELETE FROM ai_feedback WHERE network = ? AND id NOT IN (
			SELECT id FROM ai_feedback WHERE network = ? ORDER BY created_at DESC, id DESC LIMIT 5000
		)`, network, network); err != nil {
		slog.Warn("ai feedback prune", "network", network, "err", err)
	}
	return true
}

func materiallyDifferent(drafted, sent string) bool {
	a := strings.Join(strings.Fields(drafted), " ")
	b := strings.Join(strings.Fields(sent), " ")
	return a != "" && b != "" && a != b
}

func (e *Engine) aiFeedbackStats(ctx context.Context) (map[string]any, error) {
	var total int
	if err := e.store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM ai_feedback`).Scan(&total); err != nil {
		slog.Warn("ai feedback stats", "err", err)
		return nil, err
	}
	by := map[string]int{}
	rows, err := e.store.DB.QueryContext(ctx, `SELECT network, COUNT(*) FROM ai_feedback GROUP BY network`)
	if err != nil {
		slog.Warn("ai feedback stats", "err", err)
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var network string
		var n int
		if err := rows.Scan(&network, &n); err != nil {
			slog.Warn("ai feedback stats", "err", err)
			return nil, err
		}
		by[network] = n
	}
	if err := rows.Err(); err != nil {
		slog.Warn("ai feedback stats", "err", err)
		return nil, err
	}
	return map[string]any{"total": total, "by_network": by}, nil
}

func (e *Engine) handleAI(ctx context.Context, method string, params json.RawMessage) (any, bool, error) {
	switch method {
	case "ai.phoneConfig":
		// For the paired iPhone's own Fanvue drafts while the Mac sleeps (sent end-to-end encrypted).
		key, _ := e.store.Secret(ctx, 0, "openrouter_key")
		c := e.aiConfig(ctx)
		style := c.Style
		if s, ok := c.Styles["fanvue"]; ok && strings.TrimSpace(s) != "" {
			style = s
		}
		return map[string]any{"key": key, "models": ai.FreeModels(c.Models), "system": ai.SystemPrompt(style, c.NoPeriods, c.SingleParagraph),
			"no_periods": c.NoPeriods, "one_paragraph": c.SingleParagraph, "context": c.Context}, true, nil
	case "ai.getConfig":
		key, _ := e.store.Secret(ctx, 0, "openrouter_key")
		return map[string]any{"config": e.aiConfig(ctx), "has_key": key != "", "backups": aiBackupStatus(), "backup_problems": ai.BackupProblems()}, true, nil
	case "ai.hurry":
		// You opened a chat whose draft waits behind other chats': it goes ahead of them.
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		moved := e.ai.queue.hurry(p.ChatID)
		if moved {
			slog.Info("ai draft moved up: its chat was opened", "chat", p.ChatID)
		}
		return map[string]any{"moved": moved}, true, nil
	case "ai.busy":
		p, err := decode[struct {
			ChatIDs []int64 `json:"chat_ids"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		return map[string]any{"busy": e.aiBusy(p.ChatIDs)}, true, nil
	case "ai.setBackupKey":
		p, err := decode[struct {
			Provider string `json:"provider"`
			Key      string `json:"key"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		msg, err := e.aiSetBackupKey(ctx, p.Provider, p.Key)
		return msg, true, err
	case "ai.setConfig":
		var c ai.Config
		if err := json.Unmarshal(params, &c); err != nil {
			return nil, true, err
		}
		if err := ai.CheckModelIDs(append(slices.Clone(c.Models), c.CheckModels...)); err != nil {
			slog.Warn("ai settings not saved", "err", err)
			return nil, true, err
		}
		b, _ := json.Marshal(c)
		err := e.store.SetSetting(ctx, "ai.config", string(b))
		if err == nil {
			e.aiInvalidate()
		}
		return nil, true, err
	case "ai.setKey":
		p, err := decode[struct {
			Key string `json:"key"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		k := strings.TrimSpace(p.Key)
		if err := e.store.SetSecret(ctx, 0, "openrouter_key", k); err != nil {
			return nil, true, err
		}
		e.ai.hasKey.Store(k != "")
		if k == "" {
			return "Key removed", true, nil
		}
		return ai.KeyStatus(ctx, k), true, nil
	case "ai.keyStatus":
		k, _ := e.store.Secret(ctx, 0, "openrouter_key")
		if k == "" {
			return "No key yet", true, nil
		}
		return ai.KeyStatus(ctx, k), true, nil
	case "ai.draft":
		p, err := decode[struct {
			ChatID       int64  `json:"chat_id"`
			Tone         string `json:"tone"`
			CurrentDraft string `json:"current_draft"`
			Trigger      string `json:"trigger"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		trigger := p.Trigger
		if trigger == "" {
			trigger = "manual"
			if p.Tone != "" {
				trigger = "tone"
			}
		}
		d, err := e.draftNow(ctx, p.ChatID, false, p.Tone, p.CurrentDraft, trigger)
		if errors.Is(err, errAIDraftBlocked) { // the app was told by its event; nothing to ask again
			return map[string]any{"blocked": true}, true, nil
		}
		if err != nil && !errors.Is(err, errAIDraftReplaced) && !errors.Is(err, errAIDraftMovedOn) {
			e.aiFailed(p.ChatID, err, aiRequest{tone: p.Tone, currentDraft: p.CurrentDraft, trigger: trigger}) // the app shows this one; the same reason for every way of asking
			return map[string]any{"failed": true}, true, nil
		}
		return d, true, err
	case "ai.event":
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			Event  string `json:"event"`
			Detail string `json:"detail"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		if p.ChatID <= 0 || p.Event == "" {
			return nil, true, nil
		}
		if err := e.aiRecordUI(ctx, p.ChatID, p.Event, p.Detail); err != nil {
			slog.Warn("ai record ui", "chat", p.ChatID, "event", p.Event, "err", err)
			return nil, true, err
		}
		return nil, true, nil
	case "ai.recordStats":
		stats, err := e.aiRecordStats(ctx)
		if err != nil {
			slog.Warn("ai record stats", "err", err)
		}
		return stats, true, err
	case "ai.contacts":
		rows, err := e.store.DB.QueryContext(ctx, `SELECT name_key, display, home_tz, home_place, current_tz, current_place, notes FROM ai_contacts ORDER BY display`)
		if err != nil {
			return nil, true, err
		}
		defer rows.Close()
		out := []aiContact{}
		for rows.Next() {
			var c aiContact
			if err := rows.Scan(&c.Key, &c.Display, &c.HomeTZ, &c.HomePlace, &c.CurrentTZ, &c.CurrentPlace, &c.Notes); err == nil {
				out = append(out, c)
			}
		}
		return map[string]any{"contacts": out, "persona": e.aiPersona(ctx)}, true, rows.Err()
	case "ai.setContact":
		// Where a contact is (home and right now) and anything to keep in mind about them.
		c, err := decode[aiContact](params)
		if err != nil {
			return nil, true, err
		}
		c.Key = strings.ToLower(strings.TrimSpace(c.Key))
		if c.Key == "" {
			return nil, true, errors.New("a contact needs a name")
		}
		for _, tz := range []string{c.HomeTZ, c.CurrentTZ} {
			if tz != "" {
				if _, err := time.LoadLocation(tz); err != nil {
					return nil, true, errors.New("unknown time zone " + tz)
				}
			}
		}
		_, err = e.store.DB.ExecContext(ctx, `INSERT INTO ai_contacts (name_key, display, home_tz, home_place, current_tz, current_place, notes, updated_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (name_key) DO UPDATE SET display = excluded.display, home_tz = excluded.home_tz,
			home_place = excluded.home_place, current_tz = excluded.current_tz, current_place = excluded.current_place,
			notes = excluded.notes, updated_at = excluded.updated_at`,
			c.Key, c.Display, c.HomeTZ, c.HomePlace, c.CurrentTZ, c.CurrentPlace, c.Notes, time.Now().UnixMilli())
		if err == nil {
			e.aiInvalidateContacts()
			slog.Info("ai contact saved", "has_current_tz", c.CurrentTZ != "")
		}
		return nil, true, err
	case "ai.feedbackStats":
		stats, err := e.aiFeedbackStats(ctx)
		return stats, true, err
	case "ai.clearFeedback":
		if _, err := e.store.DB.ExecContext(ctx, `DELETE FROM ai_feedback`); err != nil {
			slog.Warn("ai clear feedback", "err", err)
			return nil, true, err
		}
		return nil, true, nil
	case "ai.pick":
		// You chose one of the other answers: it becomes the draft (what an edit is compared with).
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			Text   string `json:"text"`
			Index  int    `json:"index"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		if p.ChatID <= 0 || strings.TrimSpace(p.Text) == "" {
			slog.Warn("ai pick without a chat or text", "chat", p.ChatID)
			return nil, true, errors.New("no option was given")
		}
		if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_drafts SET text = ? WHERE chat_id = ?`, p.Text, p.ChatID); err != nil {
			slog.Warn("ai pick", "chat", p.ChatID, "err", err)
			return nil, true, err
		}
		if err := e.aiRecordUI(ctx, p.ChatID, "picked_option", fmt.Sprint(p.Index)); err != nil {
			slog.Warn("ai record pick", "chat", p.ChatID, "err", err)
		}
		slog.Info("ai option picked", "chat", p.ChatID, "index", p.Index)
		return nil, true, nil
	case "ai.dismiss":
		p, _ := decode[struct {
			ChatID int64 `json:"chat_id"`
		}](params)
		if err := e.aiRecordUI(ctx, p.ChatID, "dismissed", "bar"); err != nil {
			slog.Warn("ai record dismiss", "chat", p.ChatID, "err", err)
		}
		if _, err := e.store.DB.ExecContext(ctx, `DELETE FROM ai_drafts WHERE chat_id = ?`, p.ChatID); err != nil {
			slog.Warn("ai dismiss: saved draft not removed", "chat", p.ChatID, "err", err)
		}
		// Put away means put away: a draft being written or a planned retry for this chat ends too,
		// so none comes back later to fill the box.
		e.ai.mu.Lock()
		e.aiStopRetry(p.ChatID)
		if run := e.ai.runs[p.ChatID]; run != nil {
			run.replaced.Store(true)
			run.cancel()
		}
		e.ai.mu.Unlock()
		return nil, true, nil
	}
	return nil, false, nil
}

func styleFor(cfg ai.Config, network string) string {
	if s := cfg.Styles[network]; s != "" {
		return s
	}
	return cfg.Style
}

func (e *Engine) networkOf(ctx context.Context, accountID int64) string {
	e.ai.mu.Lock()
	if net, ok := e.ai.acctNet[accountID]; ok {
		e.ai.mu.Unlock()
		return net
	}
	e.ai.mu.Unlock()
	a, err := e.store.Account(ctx, accountID)
	if err != nil {
		return ""
	}
	e.ai.mu.Lock()
	if e.ai.acctNet == nil {
		e.ai.acctNet = map[int64]string{}
	}
	e.ai.acctNet[accountID] = a.Network
	e.ai.mu.Unlock()
	return a.Network
}

// backupKeyNote: on a backup draft, a saved backup key that its provider refuses (so drafts come from
// the other one only, and stop sooner), in plain words; "" when every saved key works.
func backupKeyNote(backup bool) string {
	if !backup {
		return ""
	}
	p := ai.BackupProblems()
	names := make([]string, 0, len(p))
	for n := range p {
		names = append(names, n)
	}
	slices.Sort(names)
	var l []string
	for _, n := range names {
		l = append(l, p[n])
	}
	return strings.Join(l, " ")
}
