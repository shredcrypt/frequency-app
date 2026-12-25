// Package ai drafts replies with OpenRouter (free models, raced together) — a port of
// Signal Overlay's DraftService: same prompt rules, same formatting enforcement.
// Drafts are suggestions only; nothing is ever sent without you pressing Send.
package ai

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net/http"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
)

type Config struct {
	Enabled         bool              `json:"enabled"`
	Networks        []string          `json:"networks"` // which apps get drafts; default ["signal"]
	Models          []string          `json:"models"`
	Style           string            `json:"style"`
	Styles          map[string]string `json:"styles,omitempty"` // per-app style (e.g. Fanvue); falls back to Style
	NoPeriods       bool              `json:"no_periods"`
	SingleParagraph bool              `json:"single_paragraph"`
	Context         int               `json:"context"` // past messages sent as context
	Popup           bool              `json:"popup"`   // floating card for new messages
	// Photos: "on" = their photos are described by a vision model for the draft, "off" = never,
	// "" = not decided yet (the app asks once, the first time a photo arrives).
	Photos string `json:"photos,omitempty"`
	// Answers is how many models answer each message at once (1–2, 0 = 2). Each one uses one
	// request of the free daily allowance.
	Answers int `json:"answers,omitempty"`
	// CheckModels read the whole conversation and judge each round of drafts (empty = DefaultCheckModels).
	CheckModels []string `json:"check_models,omitempty"`
}

// Defaults are OpenRouter free models, strongest healthy writers first (verified live on 21 Dec
// 2026). Two answer at once and a different healthy checker reviews them against structured fit
// fields (see Generate). Broken upstream 400 models are excluded from the default list and cooled
// down immediately if encountered.
func DefaultConfig() Config {
	return Config{
		Enabled:  true,
		Networks: []string{"signal"},
		Models: []string{
			"z-ai/glm-5.3:free",
			"google/gemma-4-31b-it:free",
			"nvidia/nemotron-3.5-super-vl:free",
			"nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
			"recursive/flint-v1.1:free",
			"google/gemma-4-26b-a4b-it:free",
		},
		Context: 50,
		Popup:   true,
	}
}

var retiredDefaultModels = map[string]bool{
	"particle-ai/particle-1:free":        true,
	"baidu/ernie-5.5-flash-preview:free": true,
	"nvidia/nemotron-3.5-lightning:free": true,
}

// Known saved default lists. A config that still matches one of these (any order)
// is the old built-in list, not a custom pick, and upgrades to the current defaults.
var retiredDefaultLists = [][]string{
	{
		"particle-ai/particle-1:free",
		"baidu/ernie-5.5-flash-preview:free",
		"nvidia/nemotron-3-ultra-550b-a55b:free",
	},
	{
		"nvidia/nemotron-3.5-super-vl:free",
		"google/gemma-4-31b-it:free",
		"nvidia/nemotron-3.5-lightning:free",
	},
	{
		"google/gemma-4-26b-a4b-it:free",
		"nvidia/nemotron-3.5-lightning:free",
		"nvidia/nemotron-3.5-super-vl:free",
	},
	{ // 19 Dec 2026
		"google/gemma-4-31b-it:free",
		"nvidia/nemotron-3-ultra-550b-a55b:free",
		"google/gemma-4-26b-a4b-it:free",
		"nvidia/nemotron-3.5-super-vl:free",
	},
	{ // 20 Dec 2026 (nemotron-3-ultra returned upstream HTTP 400 continuously)
		"z-ai/glm-5.3:free",
		"google/gemma-4-31b-it:free",
		"nvidia/nemotron-3-ultra-550b-a55b:free",
		"nvidia/nemotron-3.5-super-vl:free",
		"google/gemma-4-26b-a4b-it:free",
	},
}

// MigrateRetiredModels upgrades saved configs still holding a retired free-model list
// to the current defaults, while preserving any custom models the user configured.
func MigrateRetiredModels(models []string) ([]string, bool) {
	cleaned := make([]string, 0, len(models))
	for _, m := range models {
		if s := strings.TrimSpace(m); s != "" {
			cleaned = append(cleaned, s)
		}
	}
	if len(cleaned) == 0 {
		return DefaultConfig().Models, true
	}
	for _, prev := range retiredDefaultLists {
		if sameModelSet(cleaned, prev) {
			return DefaultConfig().Models, true
		}
	}
	allRetired := true
	hasDeadErnie := false
	for _, m := range cleaned {
		if !retiredDefaultModels[m] {
			allRetired = false
		}
		if m == "baidu/ernie-5.5-flash-preview:free" {
			hasDeadErnie = true
		}
	}
	if allRetired || hasDeadErnie {
		return DefaultConfig().Models, true
	}
	return models, false
}

func sameModelSet(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	n := map[string]int{}
	for _, x := range a {
		n[x]++
	}
	for _, x := range b {
		n[x]--
		if n[x] < 0 {
			return false
		}
	}
	return true
}

const (
	safetyNet        = "openrouter/free"
	maxDraftRequests = 8
	mainHistoryChars = 36000
	mainStretchChars = 48000
)

// endpointURL and the per-attempt timeout are package variables so tests
// can point at httptest.Server and finish in milliseconds.
var (
	endpointURL    = "https://openrouter.ai/api/v1/chat/completions"
	attemptTimeout = 14 * time.Second
)

// No client-level timeout: each attempt uses its own context deadline.
var hc = &http.Client{}

const maxRaceCandidates = 6

type Msg struct {
	FromMe bool
	Sender string
	Text   string
	At     time.Time // when it was sent (zero = unknown)
}

// FeedbackPair is one draft the user edited before sending.
type FeedbackPair struct {
	Drafted string
	Sent    string
}

type Input struct {
	ChatID       string // optional stable chat ID for 400 strike scoping (falls back to Conversation)
	Conversation string
	IsGroup      bool
	History      []Msg // oldest first, includes the new message(s)
	Style        string
	NoPeriods    bool
	OneParagraph bool
	Now          time.Time // zero = time.Now()
	MySamples    []string
	Feedback     []FeedbackPair
	Tone         string
	CurrentDraft string
	Profile      *Profile // per-person facts and habits (nil = none known)
	Avoid        []string // earlier tries that copied my own words (set by Generate's retry)
	Wave         int      // models asked at once (0 = firstWave)
	// Rejected are earlier tries the checker threw out, with its reasons (set by Generate's retry).
	Rejected []Rejection
	// TrimmedNote states how many older messages were omitted when trimming history for a backup (never quotes chat text).
	TrimmedNote string
	// HistoryTrimmed reports that older messages exist before History[0] (e.g. engine window cap).
	HistoryTrimmed bool
	// CheckModels judge the drafts (empty = DefaultCheckModels).
	CheckModels []string
	// SaveRequests skips the check (today's free requests are nearly used up).
	SaveRequests bool
}

type Draft struct {
	Text          string `json:"text"`
	Model         string `json:"model"`
	LatencyMs     int64  `json:"latency_ms,omitempty"`
	FeedbackCount int    `json:"feedback_count,omitempty"`
	Tone          string `json:"tone,omitempty"`
	// Echo is what an earlier attempt copied from your own recent messages ("" = no copy found).
	// EchoRetried says a second, fresh attempt replaced it; EchoKept says even that one copied.
	Echo        string `json:"echo,omitempty"`
	EchoRetried bool   `json:"echo_retried,omitempty"`
	EchoKept    bool   `json:"echo_kept,omitempty"`
	// Options are every usable reply the models wrote, best first (Options[0] is Text). The
	// others are shown as one-click alternatives.
	Options []Option `json:"options,omitempty"`
	// Requests is how many model calls this draft took (each one counts against the free allowance).
	Requests int `json:"requests,omitempty"`
	// Check is what the second look at the drafts decided (nil = no check was tried).
	Check *Check `json:"check,omitempty"`
	// Read is how many messages the writer got (a backup gets fewer of a long chat).
	Read int `json:"read,omitempty"`
	// Backup names the provider that wrote it when OpenRouter's free requests were used up ("" = OpenRouter).
	Backup string `json:"backup,omitempty"`
}

// Option is one candidate reply and why it ranked where it did.
type Option struct {
	Text  string  `json:"text"`
	Model string  `json:"model"`
	Score float64 `json:"score"`
	Ms    int64   `json:"ms,omitempty"`
	// Fits says the checker judged this one right for the moment; Unfit that it threw it out,
	// and Problem why. Neither: not judged.
	Fits    bool   `json:"fits,omitempty"`
	Unfit   bool   `json:"unfit,omitempty"`
	Problem string `json:"problem,omitempty"`
}

// modelHealth, cooldowns, HTTP 400 strikes, mandatory-reasoning defaults, and request budgets
// live in health.go.

