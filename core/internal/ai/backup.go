package ai

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Backups. OpenRouter's free models write every draft while its free daily requests last. Once
// OpenRouter says they are used up, drafts come from free models on Groq, then Google AI Studio,
// until OpenRouter's allowance comes back. Groq's free plan requires no card; Google AI Studio stays
// on its free tier only when the user's API key belongs to a project without billing enabled (code
// cannot inspect a Google project's billing state).

type backupProvider struct {
	name, label string
	url         string // chat completions (OpenAI-compatible)
	modelsURL   string // a cheap authenticated GET, to test a key
}

// backupProviders are package variables so tests can point them at a fake server.
var backupProviders = map[string]*backupProvider{
	"groq": {name: "groq", label: "Groq",
		url: "https://api.groq.com/openai/v1/chat/completions", modelsURL: "https://api.groq.com/openai/v1/models"},
	"google": {name: "google", label: "Google AI Studio",
		url: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions", modelsURL: "https://generativelanguage.googleapis.com/v1beta/openai/models"},
}

// BackupProviders lists the backups in the order they are tried.
var BackupProviders = []string{"groq", "google"}

// DefaultBackupModels write drafts on the backups, Groq first. A model is "<provider>:<model id>".
// Groq's free plan gives each model 100 requests a day (console.groq.com/docs/rate-limits, 21 Dec
// 2026), so its best checker, Qwen, writes only when nothing else can.
var DefaultBackupModels = []string{
	"groq:openai/gpt-oss-120b",
	"groq:openai/gpt-oss-20b",
	"google:gemma-4-31b-it",
	"google:gemma-4-26b-a4b-it",
	"groq:qwen/qwen3.8-27b",
}

// DefaultBackupCheckModels judge drafts on the backups, best judge first. Measured with
// made-up chats on 21 Dec 2026 (drafts known to be wrong or right for the moment): Qwen got 12 of
// 13 right, gpt-oss-20b 9 of 13; Gemma 26B let a draft through that restarted the conversation, so it comes last.
var DefaultBackupCheckModels = []string{"groq:qwen/qwen3.8-27b", "google:gemma-4-31b-it", "google:gemma-4-26b-a4b-it"}

// backupCheckWait is how long one backup checker may take (they answer in 1 to 3 seconds when well).
const backupCheckWait = 6 * time.Second

var (
	backupMu   sync.RWMutex
	backupKeys = map[string]string{}
	// backupRefused holds the providers that refused their key, until it works or is replaced.
	backupRefused = map[string]bool{}
)

// BackupProblems says which saved keys their provider refuses, for Settings.
func BackupProblems() map[string]string {
	backupMu.RLock()
	defer backupMu.RUnlock()
	out := map[string]string{}
	for name := range backupRefused {
		if p := backupProviders[name]; p != nil && backupKeys[name] != "" {
			out[name] = p.label + " refuses this key. Replace it with a new one."
		}
	}
	return out
}

// keyRefused says the provider turned the key down. Google answers a bad key with HTTP 400 and
// API_KEY_INVALID ("API key not valid"), Groq with 401. A 403 is about the key only when it says so:
// otherwise it is the provider refusing this network or account (a VPN, a region), and a new key
// wouldn't help.
func keyRefused(err error) bool {
	if err == nil {
		return false
	}
	l := strings.ToLower(err.Error())
	keyWords := strings.Contains(l, "api_key_invalid") || strings.Contains(l, "api key not valid") || strings.Contains(l, "invalid api key") ||
		strings.Contains(l, "api key expired") || strings.Contains(l, "invalid_api_key") || strings.Contains(l, "no auth credentials")
	return strings.Contains(l, "http 401") || keyWords
}

func noteBackupKey(provider string, status int, err error) {
	backupMu.Lock()
	defer backupMu.Unlock()
	switch {
	case keyRefused(err):
		if !backupRefused[provider] {
			slog.Warn("ai backup key refused", "provider", provider, "status", status)
		}
		backupRefused[provider] = true
	case status == http.StatusOK:
		delete(backupRefused, provider)
	}
}

// SetBackupKey sets (or, with "", removes) a backup provider's key. Keys live in memory here and
// in the app's encrypted store; they are never logged.
func SetBackupKey(provider, key string) error {
	if _, ok := backupProviders[provider]; !ok {
		return fmt.Errorf("unknown backup %q", provider)
	}
	backupMu.Lock()
	defer backupMu.Unlock()
	if strings.TrimSpace(key) == "" {
		delete(backupKeys, provider)
	} else {
		backupKeys[provider] = strings.TrimSpace(key)
	}
	delete(backupRefused, provider)
	healthMu.Lock() // what its models couldn't do with the old key says nothing about the new one
	for m := range modelHealth.cooldownUntil {
		if strings.HasPrefix(m, provider+":") {
			delete(modelHealth.cooldownUntil, m)
		}
	}
	healthMu.Unlock()
	return nil
}

// HasBackup reports whether a provider's key is set.
func HasBackup(provider string) bool {
	backupMu.RLock()
	defer backupMu.RUnlock()
	return backupKeys[provider] != ""
}

func hasAnyBackup() bool {
	for _, p := range BackupProviders {
		if HasBackup(p) {
			return true
		}
	}
	return false
}

// backupRoute resolves "<provider>:<model>" to its provider, key and bare model id.
func backupRoute(model string) (p *backupProvider, key, bare string, ok bool) {
	name, bare, found := strings.Cut(model, ":")
	if !found || strings.Contains(name, "/") {
		return nil, "", "", false
	}
	p, ok = backupProviders[name]
	if !ok {
		return nil, "", "", false
	}
	backupMu.RLock()
	key = backupKeys[name]
	backupMu.RUnlock()
	return p, key, bare, true
}

// IsBackupModel says the model runs on a backup provider, not OpenRouter.
func IsBackupModel(model string) bool {
	_, _, _, ok := backupRoute(model)
	return ok
}

// BackupLabel is the provider's name for people ("Groq"), "" for OpenRouter models.
func BackupLabel(model string) string {
	if p, _, _, ok := backupRoute(model); ok {
		return p.label
	}
	return ""
}

// usable keeps the backup models whose provider has a key.
func usableBackups(models []string) []string {
	var out []string
	for _, m := range models {
		if p, key, _, ok := backupRoute(m); ok && key != "" && p != nil {
			out = append(out, m)
		}
	}
	return out
}

// completeBackup asks a backup provider. Reasoning models are told to think little and not to
// return their thinking, and get room for it in max_tokens.
func completeBackup(ctx context.Context, p *backupProvider, key, model string, msgs any, o callOpts) (string, error) {
	if key == "" {
		return "", fmt.Errorf("no %s key", p.label)
	}
	if o.maxTokens <= 0 {
		o = draftCall
	}
	payload := map[string]any{"model": model, "messages": msgs, "max_tokens": o.maxTokens, "temperature": o.temperature}
	if p.name == "groq" {
		switch {
		case strings.Contains(model, "gpt-oss"):
			payload["reasoning_effort"] = "low"
			payload["include_reasoning"] = false
			payload["max_tokens"] = max(1500, o.maxTokens+1000)
		case strings.Contains(model, "qwen"):
			payload["reasoning_effort"] = "none"
		}
	}
	if p.name == "google" {
		// Gemma 4 can think first ("minimal" is off). If it does anyway there is room for the reply.
		payload["max_tokens"] = max(2000, o.maxTokens+1200)
		if _, refused := noEffort.Load(model); !refused {
			payload["reasoning_effort"] = "minimal"
		}
	}
	text, status, err := askBackup(ctx, p, key, payload)
	noteBackupKey(p.name, status, err)
	if _, sent := payload["reasoning_effort"]; sent && p.name == "google" && status == http.StatusBadRequest && !keyRefused(err) {
		// Not every version takes the setting: ask without it, and remember.
		slog.Warn("ai backup refused the thinking setting, asking without it", "model", model, "err", errLogSummary(err))
		delete(payload, "reasoning_effort")
		if text, status, err = askBackup(ctx, p, key, payload); err == nil {
			noEffort.Store(model, true)
		}
	}
	noteBackupKey(p.name, status, err)
	return text, err
}

// noEffort holds the Google models that refuse the thinking setting (until the app restarts).
var noEffort sync.Map

// askBackup makes the request and reads the reply; status is the HTTP status (0: never got one).
func askBackup(ctx context.Context, p *backupProvider, key string, payload map[string]any) (string, int, error) {
	body, err := json.Marshal(payload)
	if err != nil {
		return "", 0, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, p.url, bytes.NewReader(body))
	if err != nil {
		return "", 0, err
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	resp, err := hc.Do(req)
	if err != nil {
		return "", 0, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", resp.StatusCode, err
	}
	var out struct {
		Error   any `json:"error"`
		Choices []struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
			FinishReason string `json:"finish_reason"`
		} `json:"choices"`
	}
	_ = json.Unmarshal(raw, &out)
	if resp.StatusCode != http.StatusOK {
		msg := backupErrorText(out.Error, raw)
		if msg == "" {
			msg = http.StatusText(resp.StatusCode)
		}
		return "", resp.StatusCode, &providerErr{
			msg:    fmt.Sprintf("HTTP %d: %s%s", resp.StatusCode, msg, retryNote(p, resp, raw, time.Now())),
			status: resp.StatusCode,
		}
	}
	if len(out.Choices) == 0 {
		return "", resp.StatusCode, errors.New("empty reply")
	}
	text := clean(reThought.ReplaceAllString(decodeContent(out.Choices[0].Message.Content), ""))
	if text == "" {
		return "", resp.StatusCode, errors.New("empty reply")
	}
	if out.Choices[0].FinishReason == "length" {
		return "", resp.StatusCode, errors.New("reply was cut off")
	}
	return text, resp.StatusCode, nil
}

// reThought is how Google marks thinking inside a reply (cut off by the token limit: to the end).
var reThought = regexp.MustCompile(`(?is)<thought>.*?(</thought>|$)`)

// backupErrorText reads the error both providers send ({"error":{"message":…}}, or a list of
// them from Google), never echoing the request.
func backupErrorText(e any, raw []byte) string {
	pick := func(x any) string {
		if m, ok := x.(map[string]any); ok {
			if s, _ := m["message"].(string); s != "" {
				return s
			}
		}
		if s, ok := x.(string); ok {
			return s
		}
		return ""
	}
	if s := pick(e); s != "" {
		return s
	}
	var list []map[string]any
	if json.Unmarshal(raw, &list) == nil && len(list) > 0 {
		if s := pick(list[0]["error"]); s != "" {
			return s
		}
	}
	return ""
}

// isDailyCap says a backup model's own daily allowance is used up (Groq: "requests per day",
// Google: a per-day quota), so it rests until later instead of being asked again in a minute.
func isDailyCap(err error) bool {
	if err == nil {
		return false
	}
	l := strings.ToLower(err.Error())
	return isRateLimited(l) && (strings.Contains(l, "per day") || strings.Contains(l, "rpd") || strings.Contains(l, "perday") ||
		strings.Contains(l, "daily")) || strings.Contains(l, "resource_exhausted") && strings.Contains(l, "day")
}

var (
	retryAfterRe = regexp.MustCompile(`\[retry after (\d+)s\]`)
	// Google names the limit and the wait in the error's details, not in its message
	// (google.rpc.QuotaFailure and google.rpc.RetryInfo).
	reQuotaPerDay = regexp.MustCompile(`"quotaId"\s*:\s*"[^"]*PerDay`)
	reRetryDelay  = regexp.MustCompile(`"retryDelay"\s*:\s*"(\d+)(?:\.\d+)?s"`)
)

// retryNote says, in the error text, whether a daily limit was hit and when to ask again.
func retryNote(p *backupProvider, resp *http.Response, raw []byte, now time.Time) string {
	if p.name == "google" && reQuotaPerDay.Match(raw) {
		// Google's daily allowance comes back at midnight Pacific time; its retryDelay here only
		// speaks of the minute limit.
		if loc, err := time.LoadLocation("America/Los_Angeles"); err == nil {
			l := now.In(loc)
			back := time.Date(l.Year(), l.Month(), l.Day()+1, 0, 0, 0, 0, loc)
			return fmt.Sprintf(" (limit per day) [retry after %ds]", int(back.Sub(now).Seconds())+1)
		}
		return " (limit per day)"
	}
	s, err := strconv.Atoi(strings.TrimSpace(resp.Header.Get("Retry-After")))
	if err != nil {
		if g := reRetryDelay.FindSubmatch(raw); g != nil {
			s, _ = strconv.Atoi(string(g[1]))
		}
	}
	if s <= 0 {
		return ""
	}
	return fmt.Sprintf(" [retry after %ds]", s)
}

// retryAfter reads that wait back (0: none was given).
func retryAfter(m string) time.Duration {
	g := retryAfterRe.FindStringSubmatch(m)
	if g == nil {
		return 0
	}
	s, _ := strconv.Atoi(g[1])
	return time.Duration(s) * time.Second
}

// retryWords turns a provider's "retry after" into " (back at 3:10 AM)", or "" when it didn't say.
func retryWords(m string) string {
	d := retryAfter(m)
	if d == 0 {
		return ""
	}
	return " (back at " + time.Now().Add(d).Format("3:04 PM") + ")"
}

// backupHistoryChars caps what a backup reads. Trade-off: Groq's free plan takes about 8,000 tokens
// a minute per model (output tokens count too), so long chats are trimmed to newest messages plus
// the full current unanswered stretch up to backupStretchChars, with trimForBackupNote stating how
// many older messages were omitted and their date span. Checkers emit much shorter JSON than
// writers, so they get a larger window; Google-only backups use a much larger cap.
const (
	backupHistoryChars       = 9000
	backupStretchChars       = 14000
	backupCheckHistoryChars  = 14000
	backupCheckStretchChars  = 19000
	googleBackupHistoryChars = 24000
	googleBackupStretchChars = 32000
	backupMsgChars           = 3000
)

func onlyGoogleBackups(models []string) bool {
	has := false
	for _, m := range models {
		if strings.TrimSpace(m) == "" {
			continue
		}
		if !strings.HasPrefix(m, "google:") {
			return false
		}
		has = true
	}
	return has
}

func trimForBackup(h []Msg) []Msg {
	kept, _ := trimForBackupNote(h, backupHistoryChars, backupStretchChars)
	return kept
}

func trimForBackupNote(h []Msg, histCap, stretchCap int) ([]Msg, string) {
	h = slices.Clone(h)
	for i, m := range h {
		if r := []rune(m.Text); len(r) > backupMsgChars {
			h[i].Text = string(r[:backupMsgChars*2/3]) + " […] " + string(r[len(r)-backupMsgChars/3:])
		}
	}
	total := 0
	stretch := len(h) // where their messages since my last reply start
	for stretch > 0 && !h[stretch-1].FromMe {
		stretch--
	}
	start := len(h)
	for start > 0 {
		n := len([]rune(h[start-1].Text)) + 30
		limit := stretchCap
		if start <= stretch {
			limit = histCap
		}
		if total+n > limit && start < len(h) {
			break
		}
		total += n
		start--
	}
	if start == 0 {
		return h, ""
	}
	note := fmt.Sprintf("Earlier history trimmed: %d older messages are not shown", start)
	first, last := h[0].At, h[start-1].At
	if !first.IsZero() && !last.IsZero() {
		note += fmt.Sprintf(" (from %s to %s)", first.Format("Mon 2 Jan 15:04"), last.Format("Mon 2 Jan 15:04"))
	}
	note += ". Do not assume the first shown message started the conversation."
	return h[start:], note
}

// CompleteBackup asks one backup model directly (the local relay's checks use it). Only the
// models drafts use on the backups pass, so nothing else can be reached with these keys.
func CompleteBackup(ctx context.Context, model string, msgs any, maxTokens int) (string, error) {
	allowed := false
	for _, m := range append(append([]string{}, DefaultBackupModels...), DefaultBackupCheckModels...) {
		allowed = allowed || m == model
	}
	if !allowed {
		return "", fmt.Errorf("%q isn't one of the backup models", model)
	}
	p, key, bare, _ := backupRoute(model)
	if maxTokens <= 0 || maxTokens > 2000 {
		maxTokens = draftCall.maxTokens
	}
	return completeBackup(ctx, p, key, bare, msgs, callOpts{maxTokens: maxTokens, temperature: draftCall.temperature})
}

// ErrKeyUnchecked: the provider didn't say the key is bad, it just couldn't answer (busy, down, or
// refusing this network): the key is kept, and drafts say if it doesn't work.
var ErrKeyUnchecked = errors.New("not checked")

// CheckBackupKey makes one cheap authenticated call to see whether a key works (no tokens used).
func CheckBackupKey(ctx context.Context, provider, key string) error {
	p, ok := backupProviders[provider]
	if !ok {
		return fmt.Errorf("unknown backup %q", provider)
	}
	if strings.TrimSpace(key) == "" {
		return errors.New("the key is empty")
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, p.modelsURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(key))
	resp, err := hc.Do(req)
	if err != nil {
		return fmt.Errorf("couldn't reach %s: %w", p.label, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode != 200 {
		var out struct {
			Error any `json:"error"`
		}
		_ = json.Unmarshal(raw, &out)
		msg := backupErrorText(out.Error, raw)
		if msg == "" {
			msg = http.StatusText(resp.StatusCode)
		}
		why := fmt.Errorf("HTTP %d: %s", resp.StatusCode, msg)
		if keyRefused(why) {
			return fmt.Errorf("%s refused the key (%v)", p.label, why)
		}
		// Busy, down, or refusing this network (a VPN): the key may be fine.
		return fmt.Errorf("%w: %s couldn't check it right now (%v)", ErrKeyUnchecked, p.label, why)
	}
	return nil
}

// keyCooldown is how long OpenRouter is left alone after saying its free requests are used up;
// the first draft after it asks OpenRouter again (a refusal costs nothing), so drafts go back to
// OpenRouter soon after its allowance returns.
const keyCooldown = 15 * time.Minute

// openRouterRest is how long to leave OpenRouter alone from now: keyCooldown, or less when its
// free requests come back sooner.
func openRouterRest(now time.Time) time.Duration {
	return min(keyCooldown, openRouterBack(now).Sub(now))
}

// OpenRouterOut says OpenRouter's free requests are known to be used up right now.
func OpenRouterOut(key string) bool { return keyCooling(key, time.Now()) }

// openRouterBack is when OpenRouter's free daily requests come back: its free limit resets at
// midnight UTC. Shown in this Mac's time.
func openRouterBack(now time.Time) time.Time {
	u := now.UTC()
	return time.Date(u.Year(), u.Month(), u.Day()+1, 0, 0, 0, 0, time.UTC).In(now.Location())
}

// OpenRouterBackWords is "at 8:00 AM" (or "tomorrow at 8:00 AM"): when OpenRouter's free requests return.
func OpenRouterBackWords(now time.Time) string { return clockWords(now, openRouterBack(now)) }

// openRouterOutMessage is the plain reason shown when OpenRouter's free requests are used up.
func openRouterOutMessage(now time.Time) string {
	return "OpenRouter's free AI requests are used up until " + strings.TrimPrefix(clockWords(now, openRouterBack(now)), "at ")
}
