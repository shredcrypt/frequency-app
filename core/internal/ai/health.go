package ai

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"log/slog"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Model health, cooldowns, HTTP 400 strike tracking, mandatory-reasoning defaults, and per-draft
// request budgets. Nothing is written to disk.

var (
	healthMu    sync.Mutex
	modelHealth = healthState{
		cooldownUntil: map[string]time.Time{},
		emaMs:         map[string]float64{},
		lastErr:       map[string]error{},
		bad400Count:   map[string]int{},
	}
)

type healthState struct {
	cooldownUntil       map[string]time.Time
	emaMs               map[string]float64
	lastErr             map[string]error     // why a resting model rests
	bad400Count         map[string]int       // consecutive distinct-chat HTTP 400 strikes
	last400Sig          map[string]string    // chat digest of previous HTTP 400
	last400At           map[string]time.Time // when previous HTTP 400 happened (expires after 15m)
	chatCooldownUntil   map[string]time.Time // model+"\x00"+chatSig -> per-chat cooldown after repeated 400s
	chat400Count        map[string]int       // model+"\x00"+chatSig -> repeated 400s in one chat
	chat400At           map[string]time.Time // model+"\x00"+chatSig -> last 400 time in that chat
	keyCooldownUntil    time.Time
	keyCooldownHash     string
	minuteCooldownUntil time.Time
	minuteCooldownHash  string
}

// defaultMandatoryReasoning pre-seeds OpenRouter free models that reject reasoning.effort="none"
// so the very first call after startup uses "minimal" instead of wasting an HTTP 400 round-trip.
var defaultMandatoryReasoning = map[string]bool{
	"z-ai/glm-5.3:free":                true,
	"recursive/flint-v1.1:free":        true,
	"prime-intellect/intellect-4:free": true,
	"liquid/lfm-3-1.7b:free":           true,
}

func cloneMandatoryReasoning() map[string]bool {
	m := make(map[string]bool, len(defaultMandatoryReasoning))
	for k, v := range defaultMandatoryReasoning {
		m[k] = v
	}
	return m
}

var (
	reasoningMu        sync.Mutex
	mandatoryReasoning = cloneMandatoryReasoning()
	omitReasoning      = map[string]bool{}
)

type draftBudgetKey struct{}

type draftBudget struct {
	limit    int
	used     atomic.Int32
	extraReq atomic.Int32
}

func withDraftBudget(ctx context.Context, limit int) (context.Context, *draftBudget) {
	if b, ok := ctx.Value(draftBudgetKey{}).(*draftBudget); ok && b != nil {
		return ctx, b
	}
	b := &draftBudget{limit: limit}
	return context.WithValue(ctx, draftBudgetKey{}, b), b
}

func budgetFrom(ctx context.Context) *draftBudget {
	b, _ := ctx.Value(draftBudgetKey{}).(*draftBudget)
	return b
}

func tryConsumeBudget(ctx context.Context) bool {
	b := budgetFrom(ctx)
	if b == nil || b.limit <= 0 {
		return true
	}
	for {
		cur := b.used.Load()
		if int(cur) >= b.limit {
			return false
		}
		if b.used.CompareAndSwap(cur, cur+1) {
			return true
		}
	}
}

func budgetRemaining(ctx context.Context) int {
	b := budgetFrom(ctx)
	if b == nil || b.limit <= 0 {
		return maxDraftRequests
	}
	rem := b.limit - int(b.used.Load())
	if rem < 0 {
		return 0
	}
	return rem
}

type origHistoryKey struct{}

func withOrigHistory(ctx context.Context, h []Msg) context.Context {
	if _, ok := ctx.Value(origHistoryKey{}).([]Msg); ok {
		return ctx
	}
	return context.WithValue(ctx, origHistoryKey{}, h)
}

func origHistoryFrom(ctx context.Context, fallback []Msg) []Msg {
	if h, ok := ctx.Value(origHistoryKey{}).([]Msg); ok {
		return h
	}
	return fallback
}

func addExtraReq(ctx context.Context) bool {
	b := budgetFrom(ctx)
	if b == nil {
		return true
	}
	if b.limit > 0 && !tryConsumeBudget(ctx) {
		return false
	}
	b.extraReq.Add(1)
	return true
}

func extraReqs(ctx context.Context) int {
	if b := budgetFrom(ctx); b != nil {
		return int(b.extraReq.Load())
	}
	return 0
}

