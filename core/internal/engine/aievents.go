package engine

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"time"
	"unicode"

	"frequency/core/internal/ai"
)

// The AI reply record. Every draft the AI writes is kept (never overwritten), together with
// the messages it answered, the model, the style settings in force, the time in three places
// (this Mac, the place set in ai.persona, the contact), and what happened to it: sent as it was,
// edited (and into what), replaced with your own words, dismissed, answered on another device,
// or never answered. Messages you send in an AI chat with no draft are kept too.
//
// This is collection only: nothing here changes what the AI writes. The rows live in the
// same encrypted database as the messages and are never pruned.

const (
	aiEventDraft   = "draft"
	aiEventFailed  = "failed"
	aiEventSkipped = "skipped"
	aiEventManual  = "manual"

	aiStatusReady      = "ready"
	aiStatusAsIs       = "sent_as_is"
	aiStatusEdited     = "edited"
	aiStatusReplaced   = "replaced"
	aiStatusSuperseded = "superseded"
	aiStatusDismissed  = "dismissed"
	aiStatusUnanswered = "unanswered"
	aiStatusNoAI       = "sent_without_ai"

	// A draft nobody acted on for this long is closed as unanswered by the sweep.
	aiOpenFor = 48 * time.Hour
	// A send this long after the draft still counts as using (or ignoring) that draft.
	aiMatchWindow = 12 * time.Hour
)

// Where you are, for the clock in the drafts. Empty means this Mac's own time zone.
var aiPersonaDefault = aiPersona{}

type aiPersona struct {
	Place string `json:"place"`
	TZ    string `json:"tz"`
}

type aiContact struct {
	Key          string `json:"name_key"`
	Display      string `json:"display"`
	HomeTZ       string `json:"home_tz"`
	HomePlace    string `json:"home_place"`
	CurrentTZ    string `json:"current_tz"`
	CurrentPlace string `json:"current_place"`
	Notes        string `json:"notes"`
}

// tz is where the contact is right now, falling back to home.
func (c aiContact) tz() string {
	if c.CurrentTZ != "" {
		return c.CurrentTZ
	}
	return c.HomeTZ
}

func (c aiContact) place() string {
	if c.CurrentPlace != "" {
		return c.CurrentPlace
	}
	return c.HomePlace
}