// chatSignature and providerErr:

// providerErr separates safe public error messages from internal classification-only metadata
// (such as OpenRouter error.metadata.raw), which must never be returned by Error() or logged.
type providerErr struct {
	msg     string
	meta    string
	status  int
	chatSig string
	wait    time.Duration
}

func (e *providerErr) Error() string { return e.msg }

func errClassText(err error) string {
	if err == nil {
		return ""
	}
	var pe *providerErr
	if errors.As(err, &pe) {
		if pe.meta != "" {
			return strings.ToLower(pe.msg + " " + pe.meta)
		}
		return strings.ToLower(pe.msg)
	}
	return strings.ToLower(err.Error())
}

var reHTTPStatus = regexp.MustCompile(`(?i)\bhttp ([0-9]{3})\b`)

// errLogSummary returns HTTP status plus a fixed category string for logs, never arbitrary
// upstream text that might echo user chat content.
func errLogSummary(err error) string {
	if err == nil {
		return ""
	}
	l := errClassText(err)
	prefix := ""
	var pe *providerErr
	hasStatus := errors.As(err, &pe) && pe.status > 0
	status := 0
	if hasStatus {
		status = pe.status
		prefix = fmt.Sprintf("HTTP %d ", status)
	} else if m := reHTTPStatus.FindStringSubmatch(l); len(m) == 2 {
		prefix = "HTTP " + m[1] + " "
	}
	switch {
	case errors.Is(err, context.DeadlineExceeded) || strings.Contains(l, "deadline exceeded") || strings.Contains(l, "timed out"):
		return "timeout"
	case strings.Contains(l, "free-models-per-day"):
		return prefix + "(daily free limit)"
	case strings.Contains(l, "free-models-per-min"):
		return prefix + "(per-minute free limit)"
	case status == http.StatusTooManyRequests || isRateLimited(l):
		return prefix + "(rate limited)"
	case status == http.StatusRequestEntityTooLarge || strings.Contains(l, "context length") || strings.Contains(l, "too long") || (!hasStatus && strings.Contains(l, "413")):
		return prefix + "(context too long)"
	case strings.Contains(l, "reasoning") || strings.Contains(l, "effort"):
		return prefix + "(reasoning setting refused)"
	case status == http.StatusNotFound || strings.Contains(l, "unavailable for free") || strings.Contains(l, "no endpoints") || (!hasStatus && strings.Contains(l, "404")):
		return prefix + "(model unavailable)"
	case strings.Contains(l, "verdict unreadable"):
		return "(unreadable verdict)"
	case strings.Contains(l, "no verdict in the answer"):
		return "(missing verdict)"
	case status == http.StatusUnauthorized || status == http.StatusForbidden || (!hasStatus && (strings.Contains(l, "401") || strings.Contains(l, "403"))):
		return prefix + "(key or access error)"
	case status == http.StatusServiceUnavailable || strings.Contains(l, "overloaded") || strings.Contains(l, "high demand") || (!hasStatus && strings.Contains(l, "503")):
		return prefix + "(overloaded)"
	case status >= 500 || strings.Contains(l, "http 5"):
		return prefix + "(server error)"
	case strings.Contains(l, "provider returned error"):
		return prefix + "(provider error)"
	case strings.Contains(l, "reply was cut off"):
		return "reply cut off"
	case strings.Contains(l, "empty reply"):
		return "empty reply"
	case status == http.StatusBadRequest || strings.Contains(l, "http 400"):
		return prefix + "(bad request)"
	}
	if prefix != "" {
		return strings.TrimSpace(prefix) + " (request failed)"
	}
	return "request failed"
}

// isAccountPerMinLimit matches only OpenRouter's own account-wide free-models-per-min message
// (never metadata.raw and never generic provider per-minute wording).
func isAccountPerMinLimit(err error) (time.Duration, bool) {
	if err == nil {
		return 0, false
	}
	var pe *providerErr
	if errors.As(err, &pe) {
		if strings.Contains(strings.ToLower(pe.msg), "free-models-per-min") {
			w := pe.wait
			if w <= 0 {
				w = 30 * time.Second
			}
			return w, true
		}
		return 0, false
	}
	if strings.Contains(strings.ToLower(err.Error()), "free-models-per-min") {
		return 30 * time.Second, true
	}
	return 0, false
}

// Generate asks several models at once for the same reply. Each one first reads where the
// conversation is, then writes. A checker then reads the whole conversation and judges every
// answer for fit; the old scoring (length, emoji, copies of my words, assistant tone) breaks ties
// and decides alone when no checker answers. When nothing fits, or the best answer copies my own
// recent words, it asks once more, telling the models what was wrong.
//
// OpenRouter's free models do all of it while its free daily requests last; once OpenRouter says
// they are used up, the backups (backup.go) take over until they come back.
func Generate(ctx context.Context, key string, models []string, in Input) (Draft, error) {
	models = freeOnly(models, DefaultConfig().Models)
	if key == "" {
		return Draft{}, &Failure{Text: "Drafts need your OpenRouter key. Add it in Settings → AI.", NeedsKey: true, Detail: "no OpenRouter key"}
	}
	checkModels := freeOnly(in.CheckModels, DefaultCheckModels)
	if keyCooling(key, time.Now()) {
		d, err := onBackups(ctx, in)
		if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
			err = tookTooLong(err)
		}
		return d, err
	}
	if until, cooling := minuteCooling(key, time.Now()); cooling {
		extra := 0
		if len(usableBackups(DefaultBackupModels)) > 0 {
			b, berr := onBackupsWave(ctx, in, 1)
			if berr == nil {
				return b, nil
			}
			if errors.Is(berr, errNoFit) {
				return b, berr
			}
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				return b, tookTooLong(berr)
			}
			extra = b.Requests
		}
		retry := until.Add(time.Minute - time.Nanosecond).Truncate(time.Minute)
		return Draft{Requests: extra}, &Failure{
			Reason:  "The free AI models are busy.",
			Text:    "The free AI models are busy. They should answer again " + clockWords(time.Now(), retry) + ".",
			RetryAt: retry,
			Detail:  "free-models-per-min cooldown",
		}
	}
	ctx = withOrigHistory(ctx, in.History)
	mainIn := in
	mainIn.History, mainIn.TrimmedNote = trimForBackupNote(in.History, mainHistoryChars, mainStretchChars)
	if mainIn.TrimmedNote != "" {
		mainIn.HistoryTrimmed = true
	}
	d, err := generateWith(ctx, key, models, checkModels, mainIn)
	if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) { // a draft that made it just in time is kept
		return d, tookTooLong(err)
	}
	if err == nil || ctx.Err() != nil {
		return d, err
	}
	if !keyCooling(key, time.Now()) {
		// One-shot failover on a total transient OpenRouter outage (every OpenRouter model returned
		// 429/400/5xx) when a backup key is set: write a single lean backup draft WITHOUT setting
		// keyCooldown, so the next draft goes right back to OpenRouter.
		if !errors.Is(err, errNoFit) && canFailoverToBackup(err) && len(usableBackups(DefaultBackupModels)) > 0 {
			b, berr := onBackupsWave(ctx, in, 1)
			b.Requests += d.Requests
			if berr == nil {
				return b, nil
			}
			if errors.Is(berr, errNoFit) {
				return b, berr
			}
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				return b, tookTooLong(berr)
			}
			d.Requests = b.Requests
		}
		if allUpstream400(err) {
			now := time.Now()
			retry := now.Add(2 * time.Minute).Add(time.Minute - time.Nanosecond).Truncate(time.Minute)
			return d, &Failure{
				Reason:  "The free AI models are busy.",
				Text:    "The free AI models are busy. They should answer again " + clockWords(now, retry) + ".",
				RetryAt: retry,
				Detail:  LogSafe(err),
				cause:   err,
			}
		}
		return d, plainFailure(err, false, time.Now())
	}
	// OpenRouter's free requests ran out while this draft was being written.
	b, berr := onBackups(ctx, in)
	b.Requests += d.Requests
	if berr != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
		berr = tookTooLong(berr)
	}
	return b, berr
}

// errNoFit: models answered, but the check threw every draft out, also after a rewrite.
var errNoFit = errors.New("no draft fits this moment")

// onBackups writes the draft on the backup providers that have a key.
func onBackups(ctx context.Context, in Input) (Draft, error) {
	return onBackupsWave(ctx, in, 2)
}