func resetAIRuntime() {
	healthMu.Lock()
	modelHealth.cooldownUntil = map[string]time.Time{}
	modelHealth.emaMs = map[string]float64{}
	modelHealth.lastErr = map[string]error{}
	modelHealth.bad400Count = map[string]int{}
	modelHealth.last400Sig = map[string]string{}
	modelHealth.last400At = map[string]time.Time{}
	modelHealth.chatCooldownUntil = map[string]time.Time{}
	modelHealth.chat400Count = map[string]int{}
	modelHealth.chat400At = map[string]time.Time{}
	modelHealth.keyCooldownUntil = time.Time{}
	modelHealth.keyCooldownHash = ""
	modelHealth.minuteCooldownUntil = time.Time{}
	modelHealth.minuteCooldownHash = ""
	checkCooldown = map[string]time.Time{}
	healthMu.Unlock()
	reasoningMu.Lock()
	mandatoryReasoning = cloneMandatoryReasoning()
	omitReasoning = map[string]bool{}
	reasoningMu.Unlock()
}

func keyDigest(key string) string {
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:])
}

func minuteCooling(key string, now time.Time) (time.Time, bool) {
	digest := keyDigest(key)
	healthMu.Lock()
	defer healthMu.Unlock()
	if modelHealth.minuteCooldownHash == digest && now.Before(modelHealth.minuteCooldownUntil) {
		return modelHealth.minuteCooldownUntil, true
	}
	return time.Time{}, false
}

func noteMinuteCooldown(key string, d time.Duration) {
	if d < 10*time.Second {
		d = 10 * time.Second
	}
	if d > 2*time.Minute {
		d = 2 * time.Minute
	}
	digest := keyDigest(key)
	until := time.Now().Add(d).Round(0)
	healthMu.Lock()
	modelHealth.minuteCooldownHash = digest
	modelHealth.minuteCooldownUntil = until
	healthMu.Unlock()
}

func keyCooling(key string, now time.Time) bool {
	digest := keyDigest(key)
	healthMu.Lock()
	defer healthMu.Unlock()
	return modelHealth.keyCooldownHash == digest && now.Before(modelHealth.keyCooldownUntil)
}

func noteKeyCooldown(key string, d time.Duration) {
	digest := keyDigest(key)
	healthMu.Lock()
	modelHealth.keyCooldownHash = digest
	modelHealth.keyCooldownUntil = time.Now().Add(d).Round(0) // wall clock: a Mac asleep overnight still counts the night
	healthMu.Unlock()
}

// rateLimitWait extracts a short account-level backoff duration from HTTP 429 headers.
func rateLimitWait(h http.Header) time.Duration {
	if s := strings.TrimSpace(h.Get("Retry-After")); s != "" {
		if secs, err := strconv.Atoi(s); err == nil && secs > 0 {
			return min(max(time.Duration(secs)*time.Second, 10*time.Second), 2*time.Minute)
		}
		if t, err := http.ParseTime(s); err == nil {
			if d := time.Until(t); d > 0 {
				return min(max(d, 10*time.Second), 2*time.Minute)
			}
		}
	}
	if s := strings.TrimSpace(h.Get("X-RateLimit-Reset")); s != "" {
		if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
			var t time.Time
			if n > 1e12 {
				t = time.UnixMilli(n)
			} else {
				t = time.Unix(n, 0)
			}
			if d := time.Until(t); d > 0 {
				return min(max(d, 10*time.Second), 2*time.Minute)
			}
		}
	}
	return 30 * time.Second
}

type chatSigKey struct{}

func withChatSig(ctx context.Context, sig string) context.Context {
	if sig == "" {
		return ctx
	}
	return context.WithValue(ctx, chatSigKey{}, sig)
}

func chatSigFrom(ctx context.Context) string {
	s, _ := ctx.Value(chatSigKey{}).(string)
	return s
}

// chatSignature hashes the stable chat identity (ChatID, or Conversation+IsGroup when unset) so
// writer, rewrite, and checker calls on the same chat — even after new messages arrive or clock
// text changes — share one signature and never double-strike a healthy model.
func chatSignature(in Input) string {
	h := sha256.New()
	if id := strings.TrimSpace(in.ChatID); id != "" {
		_, _ = h.Write([]byte("id:" + id))
	} else {
		_, _ = h.Write([]byte("conv:" + strings.TrimSpace(in.Conversation)))
		if in.IsGroup {
			_, _ = h.Write([]byte(":g"))
		}
	}
	return hex.EncodeToString(h.Sum(nil)[:8])
}

func rankModels(models []string, now time.Time) []string {
	order, _ := rankModelsState(models, now)
	return order
}

func rankModelsState(models []string, now time.Time) ([]string, bool) {
	return rankModelsFor(models, "", now)
}

func effectiveCooldown(model, chatSig string, now time.Time) (time.Time, bool) {
	var best time.Time
	if u, ok := modelHealth.cooldownUntil[model]; ok && now.Before(u) {
		best = u
	}
	if chatSig != "" {
		if u, ok := modelHealth.chatCooldownUntil[model+"\x00"+chatSig]; ok && now.Before(u) && u.After(best) {
			best = u
		}
	}
	return best, !best.IsZero()
}