func (e *Engine) aiEventsInit(ctx context.Context) {
	stmts := []string{
		`CREATE TABLE IF NOT EXISTS ai_events (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			chat_id INTEGER NOT NULL,
			network TEXT NOT NULL DEFAULT '',
			contact TEXT NOT NULL DEFAULT '',
			is_group INTEGER NOT NULL DEFAULT 0,
			kind TEXT NOT NULL,
			status TEXT NOT NULL,
			trigger TEXT NOT NULL DEFAULT '',
			for_message_id INTEGER NOT NULL DEFAULT 0,
			for_message_text TEXT NOT NULL DEFAULT '',
			for_message_ts INTEGER NOT NULL DEFAULT 0,
			incoming_json TEXT NOT NULL DEFAULT '[]',
			draft_text TEXT NOT NULL DEFAULT '',
			model TEXT NOT NULL DEFAULT '',
			models_json TEXT NOT NULL DEFAULT '[]',
			latency_ms REAL NOT NULL DEFAULT 0,
			tone TEXT NOT NULL DEFAULT '',
			current_draft TEXT NOT NULL DEFAULT '',
			style TEXT NOT NULL DEFAULT '',
			no_periods INTEGER NOT NULL DEFAULT 0,
			one_paragraph INTEGER NOT NULL DEFAULT 0,
			context_count INTEGER NOT NULL DEFAULT 0,
			feedback_count INTEGER NOT NULL DEFAULT 0,
			voice_samples INTEGER NOT NULL DEFAULT 0,
			error TEXT NOT NULL DEFAULT '',
			skip_reason TEXT NOT NULL DEFAULT '',
			created_at INTEGER NOT NULL,
			my_tz TEXT NOT NULL DEFAULT '',
			persona_tz TEXT NOT NULL DEFAULT '',
			their_tz TEXT NOT NULL DEFAULT '',
			their_place TEXT NOT NULL DEFAULT '',
			created_my_local TEXT NOT NULL DEFAULT '',
			created_persona_local TEXT NOT NULL DEFAULT '',
			created_their_local TEXT NOT NULL DEFAULT '',
			their_msg_their_local TEXT NOT NULL DEFAULT '',
			sent_text TEXT NOT NULL DEFAULT '',
			sent_message_id INTEGER NOT NULL DEFAULT 0,
			sent_at INTEGER NOT NULL DEFAULT 0,
			sent_surface TEXT NOT NULL DEFAULT '',
			sent_my_local TEXT NOT NULL DEFAULT '',
			sent_persona_local TEXT NOT NULL DEFAULT '',
			sent_their_local TEXT NOT NULL DEFAULT '',
			edit_similarity REAL NOT NULL DEFAULT -1,
			edited_in_card INTEGER NOT NULL DEFAULT 0,
			seconds_to_send REAL NOT NULL DEFAULT 0,
			ui_json TEXT NOT NULL DEFAULT '[]',
			source TEXT NOT NULL DEFAULT 'live',
			closed_at INTEGER NOT NULL DEFAULT 0)`,
		`CREATE INDEX IF NOT EXISTS ai_events_chat ON ai_events (chat_id, created_at DESC)`,
		`CREATE INDEX IF NOT EXISTS ai_events_status ON ai_events (status, created_at)`,
		`CREATE TABLE IF NOT EXISTS ai_contacts (
			name_key TEXT PRIMARY KEY,
			display TEXT NOT NULL DEFAULT '',
			home_tz TEXT NOT NULL DEFAULT '',
			home_place TEXT NOT NULL DEFAULT '',
			current_tz TEXT NOT NULL DEFAULT '',
			current_place TEXT NOT NULL DEFAULT '',
			notes TEXT NOT NULL DEFAULT '',
			updated_at INTEGER NOT NULL DEFAULT 0)`,
	}
	for _, s := range stmts {
		if _, err := e.store.DB.ExecContext(ctx, s); err != nil {
			slog.Warn("ai record table", "err", err)
			return
		}
	}
	e.aiProfileInit(ctx)
	// echo: what a draft copied from your own recent messages; "retried: …" when a fresh try
	// replaced it, "kept: …" when the fresh try copied too or couldn't be made.
	if _, err := e.store.DB.ExecContext(ctx, `ALTER TABLE ai_events ADD COLUMN echo TEXT NOT NULL DEFAULT ''`); err != nil &&
		!strings.Contains(err.Error(), "duplicate column") {
		slog.Warn("ai record echo column", "err", err)
	}
	// options_json: every answer the models wrote ({text, model, score, ms}, best first);
	// picked_option: which one went out (0 = the main draft, 1+ = an alternative, -1 = none or own words);
	// photos_seen / photos_asked: their photos described for the draft / photos there were;
	// requests / photo_requests: model calls the draft and its photo descriptions took (each
	// counts against the free daily allowance), failed drafts included.
	for _, col := range []string{
		`ALTER TABLE ai_events ADD COLUMN options_json TEXT NOT NULL DEFAULT '[]'`,
		`ALTER TABLE ai_events ADD COLUMN picked_option INTEGER NOT NULL DEFAULT -1`,
		`ALTER TABLE ai_events ADD COLUMN photos_seen INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE ai_events ADD COLUMN photos_asked INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE ai_events ADD COLUMN requests INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE ai_events ADD COLUMN photo_requests INTEGER NOT NULL DEFAULT 0`,
		// check_json: what the second look decided ({ran, model, fits, problem, moment, retried, rejected, skipped}).
		`ALTER TABLE ai_events ADD COLUMN check_json TEXT NOT NULL DEFAULT ''`,
	} {
		if _, err := e.store.DB.ExecContext(ctx, col); err != nil && !strings.Contains(err.Error(), "duplicate column") {
			slog.Warn("ai record column", "err", err)
		}
	}
	e.aiPhotosInit(ctx)
	e.aiInvalidateContacts()
	e.aiInvalidatePersona()
	e.aiBackfill(ctx)
	go func() {
		n := e.aiSweep(context.Background(), 0)
		var total int
		_ = e.store.DB.QueryRow(`SELECT COUNT(*) FROM ai_events`).Scan(&total)
		slog.Info("ai record ready", "rows", total, "closed_on_start", n)
	}()
}