func onBackupsWave(ctx context.Context, in Input, wave int) (Draft, error) {
	writers := usableBackups(DefaultBackupModels)
	if len(writers) == 0 {
		now := time.Now()
		return Draft{}, &Failure{Text: openRouterOutMessage(now) + ". Add a free Groq or Google key to keep getting drafts.",
			RetryAt: openRouterBack(now), NeedsKey: true, Detail: "no backup key"}
	}
	bin := in
	histCap, stretchCap := backupHistoryChars, backupStretchChars
	if onlyGoogleBackups(writers) {
		histCap, stretchCap = googleBackupHistoryChars, googleBackupStretchChars
	}
	bin.History, bin.TrimmedNote = trimForBackupNote(in.History, histCap, stretchCap)
	bin.SaveRequests = false // that is about OpenRouter's allowance; the backups have their own
	bin.Wave = wave          // lean wave: a backup's minute and day limits are small
	d, err := generateWith(ctx, "", writers, usableBackups(DefaultBackupCheckModels), bin)
	if err != nil {
		if ctx.Err() != nil {
			return d, err
		}
		return d, plainFailure(err, true, time.Now())
	}
	d.Backup = BackupLabel(d.Model)
	return d, nil
}

// canFailoverToBackup returns true when OpenRouter failed with at least one transient
// capacity/upstream error (429 per-min, 400 provider error, 5xx, timeout) and NO key or offline
// errors — even if another model in the wave returned an empty or unusable reply.
func canFailoverToBackup(err error) bool {
	var tries gatherError
	if !errors.As(err, &tries) || len(tries) == 0 {
		return false
	}
	busyOrUpstream := 0
	for _, t := range tries {
		switch kindOf(t.err) {
		case failKey, failOffline:
			return false
		case failBusy:
			busyOrUpstream++
		case failRefused:
			l := strings.ToLower(t.err.Error())
			if strings.Contains(l, "provider returned error") || strings.Contains(l, "function id") || strings.Contains(l, "no endpoints") || strings.Contains(l, "unavailable for free") {
				busyOrUpstream++
			}
		}
	}
	return busyOrUpstream > 0
}

func shouldBackupCheck(err error) bool {
	if err == nil || errors.Is(err, errNoChecker) {
		return false
	}
	var tries gatherError
	if errors.As(err, &tries) && len(tries) > 0 {
		for _, t := range tries {
			if k := kindOf(t.err); k == failKey || k == failOffline {
				return false
			}
		}
		return true
	}
	k := kindOf(err)
	return k != failKey && k != failOffline
}

func allUpstream400(err error) bool {
	var tries gatherError
	if !errors.As(err, &tries) || len(tries) == 0 {
		return false
	}
	for _, t := range tries {
		if !isUpstream400(t.err) {
			return false
		}
	}
	return true
}

// generateWith writes one draft with these writer and checker models (see Generate).
func generateWith(ctx context.Context, key string, models, checkModels []string, in Input) (Draft, error) {
	start := time.Now()
	now := in.Now
	if now.IsZero() {
		now = time.Now()
	}
	ctx = withChatSig(ctx, chatSignature(in))
	ctx, _ = withDraftBudget(ctx, maxDraftRequests)
	cands, calls, err := gather(ctx, key, models, in, buildMessages(in))
	if err != nil {
		return Draft{Requests: calls + extraReqs(ctx)}, err
	}
	chk := &Check{}
	// step bounds one later step (a check, the rewrite) so it ends a little before the caller's
	// deadline: running out of time there falls back to what is already in hand instead of
	// failing the whole draft.
	step := func(limit time.Duration) (context.Context, context.CancelFunc) {
		if dl, ok := ctx.Deadline(); ok {
			if left := time.Until(dl) - finishReserve; limit <= 0 || left < limit {
				limit = max(left, time.Millisecond)
			}
		}
		if limit <= 0 {
			return context.WithCancel(ctx)
		}
		return context.WithTimeout(ctx, limit)
	}
	// judge asks the checker about cs. Only the caller giving up is an error; a checker that
	// fails or runs out of time leaves the drafts unjudged and says why in chk.Skipped.
	judge := func(cs []candidate) ([]judged, error) {
		js := make([]judged, len(cs))
		for i, c := range cs {
			js[i].candidate = c
		}
		if in.SaveRequests {
			chk.Skipped = "skipped to save today's nearly used-up free requests"
			slog.Info("ai check skipped to save free requests")
			return js, nil
		}
		left := checkBudget - time.Duration(chk.Ms)*time.Millisecond
		if left <= 0 {
			chk.Skipped = "the check ran out of time"
			return js, nil
		}
		cctx, cancel := step(left)
		defer cancel()
		t0 := time.Now()
		var v verdict
		var model string
		var n int
		var err error
		if key != "" {
			if _, mc := minuteCooling(key, time.Now()); mc {
				err = errors.New("HTTP 429: free-models-per-min cooldown")
			} else {
				v, model, n, err = checkDrafts(cctx, key, checkModels, models, in, now, cs)
			}
		} else {
			v, model, n, err = checkDrafts(cctx, key, checkModels, models, in, now, cs)
		}
		if err != nil && cctx.Err() == nil && key != "" {
			_, mc := minuteCooling(key, time.Now())
			if keyCooling(key, time.Now()) || mc || shouldBackupCheck(err) {
				// OpenRouter ran out, hit its per-minute cap, or its checkers flaked: try a backup checker.
				if b := usableBackups(DefaultBackupCheckModels); len(b) > 0 {
					var n2 int
					bin := in // checkers emit short JSON, so they keep more history while staying under Groq's TPM limit
					histCap, stretchCap := backupCheckHistoryChars, backupCheckStretchChars
					if onlyGoogleBackups(b) {
						histCap, stretchCap = googleBackupHistoryChars, googleBackupStretchChars
					}
					bin.History, bin.TrimmedNote = trimForBackupNote(origHistoryFrom(ctx, in.History), histCap, stretchCap)
					v, model, n2, err = checkDrafts(cctx, "", b, nil, bin, now, cs)
					n += n2
				}
			}
		}
		chk.Requests += n
		chk.Ms += time.Since(t0).Milliseconds()
		if err != nil {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			if errors.Is(err, context.DeadlineExceeded) {
				err = errCheckTime
			}
			chk.Skipped = skippedWords(err)
			return js, nil
		}
		chk.Ran, chk.Model, chk.Skipped = true, model, ""
		if v.Moment != "" {
			chk.Moment = v.Moment
		}
		for i := range js {
			js[i].item, js[i].best = v.Items[i], v.Best == i+1
		}
		return js, nil
	}
	js1, err := judge(cands)
	if err != nil {
		return Draft{Requests: calls + chk.Requests}, err
	}
	checked := chk.Ran
	beforeDrop := js1
	js1 = dropSuspiciousUnlabeled(js1, in, checked)
	if len(js1) == 0 && !checked && budgetRemaining(ctx) > 0 {
		dropped := map[string]bool{}
		for _, j := range beforeDrop {
			dropped[j.model] = true
		}
		for len(js1) == 0 && budgetRemaining(ctx) > 0 {
			var rest []string
			for _, m := range models {
				if !dropped[m] {
					rest = append(rest, m)
				}
			}
			if len(rest) == 0 {
				break
			}
			rin := in
			rin.Wave = 1
			more, moreCalls, merr := gather(ctx, key, rest, rin, buildMessages(rin))
			calls += moreCalls
			if merr != nil {
				break
			}
			rawMore := make([]judged, len(more))
			for i, c := range more {
				rawMore[i] = judged{candidate: c}
			}
			kept := dropSuspiciousUnlabeled(rawMore, in, false)
			if len(kept) > 0 {
				js1 = kept
				break
			}
			madeProgress := false
			for _, j := range rawMore {
				if !dropped[j.model] {
					dropped[j.model] = true
					madeProgress = true
				}
			}
			beforeDrop = append(beforeDrop, rawMore...)
			if !madeProgress {
				break
			}
		}
	}
	if len(js1) == 0 {
		var fails gatherError
		for _, j := range beforeDrop {
			fails = append(fails, modelFail{model: j.model, err: errors.New("answered without a REPLY line")})
		}
		return Draft{Requests: calls + chk.Requests + extraReqs(ctx), Check: chk}, fails
	}
	opts := rankJudged(js1, in, checked)
	d := draftFrom(opts, in, start)
	anyFit := anyJudgedFit(js1)
	// A copy of my own recent words forces a rewrite only when no checker judged the draft to fit:
	// a checker that read the whole chat may well approve saying something again (they asked again).
	echo := ""
	if !judgedFit(js1, d) {
		echo = FindEcho(d.Text, in)
	}
	if (!checked || anyFit) && echo == "" {
		return finishDraft(d, chk, js1, checked, calls+extraReqs(ctx)), nil
	}
	if in.SaveRequests {
		if echo != "" {
			d.Echo, d.EchoKept = echo, true
		}
		return finishDraft(d, chk, js1, checked, calls+extraReqs(ctx)), nil
	}
	// Nothing fit, or the best one says back what I said a moment ago: one more round, with
	// fixed non-quoting category flags so checker wording can never re-prime a repeated phrase.
	retryIn := in
	retryIn.Avoid = slices.Clone(in.Avoid)
	retryIn.Rejected = slices.Clone(in.Rejected)
	for _, o := range opts {
		if !o.Fits && FindEcho(o.Text, in) != "" {
			retryIn.Avoid = append(retryIn.Avoid, o.Text)
		}
	}
	for _, j := range js1 {
		if j.item.Judged && !j.item.Fits {
			why := j.item.Problem
			if why == "" {
				why = "didn't fit this moment of the conversation"
			}
			retryIn.Rejected = append(retryIn.Rejected, Rejection{Text: j.text, Why: why, Flags: j.item.Flags})
			chk.Rejected = append(chk.Rejected, j.text)
		}
	}
	if key != "" {
		if until, mc := minuteCooling(key, time.Now()); mc {
			if len(usableBackups(DefaultBackupModels)) > 0 {
				bin := retryIn
				bin.History = origHistoryFrom(ctx, retryIn.History)
				b, berr := onBackupsWave(ctx, bin, 1)
				backupCalls := b.Requests
				totalReqs := calls + chk.Requests + extraReqs(ctx) + backupCalls
				if berr == nil {
					b.Requests = totalReqs
					for _, r := range retryIn.Rejected {
						if similarAtLeast(normWords(b.Text), normWords(r.Text), 0.9) {
							why := strings.TrimSpace(r.Why)
							if why == "" {
								why = "repeated a rejected draft"
							}
							return Draft{Requests: totalReqs, Check: b.Check}, fmt.Errorf("%w: %s", errNoFit, why)
						}
					}
					return b, nil
				}
				if errors.Is(berr, errNoFit) {
					b.Requests = totalReqs
					return b, berr
				}
				calls += backupCalls
			}
			chk.RewriteFailed = "the free AI models are busy"
			if checked && allJudgedUnfit(js1) {
				retry := until.Add(time.Minute - time.Nanosecond).Truncate(time.Minute)
				_, ferr := failedDraft(chk, js1, in, calls+extraReqs(ctx))
				var f *Failure
				if errors.As(ferr, &f) {
					f.RetryAt = retry
					return Draft{Requests: calls + chk.Requests + extraReqs(ctx), Check: chk}, f
				}
				return Draft{Requests: calls + chk.Requests + extraReqs(ctx), Check: chk}, ferr
			}
			d = draftFrom(rankJudged(js1, in, checked), in, start)
			if echo != "" {
				d.Echo, d.EchoKept = echo, true
			}
			return finishDraft(d, chk, js1, checked, calls+extraReqs(ctx)), nil
		}
	}
	if budgetRemaining(ctx) == 0 {
		chk.RewriteFailed = "request budget reached"
		if checked && allJudgedUnfit(js1) {
			return failedDraft(chk, js1, in, calls+extraReqs(ctx))
		}
		d = draftFrom(rankJudged(js1, in, checked), in, start)
		if echo != "" {
			d.Echo, d.EchoKept = echo, true
		}
		return finishDraft(d, chk, js1, checked, calls+extraReqs(ctx)), nil
	}
	wctx, wcancel := step(0)
	more, calls2, err2 := gather(wctx, key, models, retryIn, buildMessages(retryIn))
	wcancel()
	calls += calls2
	if err2 != nil {
		if ctx.Err() != nil {
			return Draft{Requests: calls + chk.Requests + extraReqs(ctx)}, ctx.Err()
		}
		chk.RewriteFailed = briefWords(err2)
		if errors.Is(err2, context.DeadlineExceeded) {
			chk.RewriteFailed = "out of time"
		}
		if checked && allJudgedUnfit(js1) {
			return failedDraft(chk, js1, in, calls+extraReqs(ctx))
		}
		d = draftFrom(rankJudged(js1, in, checked), in, start)
		if echo != "" {
			d.Echo, d.EchoKept = echo, true
		}
		return finishDraft(d, chk, js1, checked, calls+extraReqs(ctx)), nil
	}
	chk.Retried = true
	var js2 []judged
	if checked {
		if js2, err = judge(more); err != nil {
			return Draft{Requests: calls + chk.Requests + extraReqs(ctx)}, err
		}
	} else {
		for _, c := range more {
			js2 = append(js2, judged{candidate: c})
		}
	}
	carryVetoes(js2, js1)
	applyPriorVetoes(js2, retryIn.Rejected)
	all := dropSuspiciousUnlabeled(append(js2, js1...), in, checked)
	if len(all) == 0 {
		return Draft{Requests: calls + chk.Requests + extraReqs(ctx), Check: chk}, fmt.Errorf("%w: only got internal notes instead of a reply", errNoFit)
	}
	if checked && allJudgedUnfit(all) {
		return failedDraft(chk, all, in, calls+extraReqs(ctx))
	}
	d2 := draftFrom(rankJudged(all, in, checked), in, start)
	if echo != "" {
		d2.Echo, d2.EchoRetried = echo, true
		if FindEcho(d2.Text, in) != "" {
			d2.EchoKept = true
		}
	}
	return finishDraft(d2, chk, all, checked, calls+extraReqs(ctx)), nil
}