func rankModelsFor(models []string, chatSig string, now time.Time) ([]string, bool) {
	healthMu.Lock()
	defer healthMu.Unlock()
	var healthy, cooled []string
	seen := map[string]bool{}
	untilOf := map[string]time.Time{}
	add := func(m string) {
		m = strings.TrimSpace(m)
		if m == "" || seen[m] {
			return
		}
		seen[m] = true
		if until, ok := effectiveCooldown(m, chatSig, now); ok {
			untilOf[m] = until
			cooled = append(cooled, m)
			return
		}
		healthy = append(healthy, m)
	}
	onOpenRouter := false
	for _, m := range models {
		add(m)
		onOpenRouter = onOpenRouter || !IsBackupModel(m)
	}
	// OpenRouter's catch-all free router backs up OpenRouter models only (backups have no key there).
	if !seen[safetyNet] && onOpenRouter {
		add(safetyNet)
	}
	if len(healthy) > 0 {
		return healthy, false
	}
	// When every model is cooling, probe the one whose cooldown expires soonest.
	slices.SortFunc(cooled, func(a, b string) int {
		return untilOf[a].Compare(untilOf[b])
	})
	return cooled, true
}

func noteSuccess(model string, ms float64) {
	noteSuccessFor(model, "", ms)
}

func noteSuccessFor(model, chatSig string, ms float64) {
	healthMu.Lock()
	defer healthMu.Unlock()
	delete(modelHealth.cooldownUntil, model)
	delete(modelHealth.bad400Count, model)
	delete(modelHealth.last400Sig, model)
	delete(modelHealth.last400At, model)
	if chatSig != "" {
		ck := model + "\x00" + chatSig
		delete(modelHealth.chatCooldownUntil, ck)
		delete(modelHealth.chat400Count, ck)
		delete(modelHealth.chat400At, ck)
	}
	prev := modelHealth.emaMs[model]
	if prev <= 0 {
		modelHealth.emaMs[model] = ms
		return
	}
	modelHealth.emaMs[model] = prev*0.7 + ms*0.3
}

const bad400StrikeWindow = 15 * time.Minute

func errReqSig(err error) string {
	var pe *providerErr
	if errors.As(err, &pe) {
		return pe.chatSig
	}
	return ""
}

func isBadModelID(err error) bool {
	if err == nil {
		return false
	}
	var pe *providerErr
	if errors.As(err, &pe) && pe.status == 404 {
		return true
	}
	l := errClassText(err)
	return strings.Contains(l, "http 404") ||
		strings.Contains(l, "unavailable for free") ||
		strings.Contains(l, "no endpoints") ||
		strings.Contains(l, "no longer") ||
		strings.Contains(l, "not a valid model") ||
		strings.Contains(l, "invalid model") ||
		strings.Contains(l, "unknown model") ||
		strings.Contains(l, "model not found")
}

// isUpstream400 matches any HTTP 400 (checking providerErr.status first, then text fallback) that
// is NOT a bad model ID, key error, context-length error, or reasoning-setting error (which
// self-heals separately), so repeated broken-endpoint 400s trigger per-chat and global cooldowns.
func isUpstream400(err error) bool {
	if err == nil || isBadModelID(err) || keyRefused(err) {
		return false
	}
	var pe *providerErr
	hasStatus := errors.As(err, &pe) && pe.status > 0
	l := errClassText(err)
	if hasStatus {
		if pe.status != 400 {
			return false
		}
	} else if !strings.Contains(l, "http 400") {
		return false
	}
	return !strings.Contains(l, "reasoning") && !strings.Contains(l, "effort") &&
		!strings.Contains(l, "context length") && !strings.Contains(l, "too long")
}