func (e *Engine) aiPersona(ctx context.Context) aiPersona {
	e.ai.mu.Lock()
	if e.ai.cachedPersona != nil {
		p := *e.ai.cachedPersona
		e.ai.mu.Unlock()
		return p
	}
	gen := e.ai.personaGen
	e.ai.mu.Unlock()
	p := aiPersonaDefault
	v, ok, err := e.store.Setting(ctx, "ai.persona")
	if err != nil {
		return p
	}
	if ok {
		_ = json.Unmarshal([]byte(v), &p)
	}
	e.ai.mu.Lock()
	if e.ai.personaGen == gen {
		copyP := p
		e.ai.cachedPersona = &copyP
	}
	e.ai.mu.Unlock()
	return p
}

// aiContactFor finds the saved facts for a chat by its title: an exact name first, then a
// whole-word match ("Dan" matches "Dan" and "Dan R", not "Daniel").
func (e *Engine) aiContactFor(ctx context.Context, title string) (aiContact, bool) {
	e.ai.mu.Lock()
	if e.ai.contactsLoaded {
		all := e.ai.cachedContacts
		e.ai.mu.Unlock()
		return matchAIContact(title, all)
	}
	gen := e.ai.contactsGen
	e.ai.mu.Unlock()
	rows, err := e.store.DB.QueryContext(ctx, `SELECT name_key, display, home_tz, home_place, current_tz, current_place, notes FROM ai_contacts`)
	if err != nil {
		return aiContact{}, false
	}
	defer rows.Close()
	var all []aiContact
	for rows.Next() {
		var c aiContact
		if rows.Scan(&c.Key, &c.Display, &c.HomeTZ, &c.HomePlace, &c.CurrentTZ, &c.CurrentPlace, &c.Notes) == nil {
			all = append(all, c)
		}
	}
	if rows.Err() == nil {
		e.ai.mu.Lock()
		if e.ai.contactsGen == gen {
			e.ai.cachedContacts = all
			e.ai.contactsLoaded = true
		}
		e.ai.mu.Unlock()
	}
	return matchAIContact(title, all)
}

func matchAIContact(title string, all []aiContact) (aiContact, bool) {
	words := strings.FieldsFunc(strings.ToLower(title), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) })
	t := strings.Join(words, " ")
	if t == "" {
		return aiContact{}, false
	}
	for _, c := range all {
		if t == c.Key {
			return c, true
		}
	}
	best, found := aiContact{}, false
	padded := " " + t + " "
	for _, c := range all {
		if strings.Contains(padded, " "+c.Key+" ") && len(c.Key) > len(best.Key) {
			best, found = c, true
		}
	}
	if found {
		return best, true
	}
	// Handles and short names: "Oliver" is Oliver Brooks; "thomasgreene12 Greene" is Thomas Greene;
	// "roberthartley34" is Robert Hartley. Letters only, and the name must be unambiguous.
	letters := func(s string) string {
		return strings.Map(func(r rune) rune {
			if unicode.IsLetter(r) {
				return r
			}
			return -1
		}, s)
	}
	var hits []aiContact
	for _, c := range all {
		squashed := letters(c.Key)
		keyWords := strings.Fields(c.Key)
		ok := len(squashed) >= 6 && strings.Contains(letters(t), squashed)
		if !ok && len(keyWords) > 1 {
			// every word of the title is the key's first name (or last name), and long enough to mean it
			allName := true
			for _, w := range words {
				lw := letters(w)
				if len(lw) < 4 || (lw != keyWords[0] && lw != keyWords[len(keyWords)-1]) {
					allName = false
					break
				}
			}
			ok = allName
			if !ok { // a handle like "thomasgreene12" next to the last name
				for _, w := range words {
					if strings.HasPrefix(letters(w), letters(keyWords[0])) && strings.Contains(letters(t), keyWords[len(keyWords)-1]) {
						ok = true
					}
				}
			}
		}
		if ok {
			hits = append(hits, c)
		}
	}
	if len(hits) == 1 {
		return hits[0], true
	}
	return aiContact{}, false
}

var tzCache sync.Map // string -> *time.Location

// localStamp renders a moment in a named zone, e.g. "Thu 2026-12-10 09:15 CST". Empty zone → "".
func localStamp(at time.Time, tz string) string {
	if tz == "" {
		return ""
	}
	if cached, ok := tzCache.Load(tz); ok {
		return at.In(cached.(*time.Location)).Format("Mon 2006-01-02 15:04 MST")
	}
	loc, err := time.LoadLocation(tz)
	if err != nil {
		return ""
	}
	tzCache.Store(tz, loc)
	return at.In(loc).Format("Mon 2006-01-02 15:04 MST")
}