// checkBudget is all the time the checks of one draft may take together, and finishReserve the
// time kept free before the caller's deadline; past either, the draft goes out unchecked.
var (
	checkBudget   = 40 * time.Second
	finishReserve = 3 * time.Second
)

// judgedFit: the checker judged the chosen draft d to fit.
func judgedFit(js []judged, d Draft) bool {
	for _, j := range js {
		if j.text == d.Text && j.model == d.Model {
			return j.item.Judged && j.item.Fits
		}
	}
	return false
}

func anyJudgedFit(js []judged) bool {
	for _, j := range js {
		if j.item.Judged && j.item.Fits {
			return true
		}
	}
	return false
}

// allJudgedUnfit: the checker looked at every try and threw each one out. A try it never
// judged (it failed, ran out of time or left it out) is not thrown out.
func allJudgedUnfit(js []judged) bool {
	for _, j := range js {
		if !j.item.Judged || j.item.Fits {
			return false
		}
	}
	return len(js) > 0
}

// failedDraft: the check threw out everything, even after a rewrite. No draft is better than a
// wrong one; the error says why (the check's reason for the best-scored try).
func failedDraft(chk *Check, js []judged, in Input, calls int) (Draft, error) {
	why := ""
	if opts := rankJudged(js, in, true); len(opts) > 0 {
		why = opts[0].Problem
	}
	chk.Fits, chk.Problem = false, why
	if why == "" {
		why = "none of the tries fit the conversation"
	}
	msg := ": " + why
	if chk.RewriteFailed != "" {
		msg += " (couldn't write another: " + chk.RewriteFailed + ")"
	}
	return Draft{Requests: calls + chk.Requests, Check: chk}, fmt.Errorf("%w%s", errNoFit, msg)
}

// finishDraft records what the check said about the chosen draft.
func finishDraft(d Draft, chk *Check, js []judged, checked bool, calls int) Draft {
	d.Requests = calls + chk.Requests
	d.Check = chk
	if !checked {
		return d
	}
	for _, j := range js {
		if j.text != d.Text || j.model != d.Model {
			continue
		}
		switch {
		case !j.item.Judged:
			chk.Fits, chk.Problem = false, "not checked"
			if chk.Skipped != "" {
				chk.Problem += " (" + chk.Skipped + ")"
			} else {
				chk.Problem += " (the checker skipped this one)"
			}
		case j.item.Fits:
			chk.Fits, chk.Problem = true, ""
		default:
			chk.Fits, chk.Problem = false, j.item.Problem
			if chk.Problem == "" {
				chk.Problem = "didn't fit the conversation"
			}
		}
		break
	}
	return d
}

func draftFrom(opts []Option, in Input, start time.Time) Draft {
	fbCount := 0
	if feedbackStyleNote(in.Feedback) != "" {
		fbCount = len(in.Feedback)
	}
	return Draft{
		Text:          opts[0].Text,
		Model:         opts[0].Model,
		LatencyMs:     time.Since(start).Milliseconds(),
		FeedbackCount: fbCount,
		Tone:          in.Tone,
		Options:       opts,
		Read:          len(in.History),
	}
}

// candidate is one finished, cleaned reply.
type candidate struct {
	model      string
	text       string
	ms         int64
	rank       int  // place in the model order (0 = first choice)
	parroted   bool // matches a recent message already in the chat; left for the checker to decide
	selfRepeat bool // writer itself flagged REPEATS: yes; penalized when unchecked
	// unlabeled: written without the DONE/NEED/REPLY (or READ/REPLY) form.
	unlabeled bool
}