func noteFailure(model string, err error) {
	if isUpstream400(err) {
		sig := errReqSig(err)
		now := time.Now()
		healthMu.Lock()
		if modelHealth.bad400Count == nil {
			modelHealth.bad400Count = map[string]int{}
		}
		if modelHealth.last400Sig == nil {
			modelHealth.last400Sig = map[string]string{}
		}
		if modelHealth.last400At == nil {
			modelHealth.last400At = map[string]time.Time{}
		}
		if modelHealth.chatCooldownUntil == nil {
			modelHealth.chatCooldownUntil = map[string]time.Time{}
		}
		if modelHealth.chat400Count == nil {
			modelHealth.chat400Count = map[string]int{}
		}
		if modelHealth.chat400At == nil {
			modelHealth.chat400At = map[string]time.Time{}
		}
		if prev := modelHealth.last400At[model]; !prev.IsZero() && now.Sub(prev) > bad400StrikeWindow {
			modelHealth.bad400Count[model] = 0
			delete(modelHealth.last400Sig, model)
		}
		// Repeated 400s in the SAME chat rest the model for that chat only, so one busy
		// conversation never keeps hammering a broken endpoint while other chats stay unaffected.
		if sig != "" {
			ck := model + "\x00" + sig
			if prev := modelHealth.chat400At[ck]; !prev.IsZero() && now.Sub(prev) > bad400StrikeWindow {
				modelHealth.chat400Count[ck] = 0
			}
			modelHealth.chat400At[ck] = now
			modelHealth.chat400Count[ck]++
			if modelHealth.chat400Count[ck] >= 2 {
				modelHealth.chatCooldownUntil[ck] = now.Add(15 * time.Minute).Round(0)
			}
		}
		// Require a third 400 on a *different* chat within bad400StrikeWindow so one or two
		// content-specific prompts never bench a healthy model globally (each bad chat rests for
		// 15 minutes after 2 strikes above).
		if sig != "" && modelHealth.last400Sig[model] == sig && modelHealth.bad400Count[model] >= 1 {
			modelHealth.last400At[model] = now // keep the strike window alive across same-chat retries
			healthMu.Unlock()
			return
		}
		if sig != "" {
			modelHealth.last400Sig[model] = sig
		}
		modelHealth.last400At[model] = now
		modelHealth.bad400Count[model]++
		strikes := modelHealth.bad400Count[model]
		if strikes >= 3 {
			modelHealth.cooldownUntil[model] = now.Add(20 * time.Minute).Round(0)
			modelHealth.lastErr[model] = err
		}
		healthMu.Unlock()
		return
	}
	d, ok := cooldownFor(err)
	if !ok && IsBackupModel(model) && kindOf(err) == failKey {
		d, ok = time.Hour, true // a refused key stays refused until it is replaced (SetBackupKey clears this)
	}
	if !ok {
		return
	}
	healthMu.Lock()
	modelHealth.cooldownUntil[model] = time.Now().Add(d).Round(0) // wall clock: time asleep counts
	modelHealth.lastErr[model] = err
	healthMu.Unlock()
}

func isRateLimited(lower string) bool {
	return strings.Contains(lower, "429") ||
		strings.Contains(lower, "rate limit") ||
		strings.Contains(lower, "rate-limit") ||
		strings.Contains(lower, "too many requests")
}

// keyIsOut says OpenRouter's free requests for the day are used up. Its own words for that are
// exact; anything else that only sounds like a limit (a provider's quota, credits) is believed only
// if OpenRouter's count of my requests says none are left.
func keyIsOut(ctx context.Context, key string, err error) bool {
	if err == nil {
		return false
	}
	l := strings.ToLower(err.Error())
	if !isRateLimited(l) {
		return false
	}
	if strings.Contains(l, "free-models-per-day") {
		return true
	}
	if !strings.Contains(l, "per-day") && !strings.Contains(l, "per day") && !strings.Contains(l, "daily") &&
		!strings.Contains(l, "credit") && !strings.Contains(l, "quota") {
		return false
	}
	left, _, ok := allowance(ctx, key)
	slog.Info("ai openrouter limit in other words, checked its count", "left", left, "known", ok, "err", errLogSummary(err))
	return ok && left <= 0
}

// allowance reads OpenRouter's count; tests swap it.
var allowance = FreeAllowance

func cooldownFor(err error) (time.Duration, bool) {
	if err == nil || errors.Is(err, errLocalEmpty) {
		return 0, false
	}
	l := errClassText(err)
	switch {
	case isBadModelID(err):
		return 30 * time.Minute, true
	case isUpstream400(err):
		return 20 * time.Minute, true
	case isDailyCap(err):
		// A backup's own daily allowance: until it says one more request is free, else a good while.
		if d := retryAfter(l); d > 0 {
			return max(d, time.Minute), true
		}
		return time.Hour, true
	case isRateLimited(l) || strings.Contains(l, "busy"):
		var pe *providerErr
		if errors.As(err, &pe) && pe.wait > 0 {
			return min(max(pe.wait, 5*time.Second), 10*time.Minute), true
		}
		if d := retryAfter(l); d > 0 {
			return min(max(d, 5*time.Second), 10*time.Minute), true
		}
		return 3 * time.Minute, true
	case strings.Contains(l, "empty reply") || strings.Contains(l, "timeout") || strings.Contains(l, "deadline") || strings.Contains(l, "timed out"):
		return 2 * time.Minute, true
	case strings.Contains(l, "http 5"):
		return 2 * time.Minute, true
	default:
		return 0, false
	}
}