type aiDraftRecord struct {
	ChatID        int64
	Network       string
	Title         string
	IsGroup       bool
	Trigger       string
	ForMessageID  int64
	ForText       string
	ForTS         int64
	Incoming      []map[string]any
	Draft         ai.Draft
	Models        []string
	Tone          string
	CurrentDraft  string
	Style         string
	NoPeriods     bool
	OneParagraph  bool
	ContextCount  int
	FeedbackCount int
	VoiceSamples  int
	Err           error
	PhotosSeen    int // their photos described for this draft
	PhotosAsked   int // their photos among the newest messages
	PhotoRequests int // vision model requests spent looking at them
}

// aiRecordDraft keeps one draft (or a failed attempt). Earlier open drafts for the chat are
// closed first: answered elsewhere if you replied since, otherwise replaced by this one.
func (e *Engine) aiRecordDraft(ctx context.Context, r aiDraftRecord) int64 {
	now := time.Now()
	e.aiSweep(ctx, r.ChatID)
	kind, status, errText := aiEventDraft, aiStatusReady, ""
	if r.Err != nil {
		kind, status, errText = aiEventFailed, aiEventFailed, r.Err.Error()
	} else {
		if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_events SET status = ?, closed_at = ? WHERE chat_id = ? AND status = ?`,
			aiStatusSuperseded, now.UnixMilli(), r.ChatID, aiStatusReady); err != nil {
			slog.Warn("ai record supersede", "chat", r.ChatID, "err", err)
		}
	}
	persona := e.aiPersona(ctx)
	contact, _ := e.aiContactFor(ctx, r.Title)
	theirTZ := contact.tz()
	incoming, _ := json.Marshal(r.Incoming)
	if r.Incoming == nil {
		incoming = []byte("[]")
	}
	models, _ := json.Marshal(r.Models)
	theirMsg := ""
	if r.ForTS > 0 {
		theirMsg = localStamp(time.UnixMilli(r.ForTS), theirTZ)
	}
	res, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_events (
		chat_id, network, contact, is_group, kind, status, trigger,
		for_message_id, for_message_text, for_message_ts, incoming_json,
		draft_text, model, models_json, latency_ms, tone, current_draft,
		style, no_periods, one_paragraph, context_count, feedback_count, voice_samples, error,
		created_at, my_tz, persona_tz, their_tz, their_place,
		created_my_local, created_persona_local, created_their_local, their_msg_their_local)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		r.ChatID, r.Network, r.Title, r.IsGroup, kind, status, r.Trigger,
		r.ForMessageID, r.ForText, r.ForTS, string(incoming),
		r.Draft.Text, r.Draft.Model, string(models), r.Draft.LatencyMs, r.Tone, r.CurrentDraft,
		r.Style, r.NoPeriods, r.OneParagraph, r.ContextCount, r.FeedbackCount, r.VoiceSamples, errText,
		now.UnixMilli(), now.Location().String(), persona.TZ, theirTZ, contact.place(),
		localStamp(now, now.Location().String()), localStamp(now, persona.TZ), localStamp(now, theirTZ), theirMsg)
	if err != nil {
		slog.Warn("ai record draft", "chat", r.ChatID, "err", err)
		return 0
	}
	id, _ := res.LastInsertId()
	{
		opts, _ := json.Marshal(r.Draft.Options)
		if len(r.Draft.Options) == 0 {
			opts = []byte("[]")
		}
		if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_events SET options_json = ?, photos_seen = ?, photos_asked = ?, requests = ?, photo_requests = ? WHERE id = ?`,
			string(opts), r.PhotosSeen, r.PhotosAsked, r.Draft.Requests, r.PhotoRequests, id); err != nil {
			slog.Warn("ai record options", "id", id, "err", err)
		}
	}
	if c := r.Draft.Check; c != nil && c.RewriteFailed != "" {
		slog.Warn("ai draft rewrite failed", "id", id, "chat", r.ChatID, "why", c.RewriteFailed)
	}
	if c := r.Draft.Check; c != nil {
		b, _ := json.Marshal(c)
		if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_events SET check_json = ? WHERE id = ?`, string(b), id); err != nil {
			slog.Warn("ai record check", "id", id, "err", err)
		}
		switch {
		case !c.Ran:
			slog.Warn("ai draft not checked; ranked by the old scoring", "id", id, "chat", r.ChatID, "why", c.Skipped)
		default:
			slog.Info("ai draft checked", "id", id, "chat", r.ChatID, "checker", c.Model, "fits", c.Fits, "rewritten", c.Retried,
				"thrown_out", len(c.Rejected), "check_ms", c.Ms, "check_requests", c.Requests)
			if c.Skipped != "" {
				slog.Warn("ai draft rewrite not checked", "id", id, "chat", r.ChatID, "why", c.Skipped)
			}
			if c.Problem != "" && !c.Fits {
				// (The check's words stay in the encrypted record: they may quote the chat.)
				slog.Warn("ai draft may not fit", "id", id, "chat", r.ChatID, "why_chars", len([]rune(c.Problem)))
			}
		}
	}
	if echo := echoNote(r.Draft); echo != "" {
		if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_events SET echo = ? WHERE id = ?`, echo, id); err != nil {
			slog.Warn("ai record echo", "id", id, "err", err)
		}
		slog.Info("ai draft repeated my words", "id", id, "chat", r.ChatID, "retried", r.Draft.EchoRetried, "still_repeats", r.Draft.EchoKept)
	}
	slog.Info("ai record draft", "id", id, "chat", r.ChatID, "kind", kind, "trigger", r.Trigger, "model", r.Draft.Model, "incoming", len(r.Incoming), "their_tz", theirTZ != "")
	return id
}