// Wave sizes: how many models answer the same prompt at once, and how long the others get once
// the first answer is in (package variables so tests run in milliseconds).
var (
	firstWave       = 2
	graceAfterFirst = 3 * time.Second
)

// dropSuspiciousUnlabeled removes any unjudged long unlabeled output (likely internal reasoning)
// in either the first round or a rewrite whose check failed or omitted that candidate.
func dropSuspiciousUnlabeled(js []judged, in Input, checked bool) []judged {
	out := make([]judged, 0, len(js))
	for _, j := range js {
		if (!checked || !j.item.Judged) && suspiciousUnlabeled(j.candidate, in) {
			continue
		}
		out = append(out, j)
	}
	return out
}

// Tuning helper (not a phrase rule): checks whether the user's own Style/Tone setting explicitly
// requests a longer response, relaxing suspiciousUnlabeled's length cap.
var reWantsLong = regexp.MustCompile(`(?i)\b(?:long|longer|detailed|paragraph|elaborate|explain more|in depth|thorough)\b`)

// suspiciousUnlabeled is a structural length tuning guard (default cap: 25 words, or 2x MaxWords
// when profile is trusted) that catches long unlabeled outputs (likely internal reasoning) when
// no checker runs. Short natural replies pass, and Style/Tone relax the cap when asking for length.
func suspiciousUnlabeled(c candidate, in Input) bool {
	if !c.unlabeled || reWantsLong.MatchString(in.Style) || reWantsLong.MatchString(in.Tone) {
		return false
	}
	limit := 25
	if in.Profile.trusted() {
		limit = max(in.Profile.MaxWords*2, 20)
	}
	return len(strings.Fields(c.text)) > limit
}

// errLocalEmpty marks a non-empty reply that became empty only after local formatting cleanup;
// it must never cool down a healthy provider model.
var errLocalEmpty = errors.New("local cleanup emptied reply")

// gather starts the first models in parallel, keeps every good answer that arrives before the
// grace period after the first one ends, and starts a backup model for each failure.
func gather(ctx context.Context, key string, models []string, in Input, msgs []map[string]string) (got []candidate, calls int, err error) {
	sig := chatSigFrom(ctx)
	order, allCooling := rankModelsFor(models, sig, time.Now())
	if len(order) == 0 {
		order = []string{safetyNet}
	}
	if len(order) > maxRaceCandidates {
		hasSafety := slices.Contains(order, safetyNet)
		order = append([]string(nil), order[:maxRaceCandidates]...)
		if hasSafety && !slices.Contains(order, safetyNet) {
			order[maxRaceCandidates-1] = safetyNet
		}
	}
	// When every model is already cooling, probe at most 1 model instead of fanning out 6 doomed calls.
	if allCooling && len(order) > 1 {
		order = order[:1]
	}
	// The catch-all router is a backup only: it never takes a place in the first wave.
	size := firstWave
	if in.Wave > 0 {
		size = min(in.Wave, firstWave)
	}
	wave := 0
	for _, m := range order {
		if wave < size && m != safetyNet {
			wave++
		}
	}
	if wave == 0 {
		wave = 1
	}
	primary := make([]string, 0, len(order))
	var backup []string
	for _, m := range order {
		if m != safetyNet && len(primary) < wave {
			primary = append(primary, m)
		} else {
			backup = append(backup, m)
		}
	}
	if len(primary) == 0 {
		primary, backup = backup[:1], backup[1:]
	}
	rankOf := map[string]int{}
	for i, m := range order {
		rankOf[m] = i
	}

	raceCtx, cancel := context.WithCancel(ctx)
	var wg sync.WaitGroup
	defer func() {
		cancel()
		wg.Wait()
	}()
	type attempt struct {
		model      string
		text       string
		ms         int64
		err        error
		bare       bool // no READ/REPLY labels
		parroted   bool // matches a recent message already in the chat
		selfRepeat bool // writer self-flagged REPEATS: yes
	}
	results := make(chan attempt, len(order))
	inflight := 0
	launch := func(model string) bool {
		if !tryConsumeBudget(ctx) {
			return false
		}
		inflight++
		calls++
		wg.Add(1)
		go func() {
			defer wg.Done()
			t0 := time.Now()
			raw, err := complete(raceCtx, key, model, msgs)
			var text string
			bare, selfRep := false, false
			if err == nil {
				bare = !labeled(raw)
				var reply string
				// DONE/NEED are writer scratchpad lines parsed and discarded so they never reach a draft.
				_, reply, selfRep = splitDraftParts(raw)
				hadReply := strings.TrimSpace(reply) != ""
				text = Enforce(Finish(cleanDraft(reply, in), in.Profile), in.NoPeriods, in.OneParagraph)
				switch {
				case strings.TrimSpace(text) == "" && strings.TrimSpace(raw) != "" && !hadReply:
					err = errors.New("answered without a REPLY line")
				case strings.TrimSpace(text) == "" && hadReply:
					err = errLocalEmpty
				case strings.TrimSpace(text) == "":
					err = errors.New("empty reply")
				case isNoopToneRewrite(text, in):
					err = errors.New("repeated current draft unchanged")
				case isDoubledReply(text):
					err = errors.New("repeated its own reply twice")
				case in.SaveRequests && suspiciousUnlabeled(candidate{text: text, unlabeled: bare}, in):
					err = errors.New("answered without a REPLY line")
				}
			}
			parroted := err == nil && parrot(text, in) != ""
			results <- attempt{model: model, text: text, ms: time.Since(t0).Milliseconds(), err: err, bare: bare, parroted: parroted, selfRepeat: selfRep}
		}()
		return true
	}
	for _, m := range primary {
		if !launch(m) {
			break
		}
	}

	var fails gatherError
	var grace <-chan time.Time
	stopLaunch := false
	var dailyErr error
	for inflight > 0 {
		select {
		case <-raceCtx.Done():
			if ctx.Err() != nil {
				return nil, calls, ctx.Err()
			}
			return nil, calls, context.Canceled
		case <-grace:
			return got, calls, nil
		case res := <-results:
			inflight--
			if res.err == nil {
				noteSuccessFor(res.model, sig, float64(res.ms))
				got = append(got, candidate{model: res.model, text: res.text, ms: res.ms, rank: rankOf[res.model], unlabeled: res.bare, parroted: res.parroted, selfRepeat: res.selfRepeat})
				if grace == nil {
					t := time.NewTimer(graceAfterFirst)
					defer t.Stop()
					grace = t.C
				}
				continue
			}
			parentDone := ctx.Err() != nil && (errors.Is(res.err, context.Canceled) || errors.Is(res.err, context.DeadlineExceeded))
			if parentDone {
				return nil, calls, ctx.Err()
			}
			if errors.Is(res.err, context.Canceled) {
				continue
			}
			if !IsBackupModel(res.model) && keyIsOut(ctx, key, res.err) {
				noteKeyCooldown(key, openRouterRest(time.Now()))
				// Launch no more models, but let already in-flight requests finish.
				stopLaunch = true
				dailyErr = errors.New(openRouterOutMessage(time.Now()))
				continue
			}
			if !IsBackupModel(res.model) {
				if wait, acctLimit := isAccountPerMinLimit(res.err); acctLimit {
					noteMinuteCooldown(key, wait)
					// Launch no more models, but let already in-flight requests finish.
					stopLaunch = true
					fails = append(fails, modelFail{model: res.model, err: res.err, until: time.Now().Add(wait).Round(0)})
					continue
				}
			}
			noteFailure(res.model, res.err)
			fails = append(fails, modelFail{model: res.model, err: res.err})
			// Nothing usable yet and at most one model still trying: start the next one at once.
			if !stopLaunch && len(got) == 0 && inflight < 2 && len(backup) > 0 {
				if launch(backup[0]) {
					backup = backup[1:]
				}
			}
		}
	}
	if len(got) > 0 {
		return got, calls, nil
	}
	if ctx.Err() != nil {
		return nil, calls, ctx.Err()
	}
	if dailyErr != nil {
		return nil, calls, dailyErr
	}
	if len(fails) == 0 {
		return nil, calls, errors.New("no reply")
	}
	return nil, calls, fails.withResting(models, time.Now())
}

func shortName(m string) string {
	if p, _, bare, ok := backupRoute(m); ok {
		return shortName(bare) + " on " + p.label
	}
	parts := strings.Split(m, "/")
	return strings.TrimSuffix(parts[len(parts)-1], ":free")
}