// aiRecordSkip notes an incoming message in an AI app that got no draft, and why.
func (e *Engine) aiRecordSkip(ctx context.Context, chatID, messageID int64, network, reason string) {
	chat, err := e.store.Chat(ctx, chatID)
	if err != nil {
		return
	}
	var body string
	var ts int64
	_ = e.store.DB.QueryRowContext(ctx, `SELECT body, ts FROM messages WHERE id = ?`, messageID).Scan(&body, &ts)
	now := time.Now()
	persona := e.aiPersona(ctx)
	contact, _ := e.aiContactFor(ctx, chat.Title)
	if _, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_events (
		chat_id, network, contact, is_group, kind, status, for_message_id, for_message_text, for_message_ts,
		skip_reason, created_at, my_tz, persona_tz, their_tz, their_place,
		created_my_local, created_persona_local, created_their_local, their_msg_their_local)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		chatID, network, chat.Title, chat.Kind == "group", aiEventSkipped, aiEventSkipped, messageID, body, ts,
		reason, now.UnixMilli(), now.Location().String(), persona.TZ, contact.tz(), contact.place(),
		localStamp(now, now.Location().String()), localStamp(now, persona.TZ), localStamp(now, contact.tz()),
		localStamp(time.UnixMilli(ts), contact.tz())); err != nil {
		slog.Warn("ai record skip", "chat", chatID, "err", err)
		return
	}
	slog.Info("ai record skip", "chat", chatID, "reason", reason)
}