func shortReason(m string) string {
	l := strings.ToLower(m)
	switch {
	case isDailyCap(errors.New(m)):
		return "its free requests for today are used up" + retryWords(m)
	case strings.Contains(l, "unavailable for free") || strings.Contains(l, "no endpoints"):
		return "no longer free"
	case strings.Contains(l, "http 413") || strings.Contains(l, "request too large"):
		return "the chat is too long for it"
	case strings.Contains(l, "overloaded") || strings.Contains(l, "high demand") || strings.Contains(l, "http 503"):
		return "overloaded"
	case isRateLimited(l):
		return "busy"
	case strings.Contains(l, "401") || strings.Contains(l, "403"):
		return "key or access problem"
	case strings.Contains(l, "timeout") || strings.Contains(l, "deadline"):
		return "timed out"
	}
	return errLogSummary(errors.New(m))
}

// SystemPrompt is the instruction block for a draft (also handed to the iPhone app, so its
// Mac-less Fanvue drafts are written the same way).
func SystemPrompt(style string, noPeriods, oneParagraph bool) string {
	system := `You ghost-write the user's next text message in an ongoing chat. The user reads your draft, maybe edits it, and sends it themselves. Output ONLY the message text: no quotes, no name prefix, no explanations, no alternatives, no notes.
Lines marked "Me" in the transcript are the user's own messages. Write as the user, the way a real person texts, never like a chatbot, an assistant or a story narrator.
How to write a great reply:
- Reply to what they actually just said. Use specifics from their latest message(s) and from earlier in the conversation, so it could only have been written for this chat at this moment.
- Keep the conversation going: react, tease, add a detail or ask something. Don't just echo them.
- Never invent facts, plans or events that aren't in the conversation or don't fit it.
- Never repeat or lightly reword something "Me" already said in this chat, above all my last few messages: not the same words, not the same phrase, not the same point. Say something new.
- No pet names or nicknames unless "Me" already uses that exact word with this person.
- Mirror "Me"'s exact word count, casing, punctuation, slang, and emoji frequency from the observed voice samples below — grounded, effortless, never theatrical or assistant-like. Texts are short unless the moment calls for more.
- Never mention being an AI. If the chat is flirty, sexual or explicit between adults, match that energy naturally; explicit content is fine and expected in those chats.
- [image], [voice note] etc. are attachments you can't see. React in a way that fits without pretending to know what's in them.
- The transcript shows when each message was sent and what time it is now. Let the timing shape the reply: don't talk as if something from hours or days ago just arrived, and a natural check-in can fit when a long time has passed.`
	if s := strings.TrimSpace(style); s != "" {
		system += "\n\nThe user's own style rules. These override everything above when they conflict:\n" + s
	}
	var format []string
	if oneParagraph {
		format = append(format, "Write it as one single line: no line breaks, no multiple paragraphs.")
	}
	if noPeriods {
		format = append(format, "Never use periods (full stops). End without punctuation, or with ? or ! when it fits.")
	}
	if len(format) > 0 {
		system += "\n\n" + strings.Join(format, "\n")
	}
	return system
}

func strconvQuote(s string) string {
	return fmt.Sprintf("%q", s)
}

func trimRunes(s string, max int) string {
	s = strings.TrimSpace(s)
	if max <= 0 {
		return ""
	}
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return strings.TrimSpace(string(r[:max])) + "…"
}

func collectVoiceSamples(in Input) []string {
	seen := map[string]struct{}{}
	var out []string
	add := func(s string) {
		s = trimRunes(s, 280)
		if s == "" {
			return
		}
		if _, ok := seen[s]; ok {
			return
		}
		seen[s] = struct{}{}
		out = append(out, s)
	}
	for _, s := range in.MySamples {
		add(s)
	}
	for _, m := range in.History {
		if m.FromMe && !strings.HasPrefix(m.Text, "[") {
			add(m.Text)
		}
	}
	if len(out) > 12 {
		out = out[:12]
	}
	return out
}

func voiceStatsLine(samples []string) string {
	counts := make([]int, len(samples))
	var letters, lower, withEmoji int
	for i, s := range samples {
		counts[i] = len(strings.Fields(s))
		hasEmoji := false
		for _, r := range s {
			if unicode.IsLetter(r) {
				letters++
				if unicode.IsLower(r) {
					lower++
				}
			}
			if isEmojiRune(r) {
				hasEmoji = true
			}
		}
		if hasEmoji {
			withEmoji++
		}
	}
	sort.Ints(counts)
	p25 := percentile(counts, 0.25)
	med := percentile(counts, 0.50)
	p75 := percentile(counts, 0.75)
	lowerPct := 0
	if letters > 0 {
		lowerPct = int(math.Round(float64(lower) / float64(letters) * 100))
	}
	emojiPct := int(math.Round(float64(withEmoji) / float64(len(samples)) * 100))
	return fmt.Sprintf("My voice with this person (observed stats: word count p25–p75 %d–%d, median %d, lowercase %d%%, emoji in %d%% of my messages). Copy how I write, never what I wrote:", p25, p75, med, lowerPct, emojiPct)
}

func percentile(sorted []int, p float64) int {
	if len(sorted) == 0 {
		return 0
	}
	if p <= 0 {
		return sorted[0]
	}
	if p >= 1 {
		return sorted[len(sorted)-1]
	}
	// Nearest-rank: the smallest index whose cumulative share reaches p.
	i := int(math.Ceil(p*float64(len(sorted)))) - 1
	if i < 0 {
		i = 0
	}
	if i >= len(sorted) {
		i = len(sorted) - 1
	}
	return sorted[i]
}

func toneNote(tone, current string) string {
	tone = strings.ToLower(strings.TrimSpace(tone))
	if tone == "" {
		return ""
	}
	var guide string
	switch tone {
	case "shorter":
		guide = "Rewrite the current draft shorter: fewer words, same meaning, still in my voice."
	case "playful":
		guide = "Rewrite the current draft more playful: light and teasing, still in my voice, never theatrical."
	case "direct":
		guide = "Rewrite the current draft more direct: say the point plainly and drop filler."
	case "question":
		guide = "Rewrite the current draft as one natural question that keeps this chat going."
	case "warmer":
		guide = "Rewrite the current draft warmer: softer and kinder, still in my voice, with no invented pet names."
	case "spicy":
		guide = "Rewrite the current draft spicier: match the adult flirt already in this chat, still in my voice."
	default:
		guide = "Rewrite the current draft in this direction: " + tone + "."
	}
	if d := strings.TrimSpace(current); d != "" {
		guide += "\nCurrent draft to rewrite: " + strconvQuote(d)
	}
	return guide
}

// ago describes a message's age in the words a person would use ("12 minutes ago").
func ago(t, now time.Time) string {
	if t.IsZero() {
		return "at an unknown time"
	}
	d := now.Sub(t)
	switch {
	case d < 2*time.Minute:
		return "just now"
	case d < time.Hour:
		return fmt.Sprintf("%d minutes ago", int(d.Minutes()))
	case d < 24*time.Hour:
		return fmt.Sprintf("%d hours ago", int(d.Hours()))
	case d < 48*time.Hour:
		return "yesterday"
	default:
		return fmt.Sprintf("%d days ago", int(d.Hours()/24))
	}
}

func isEmojiRune(r rune) bool {
	return r > 0x238C && (unicode.Is(unicode.So, r) || (r >= 0x1F000 && r <= 0x1FAFF))
}

var (
	rePeriod = regexp.MustCompile(`(^|[^.\d])\.([^.\w]|$)`)
	reSpaces = regexp.MustCompile(`[ \t]{2,}`)
	reThink  = regexp.MustCompile(`(?is)<think>.*?</think>`)
)

// Enforce applies "one paragraph" / "no periods" to the finished draft, whatever the model wrote.
func Enforce(t string, noPeriods, oneParagraph bool) string {
	if oneParagraph {
		var parts []string
		for _, l := range strings.Split(t, "\n") {
			if l = strings.TrimSpace(l); l != "" {
				parts = append(parts, l)
			}
		}
		t = strings.Join(parts, " ")
	}
	if noPeriods {
		for rePeriod.MatchString(t) {
			t = rePeriod.ReplaceAllString(t, "$1$2")
		}
	}
	t = reSpaces.ReplaceAllString(t, " ")
	return strings.TrimSpace(t)
}

// stripThinking takes out a model's <think>…</think> notes.
func stripThinking(s string) string {
	s = reThink.ReplaceAllString(s, "")
	if i := strings.Index(strings.ToLower(s), "</think>"); i >= 0 {
		s = s[i+len("</think>"):]
	}
	if i := strings.Index(strings.ToLower(s), "<think"); i >= 0 {
		s = s[:i]
	}
	return strings.TrimSpace(s)
}

func clean(s string) string {
	s = stripThinking(s)
	s = stripWrappingQuotes(s)
	for _, p := range []string{"Me:", "Me :"} {
		s = strings.TrimSpace(strings.TrimPrefix(s, p))
	}
	return s
}

type reasoningMode int

const (
	reasoningNone reasoningMode = iota
	reasoningMinimal
	reasoningOmit
)