// aiRecordSent is called for every message you send from Frequency in a chat of an AI app.
// It closes the open draft (as-is / edited / replaced) or, with no draft, keeps the send as
// "sent without AI" with the message it answered.
func (e *Engine) aiRecordSent(ctx context.Context, chat chatInfoForAI, text string, messageID int64, surface string, editedInCard bool) {
	now := time.Now()
	persona := e.aiPersona(ctx)
	contact, _ := e.aiContactFor(ctx, chat.Title)
	theirTZ := contact.tz()
	var id, createdAt int64
	var drafted, options string
	err := e.store.DB.QueryRowContext(ctx, `SELECT id, draft_text, created_at, options_json FROM ai_events
		WHERE chat_id = ? AND status = ? AND created_at >= ? ORDER BY created_at DESC, id DESC LIMIT 1`,
		chat.ID, aiStatusReady, now.Add(-aiMatchWindow).UnixMilli()).Scan(&id, &drafted, &createdAt, &options)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		slog.Warn("ai record sent read", "chat", chat.ID, "err", err)
		return
	}
	if id > 0 {
		status, sim, picked := classifyAgainstOptions(drafted, options, text)
		if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_events SET status = ?, sent_text = ?, sent_message_id = ?, sent_at = ?,
			sent_surface = ?, sent_my_local = ?, sent_persona_local = ?, sent_their_local = ?, edit_similarity = ?,
			edited_in_card = ?, seconds_to_send = ?, closed_at = ?, picked_option = ? WHERE id = ?`,
			status, text, messageID, now.UnixMilli(), surface,
			localStamp(now, now.Location().String()), localStamp(now, persona.TZ), localStamp(now, theirTZ), sim,
			editedInCard, float64(now.UnixMilli()-createdAt)/1000, now.UnixMilli(), picked, id); err != nil {
			slog.Warn("ai record sent", "chat", chat.ID, "err", err)
			return
		}
		slog.Info("ai record sent", "id", id, "chat", chat.ID, "status", status, "surface", surface, "similarity", sim, "option", picked)
		return
	}
	// No draft was waiting: keep the send with what it answered (their newest message).
	var forID, forTS int64
	var forText string
	_ = e.store.DB.QueryRowContext(ctx, `SELECT id, body, ts FROM messages WHERE chat_id = ? AND is_from_me = 0 AND deleted = 0
		ORDER BY ts DESC, id DESC LIMIT 1`, chat.ID).Scan(&forID, &forText, &forTS)
	theirMsg := ""
	if forTS > 0 {
		theirMsg = localStamp(time.UnixMilli(forTS), theirTZ)
	}
	if _, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_events (
		chat_id, network, contact, is_group, kind, status, for_message_id, for_message_text, for_message_ts,
		created_at, my_tz, persona_tz, their_tz, their_place, created_my_local, created_persona_local, created_their_local,
		their_msg_their_local, sent_text, sent_message_id, sent_at, sent_surface, sent_my_local, sent_persona_local, sent_their_local, closed_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		chat.ID, chat.Network, chat.Title, chat.IsGroup, aiEventManual, aiStatusNoAI, forID, forText, forTS,
		now.UnixMilli(), now.Location().String(), persona.TZ, theirTZ, contact.place(),
		localStamp(now, now.Location().String()), localStamp(now, persona.TZ), localStamp(now, theirTZ), theirMsg,
		text, messageID, now.UnixMilli(), surface,
		localStamp(now, now.Location().String()), localStamp(now, persona.TZ), localStamp(now, theirTZ), now.UnixMilli()); err != nil {
		slog.Warn("ai record manual send", "chat", chat.ID, "err", err)
		return
	}
	slog.Info("ai record sent", "chat", chat.ID, "status", aiStatusNoAI, "surface", surface)
}

type chatInfoForAI struct {
	ID      int64
	Network string
	Title   string
	IsGroup bool
}

// aiRecordUI appends what you did with the pop-up or the bar (shown, hidden, opened, typed,
// tone, copy…) to the chat's open draft. Small: at most 60 steps per draft.
func (e *Engine) aiRecordUI(ctx context.Context, chatID int64, event, detail string) error {
	var id int64
	var raw string
	err := e.store.DB.QueryRowContext(ctx, `SELECT id, ui_json FROM ai_events WHERE chat_id = ? AND kind = ?
		ORDER BY created_at DESC, id DESC LIMIT 1`, chatID, aiEventDraft).Scan(&id, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	var steps []map[string]any
	_ = json.Unmarshal([]byte(raw), &steps)
	if len(steps) >= 60 {
		return nil
	}
	step := map[string]any{"e": event, "at": time.Now().UnixMilli()}
	if detail != "" {
		step["d"] = trimForRecord(detail, 200)
	}
	steps = append(steps, step)
	b, _ := json.Marshal(steps)
	_, err = e.store.DB.ExecContext(ctx, `UPDATE ai_events SET ui_json = ? WHERE id = ?`, string(b), id)
	if err == nil && event == "dismissed" {
		_, err = e.store.DB.ExecContext(ctx, `UPDATE ai_events SET status = ?, closed_at = ? WHERE id = ? AND status = ?`,
			aiStatusDismissed, time.Now().UnixMilli(), id, aiStatusReady)
	}
	// Brought a rejected pop-up back from Pending: it's open again, so a send from it still counts.
	if err == nil && event == "reopened" {
		_, err = e.store.DB.ExecContext(ctx, `UPDATE ai_events SET status = ?, closed_at = 0 WHERE id = ? AND status = ?`,
			aiStatusReady, id, aiStatusDismissed)
	}
	return err
}

func trimForRecord(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max])
}

// aiSweep closes open drafts: a reply you sent from another device (phone, Signal Desktop)
// after the draft is compared with it; a draft left alone for 48 hours is "unanswered".
// chatID 0 sweeps every chat. Returns how many rows it closed.
func (e *Engine) aiSweep(ctx context.Context, chatID int64) int {
	q := `SELECT id, chat_id, draft_text, created_at, their_tz, options_json FROM ai_events WHERE status IN (?, ?)`
	args := []any{aiStatusReady, aiStatusDismissed}
	if chatID != 0 {
		q += ` AND chat_id = ?`
		args = append(args, chatID)
	}
	rows, err := e.store.DB.QueryContext(ctx, q, args...)
	if err != nil {
		slog.Warn("ai record sweep", "err", err)
		return 0
	}
	type open struct {
		id, chat, created int64
		draft, tz, opts   string
	}
	var list []open
	for rows.Next() {
		var o open
		if rows.Scan(&o.id, &o.chat, &o.draft, &o.created, &o.tz, &o.opts) == nil {
			list = append(list, o)
		}
	}
	rows.Close()
	closed := 0
	now := time.Now()
	persona := e.aiPersona(ctx)
	for _, o := range list {
		var msgID, ts int64
		var body string
		err := e.store.DB.QueryRowContext(ctx, `SELECT m.id, m.body, m.ts FROM messages m
			WHERE m.chat_id = ? AND m.is_from_me != 0 AND m.deleted = 0 AND m.ts > ?
			AND NOT EXISTS (SELECT 1 FROM ai_events a WHERE a.sent_message_id = m.id)
			ORDER BY m.ts ASC, m.id ASC LIMIT 1`, o.chat, o.created).Scan(&msgID, &body, &ts)
		if err == nil && msgID > 0 {
			status, sim, picked := classifyAgainstOptions(o.draft, o.opts, body)
			at := time.UnixMilli(ts)
			_, err = e.store.DB.ExecContext(ctx, `UPDATE ai_events SET status = ?, sent_text = ?, sent_message_id = ?, sent_at = ?,
				sent_surface = 'other_device', sent_my_local = ?, sent_persona_local = ?, sent_their_local = ?, edit_similarity = ?,
				seconds_to_send = ?, closed_at = ?, picked_option = ? WHERE id = ?`,
				status, body, msgID, ts, localStamp(at, now.Location().String()), localStamp(at, persona.TZ), localStamp(at, o.tz),
				sim, float64(ts-o.created)/1000, now.UnixMilli(), picked, o.id)
			if err == nil {
				closed++
			}
			continue
		}
		if now.Sub(time.UnixMilli(o.created)) > aiOpenFor {
			if _, err := e.store.DB.ExecContext(ctx, `UPDATE ai_events SET status = ?, closed_at = ? WHERE id = ?`,
				aiStatusUnanswered, now.UnixMilli(), o.id); err == nil {
				closed++
			}
		}
	}
	return closed
}

// classifyAISend compares what was drafted with what went out.
//   - same words (spacing aside) → sent_as_is
//   - similar (at least 40% the same characters) → edited
//   - otherwise → replaced (you wrote your own reply instead)
func classifyAISend(drafted, sent string) (string, float64) {
	a := strings.Join(strings.Fields(drafted), " ")
	b := strings.Join(strings.Fields(sent), " ")
	if a == "" {
		return aiStatusReplaced, 0
	}
	if a == b {
		return aiStatusAsIs, 1
	}
	sim := textSimilarity(a, b)
	if sim >= 0.4 {
		return aiStatusEdited, sim
	}
	return aiStatusReplaced, sim
}

// classifyAgainstOptions is classifyAISend against the main draft and every alternative the
// models wrote; picked is the index in options_json of the one that went out (-1 = own words).
func classifyAgainstOptions(drafted, optionsJSON, sent string) (string, float64, int) {
	status, sim := classifyAISend(drafted, sent)
	picked := 0
	var opts []ai.Option
	_ = json.Unmarshal([]byte(optionsJSON), &opts)
	for i, o := range opts {
		if o.Text == drafted {
			continue
		}
		if st, s := classifyAISend(o.Text, sent); s > sim {
			status, sim, picked = st, s, i
		}
	}
	if status == aiStatusReplaced {
		picked = -1
	}
	return status, sim, picked
}

// textSimilarity is 1 − (edit distance ÷ longer length), on characters, capped at 2,000 each.
func textSimilarity(a, b string) float64 { return ai.Similarity(a, b) }

// aiBackfill copies the edits saved before this record existed (ai_feedback) into it once, so
// the week's analysis starts with the earlier days too. The original table is left untouched.
func (e *Engine) aiBackfill(ctx context.Context) {
	if _, ok, _ := e.store.Setting(ctx, "ai.record.backfill.v1"); ok {
		return
	}
	if !txHasTableDB(ctx, e.store.DB, "ai_feedback") {
		_ = e.store.SetSetting(ctx, "ai.record.backfill.v1", "0")
		return
	}
	res, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_events (
		chat_id, network, contact, is_group, kind, status, for_message_id, for_message_text, for_message_ts,
		draft_text, sent_text, created_at, sent_at, closed_at, edit_similarity, source)
		SELECT f.chat_id, f.network, IFNULL(c.title, ''), IFNULL(c.kind = 'group', 0), 'draft', 'edited',
			IFNULL((SELECT m.id FROM messages m WHERE m.chat_id = f.chat_id AND m.is_from_me = 0 AND m.ts <= f.created_at ORDER BY m.ts DESC LIMIT 1), 0),
			IFNULL((SELECT m.body FROM messages m WHERE m.chat_id = f.chat_id AND m.is_from_me = 0 AND m.ts <= f.created_at ORDER BY m.ts DESC LIMIT 1), ''),
			IFNULL((SELECT m.ts FROM messages m WHERE m.chat_id = f.chat_id AND m.is_from_me = 0 AND m.ts <= f.created_at ORDER BY m.ts DESC LIMIT 1), 0),
			f.drafted, f.sent, f.created_at, f.created_at, f.created_at, -1, 'backfill_feedback'
		FROM ai_feedback f LEFT JOIN chats c ON c.id = f.chat_id`)
	if err != nil {
		slog.Warn("ai record backfill", "err", err)
		return
	}
	n, _ := res.RowsAffected()
	_ = e.store.SetSetting(ctx, "ai.record.backfill.v1", time.Now().Format(time.RFC3339))
	slog.Info("ai record backfilled earlier edits", "rows", n)
}