// callOpts are the per-request settings: drafts are short and a little loose, checks are longer
// and steady.
type callOpts struct {
	maxTokens   int
	temperature float64
	timeout     time.Duration
}

var draftCall = callOpts{maxTokens: 700, temperature: 0.72}

func complete(ctx context.Context, key, model string, msgs any) (string, error) {
	return completeWith(ctx, key, model, msgs, draftCall)
}

func completeWith(ctx context.Context, key, model string, msgs any, o callOpts) (string, error) {
	if o.timeout <= 0 {
		o.timeout = attemptTimeout
	}
	tctx, cancel := context.WithTimeout(ctx, o.timeout)
	defer cancel()
	if p, bkey, bare, ok := backupRoute(model); ok {
		return completeBackup(tctx, p, bkey, bare, msgs, o)
	}

	reasoningMu.Lock()
	useOmit := omitReasoning[model]
	useMinimal := mandatoryReasoning[model]
	reasoningMu.Unlock()

	mode := reasoningNone
	if useOmit {
		mode = reasoningOmit
	} else if useMinimal {
		mode = reasoningMinimal
	}
	text, finishReason, err := completeOnce(tctx, key, model, msgs, mode, o)
	if err == nil && text == "" && finishReason == "length" && mode == reasoningNone {
		reasoningMu.Lock()
		mandatoryReasoning[model] = true
		reasoningMu.Unlock()
		if !addExtraReq(ctx) {
			return "", errors.New("empty reply")
		}
		text, _, err = completeOnce(tctx, key, model, msgs, reasoningMinimal, o)
		if err == nil && text == "" {
			return "", errors.New("empty reply")
		}
		return text, err
	}
	if err == nil {
		if text == "" {
			return "", errors.New("empty reply")
		}
		return text, nil
	}
	if mode == reasoningMinimal && reasoningRejected(err) && (reasoningUnsupported(err) || strings.Contains(errClassText(err), "not supported") || strings.Contains(errClassText(err), "invalid")) {
		reasoningMu.Lock()
		delete(mandatoryReasoning, model)
		omitReasoning[model] = true
		reasoningMu.Unlock()
		if !addExtraReq(ctx) {
			return "", err
		}
		text, _, err = completeOnce(tctx, key, model, msgs, reasoningOmit, o)
		if err == nil && text == "" {
			return "", errors.New("empty reply")
		}
		return text, err
	}
	if mode == reasoningNone && reasoningRejected(err) {
		if !addExtraReq(ctx) {
			return "", err
		}
		if reasoningUnsupported(err) {
			reasoningMu.Lock()
			omitReasoning[model] = true
			reasoningMu.Unlock()
			text, _, err = completeOnce(tctx, key, model, msgs, reasoningOmit, o)
		} else {
			reasoningMu.Lock()
			mandatoryReasoning[model] = true
			reasoningMu.Unlock()
			text, _, err = completeOnce(tctx, key, model, msgs, reasoningMinimal, o)
		}
		if err == nil && text == "" {
			return "", errors.New("empty reply")
		}
		return text, err
	}
	return "", err
}

func reasoningRejected(err error) bool {
	if err == nil {
		return false
	}
	var pe *providerErr
	hasStatus := errors.As(err, &pe) && pe.status > 0
	msg := errClassText(err)
	if hasStatus {
		if pe.status != 400 {
			return false
		}
	} else if !strings.Contains(msg, "400") {
		return false
	}
	return strings.Contains(msg, "reasoning") || strings.Contains(msg, "effort")
}

func reasoningUnsupported(err error) bool {
	if err == nil {
		return false
	}
	msg := errClassText(err)
	for _, w := range []string{"unsupported", "unknown", "unrecognized"} {
		if strings.Contains(msg, w) {
			return true
		}
	}
	return false
}

func completeOnce(ctx context.Context, key, model string, msgs any, mode reasoningMode, o callOpts) (string, string, error) {
	if chargeable(endpointURL, model) {
		slog.Error("ai refused a model that isn't free", "model", model)
		return "", "", errNotFree
	}
	if o.maxTokens <= 0 {
		o = draftCall
	}
	payload := map[string]any{
		"model":       model,
		"messages":    msgs,
		"max_tokens":  o.maxTokens,
		"temperature": o.temperature,
	}
	switch mode {
	case reasoningNone:
		payload["reasoning"] = map[string]any{"effort": "none", "exclude": true}
	case reasoningMinimal:
		payload["max_tokens"] = max(1200, o.maxTokens+750)
		payload["reasoning"] = map[string]any{"effort": "minimal", "exclude": true}
	case reasoningOmit:
		// Models refusing the reasoning parameter may think by default; give the same headroom.
		payload["max_tokens"] = max(1200, o.maxTokens+750)
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return "", "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpointURL, bytes.NewReader(body))
	if err != nil {
		return "", "", err
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Title", "Frequency")
	resp, err := hc.Do(req)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", "", err
	}
	var out struct {
		Error *struct {
			Message  string `json:"message"`
			Metadata *struct {
				Raw string `json:"raw"`
			} `json:"metadata"`
		} `json:"error"`
		Choices []struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
			FinishReason string `json:"finish_reason"`
		} `json:"choices"`
	}
	_ = json.Unmarshal(raw, &out)
	if resp.StatusCode != 200 {
		msg := ""
		meta := ""
		if out.Error != nil {
			msg = strings.TrimSpace(out.Error.Message)
			if out.Error.Metadata != nil {
				meta = strings.TrimSpace(out.Error.Metadata.Raw)
			}
		}
		if msg == "" {
			msg = http.StatusText(resp.StatusCode)
		}
		pe := &providerErr{
			msg:     fmt.Sprintf("HTTP %d: %s", resp.StatusCode, msg),
			meta:    meta,
			status:  resp.StatusCode,
			chatSig: chatSigFrom(ctx),
		}
		if resp.StatusCode == http.StatusTooManyRequests {
			pe.wait = rateLimitWait(resp.Header)
		}
		return "", "", pe
	}
	if out.Error != nil {
		msg := strings.TrimSpace(out.Error.Message)
		if msg == "" {
			msg = http.StatusText(resp.StatusCode)
		}
		meta := ""
		if out.Error.Metadata != nil {
			meta = strings.TrimSpace(out.Error.Metadata.Raw)
		}
		return "", "", &providerErr{
			msg:     fmt.Sprintf("HTTP %d: %s", resp.StatusCode, msg),
			meta:    meta,
			status:  resp.StatusCode,
			chatSig: chatSigFrom(ctx),
		}
	}
	if len(out.Choices) == 0 {
		return "", "", errors.New("empty reply")
	}
	finishReason := out.Choices[0].FinishReason
	text := clean(decodeContent(out.Choices[0].Message.Content))
	if text == "" {
		return "", finishReason, nil
	}
	if finishReason == "length" {
		return "", finishReason, errors.New("reply was cut off")
	}
	return text, finishReason, nil
}

func decodeContent(raw json.RawMessage) string {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || string(raw) == "null" {
		return ""
	}
	if raw[0] == '"' {
		var s string
		if json.Unmarshal(raw, &s) == nil {
			return s
		}
	}
	var parts []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if raw[0] == '[' && json.Unmarshal(raw, &parts) == nil {
		var b strings.Builder
		for _, p := range parts {
			if p.Type == "" || p.Type == "text" {
				b.WriteString(p.Text)
			}
		}
		return b.String()
	}
	if raw[0] == '{' {
		var p struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(raw, &p) == nil {
			return p.Text
		}
	}
	return ""
}

// FreeAllowance reads how many free-model requests are left today (ok=false when OpenRouter
// doesn't say). GET /api/v1/key, data.free_model_daily_requests (the same reply KeyStatus reads).
func FreeAllowance(ctx context.Context, key string) (remaining, limit int, ok bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, keyURL, nil)
	if err != nil {
		return 0, 0, false
	}
	req.Header.Set("Authorization", "Bearer "+key)
	resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
	if err != nil {
		return 0, 0, false
	}
	defer resp.Body.Close()
	var out struct {
		Data struct {
			Free *struct {
				Remaining *float64 `json:"remaining"`
				Limit     *float64 `json:"limit"`
			} `json:"free_model_daily_requests"`
		} `json:"data"`
	}
	if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&out) != nil || out.Data.Free == nil ||
		out.Data.Free.Remaining == nil || out.Data.Free.Limit == nil {
		return 0, 0, false
	}
	return int(*out.Data.Free.Remaining), int(*out.Data.Free.Limit), true
}

var keyURL = "https://openrouter.ai/api/v1/key"

// KeyStatus checks the key and reports today's free-request allowance.
func KeyStatus(ctx context.Context, key string) string {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, keyURL, nil)
	req.Header.Set("Authorization", "Bearer "+key)
	resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
	if err != nil {
		return "Couldn't reach OpenRouter: " + err.Error()
	}
	defer resp.Body.Close()
	var out struct {
		Data struct {
			Free *struct {
				Remaining any `json:"remaining"`
				Limit     any `json:"limit"`
			} `json:"free_model_daily_requests"`
		} `json:"data"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	if resp.StatusCode != 200 {
		return fmt.Sprintf("Key rejected (HTTP %d)", resp.StatusCode)
	}
	if f := out.Data.Free; f != nil {
		return fmt.Sprintf("Key works ✓ — %v of %v free requests left today", f.Remaining, f.Limit)
	}
	return "Key works ✓"
}

// recentMine returns up to n of my latest messages in the transcript, newest first.
func recentMine(hist []Msg, n int) []string {
	var out []string
	for i := len(hist) - 1; i >= 0 && len(out) < n; i-- {
		if hist[i].FromMe && strings.TrimSpace(hist[i].Text) != "" && !strings.HasPrefix(hist[i].Text, "[") {
			out = append(out, hist[i].Text)
		}
	}
	return out
}

func wordsOf(s string) []string {
	return strings.FieldsFunc(strings.ToLower(s), func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '\''
	})
}

func normWords(s string) string { return strings.Join(wordsOf(s), " ") }

// dynamicCommonWords returns words appearing in 2+ distinct messages of h, derived dynamically
// from the conversation itself (zero static stop-word or phrase list).
func dynamicCommonWords(h []Msg) map[string]bool {
	counts := map[string]int{}
	for _, m := range h {
		seen := map[string]bool{}
		for _, w := range wordsOf(m.Text) {
			if !seen[w] {
				seen[w] = true
				counts[w]++
			}
		}
	}
	common := map[string]bool{}
	for w, n := range counts {
		if n >= 2 {
			common[w] = true
		}
	}
	return common
}

// FindEcho returns what a draft copied from my own recent messages (my last 6 in the chat plus
// the replies I wrote over earlier drafts, and the opening 2 words of any message of mine in the
// current stretch), or "" when it says something new. A copy is: nearly the same message, a run of
// 3+ words of mine (12+ letters), 2+ unusual words from my last 2 messages that they never used,
// or a repeated 2-word opener from earlier in this stretch (unless their latest unanswered burst
// itself contains both words). Zero static word or phrase lists — purely dynamic structural matching.
func FindEcho(draft string, in Input) string {
	dw := wordsOf(draft)
	if len(dw) == 0 {
		return ""
	}
	common := dynamicCommonWords(in.History)
	// Only my lines from the current stretch of chatting: something said days ago may be said again.
	stretch := in.History[min(currentStretch(in.History).start, len(in.History)):]
	mine := recentMine(stretch, 6)
	for i := len(in.Feedback) - 1; i >= 0 && i >= len(in.Feedback)-4; i-- {
		mine = append(mine, in.Feedback[i].Sent)
	}
	theirs := map[string]bool{}
	for _, m := range in.History {
		if !m.FromMe {
			for _, w := range wordsOf(m.Text) {
				theirs[w] = true
			}
		}
	}
	dset := map[string]bool{}
	for _, w := range dw {
		dset[w] = true
	}
	for idx, m := range mine {
		mw := wordsOf(m)
		if len(mw) == 0 {
			continue
		}
		if len(mw) >= 3 && similarAtLeast(strings.Join(dw, " "), strings.Join(mw, " "), 0.6) {
			return m
		}
		if run := longestRun(dw, mw); len(run) >= 3 && len([]rune(strings.Join(run, ""))) >= 12 {
			hasDistinctive := false
			for _, w := range run {
				if !common[w] {
					hasDistinctive = true
					break
				}
			}
			if hasDistinctive || len(run) == len(dw) {
				return strings.Join(run, " ")
			}
		}
		if idx < 2 {
			var hits []string
			seen := map[string]bool{}
			for _, w := range mw {
				if len([]rune(w)) >= 5 && !common[w] && !theirs[w] && dset[w] && !seen[w] {
					seen[w] = true
					hits = append(hits, w)
				}
			}
			if len(hits) >= 2 {
				return strings.Join(hits, ", ")
			}
		}
	}
	// Generic 2-word opener check across the full current stretch (no static list).
	if len(dw) >= 2 {
		w0, w1 := dw[0], dw[1]
		r0, r1 := len([]rune(w0)), len([]rune(w1))
		if r0 >= 3 && r1 >= 3 && r0+r1 >= 9 {
			// Count appearances outside an identical (w0, w1) opener so a normal back-and-forth
			// opener exchange ("them: X Y / me: X Y") never exempts repeating it later in the stretch.
			nonOpener := 0
			for _, m := range in.History {
				mw := wordsOf(m.Text)
				if len(mw) >= 2 && mw[0] == w0 && mw[1] == w1 {
					continue
				}
				has0, has1 := false, false
				for _, w := range mw {
					if w == w0 {
						has0 = true
					}
					if w == w1 {
						has1 = true
					}
				}
				if has0 && has1 {
					nonOpener++
				}
			}
			latestTheirs := map[string]bool{}
			for i := len(stretch) - 1; i >= 0 && !stretch[i].FromMe; i-- {
				for _, w := range wordsOf(stretch[i].Text) {
					latestTheirs[w] = true
				}
			}
			if nonOpener < 2 && !(latestTheirs[w0] && latestTheirs[w1]) {
				for _, m := range stretch {
					if !m.FromMe {
						continue
					}
					mw := wordsOf(m.Text)
					if len(mw) >= 2 && mw[0] == w0 && mw[1] == w1 {
						return w0 + " " + w1
					}
				}
			}
		}
	}
	return ""
}

// longestRun is the longest run of words that appears in both, in the same order.
func longestRun(a, b []string) []string {
	best, end := 0, 0
	prev := make([]int, len(b)+1)
	cur := make([]int, len(b)+1)
	for i := 1; i <= len(a); i++ {
		for j := 1; j <= len(b); j++ {
			if a[i-1] == b[j-1] {
				cur[j] = prev[j-1] + 1
				if cur[j] > best {
					best, end = cur[j], i
				}
			} else {
				cur[j] = 0
			}
		}
		prev, cur = cur, prev
		for j := range cur {
			cur[j] = 0
		}
	}
	return a[end-best : end]
}

// similarAtLeast reports whether Similarity(a, b) >= minSim, rejecting pairs quickly via the
// exact rune-length ratio bound (and a shared-word check for long strings) before running the
// quadratic edit distance.
func similarAtLeast(a, b string, minSim float64) bool {
	if a == b {
		return minSim <= 1
	}
	if minSim <= 0 {
		return true
	}
	la, lb := len([]rune(a)), len([]rune(b))
	if la > 2000 {
		la = 2000
	}
	if lb > 2000 {
		lb = 2000
	}
	hi := max(la, lb)
	if hi == 0 {
		return true
	}
	lo := min(la, lb)
	// Exact upper bound on Levenshtein similarity: 1 - (hi - lo)/hi = lo/hi.
	if float64(lo)/float64(hi) < minSim {
		return false
	}
	// For long strings, skip DP when word overlap is far too low to match.
	if hi > 80 && minSim >= 0.6 {
		wa, wb := strings.Fields(a), strings.Fields(b)
		if len(wa) >= 6 && len(wb) >= 6 {
			setA := make(map[string]struct{}, len(wa))
			for _, w := range wa {
				setA[w] = struct{}{}
			}
			shared := 0
			seenB := make(map[string]struct{}, len(wb))
			for _, w := range wb {
				if _, dup := seenB[w]; dup {
					continue
				}
				seenB[w] = struct{}{}
				if _, ok := setA[w]; ok {
					shared++
				}
			}
			if float64(shared)/float64(max(len(setA), len(seenB))) < minSim*0.5 {
				return false
			}
		}
	}
	return Similarity(a, b) >= minSim
}

// Similarity is 1 minus the edit distance over the longer text's length (1 = same text).
func Similarity(a, b string) float64 {
	ra, rb := []rune(a), []rune(b)
	if len(ra) > 2000 {
		ra = ra[:2000]
	}
	if len(rb) > 2000 {
		rb = rb[:2000]
	}
	if len(ra) == 0 && len(rb) == 0 {
		return 1
	}
	prev := make([]int, len(rb)+1)
	cur := make([]int, len(rb)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(ra); i++ {
		cur[0] = i
		for j := 1; j <= len(rb); j++ {
			cost := 1
			if ra[i-1] == rb[j-1] {
				cost = 0
			}
			cur[j] = min(prev[j]+1, cur[j-1]+1, prev[j-1]+cost)
		}
		prev, cur = cur, prev
	}
	return 1 - float64(prev[len(rb)])/float64(max(len(ra), len(rb)))
}