func txHasTableDB(ctx context.Context, db *sql.DB, name string) bool {
	var n int
	_ = db.QueryRowContext(ctx, `SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`, name).Scan(&n)
	return n > 0
}

// aiRecordStats is a count-only summary (no message text) for logs and Settings.
func (e *Engine) aiRecordStats(ctx context.Context) (map[string]any, error) {
	rows, err := e.store.DB.QueryContext(ctx, `SELECT kind, status, COUNT(*) FROM ai_events GROUP BY kind, status`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	by := map[string]int{}
	total := 0
	for rows.Next() {
		var kind, status string
		var n int
		if err := rows.Scan(&kind, &status, &n); err != nil {
			return nil, err
		}
		by[kind+"/"+status] = n
		total += n
	}
	var since int64
	_ = e.store.DB.QueryRowContext(ctx, `SELECT IFNULL(MIN(created_at), 0) FROM ai_events WHERE source = 'live'`).Scan(&since)
	return map[string]any{"total": total, "by": by, "live_since": since}, rows.Err()
}

type sendSourceKey struct{}

type sendSourceVal struct {
	surface string
	edited  bool
}

func withSendSource(ctx context.Context, surface string, edited bool) context.Context {
	if surface == "" {
		surface = "frequency"
	}
	return context.WithValue(ctx, sendSourceKey{}, sendSourceVal{surface: surface, edited: edited})
}

func sendSource(ctx context.Context) (string, bool) {
	if v, ok := ctx.Value(sendSourceKey{}).(sendSourceVal); ok {
		return v.surface, v.edited
	}
	return "frequency", false
}

// aiNoteSkipped records why a message in an AI app got no draft (AI off, no key).
// Apps that aren't switched on for AI are not recorded at all.
func (e *Engine) aiNoteSkipped(accountID, chatID, messageID int64) {
	ctx := context.Background()
	cfg := e.aiConfig(ctx)
	net := e.networkOf(ctx, accountID)
	if net == "" || !contains(cfg.Networks, net) {
		return
	}
	reason := "ai_off"
	if !e.ai.hasKey.Load() {
		reason = "no_key"
	}
	e.aiRecordSkip(ctx, chatID, messageID, net, reason)
}

func echoNote(d ai.Draft) string {
	if d.Echo == "" {
		return ""
	}
	if d.EchoRetried && !d.EchoKept {
		return "retried: " + trimForRecord(d.Echo, 200)
	}
	return "kept: " + trimForRecord(d.Echo, 200)
}
