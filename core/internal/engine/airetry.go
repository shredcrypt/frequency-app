package engine

import (
	"context"
	"errors"
	"log/slog"
	"math/rand/v2"
	"time"

	"frequency/core/internal/ai"
)

// A draft that failed for a reason time fixes (the free models busy, today's requests used up) is
// asked again here, by the engine, at the time the failure gave: the same request (the same tone,
// the same text to rewrite), whatever the app shows, however automatic drafts are set. The app only
// says "Frequency tries again then" when this says it will (ai_error "retrying").

// aiRequest is how a draft was asked for, so a retry asks the same.
type aiRequest struct {
	popup        bool
	tone         string
	currentDraft string
	trigger      string
}

// aiQuickRetries: a short wait (busy) is tried this many times for the same message; after that the
// card says to ask again. A long one (used up until the reset) is always tried at its time.
const (
	aiQuickRetries = 3
	aiLongWait     = 10 * time.Minute
)

// (Variables so tests can wait less.)
var (
	aiRetrySpread    = 12 * time.Second // chats that failed together don't all ask again in the same second
	aiRetryAfterTime = time.Second
	// aiRetryTick: how often planned retries are looked at. They go by the wall clock, not a timer:
	// a Mac asleep overnight wakes up past "8:00 AM", and a timer would still count the hours asleep
	// as not passed.
	aiRetryTick = 15 * time.Second
)

type aiRetry struct {
	newest int64 // the chat's newest message the failure was for
	count  int
	at     time.Time // wall clock (no monotonic reading); zero: nothing planned
	req    aiRequest
}

// aiScheduleRetry asks again at the failure's time; false when it won't (nothing time fixes, or the
// quick tries for this message are used).
func (e *Engine) aiScheduleRetry(chatID int64, f *ai.Failure, req aiRequest) bool {
	if f == nil || f.RetryAt.IsZero() {
		return false
	}
	newest, _, err := e.aiNewestMessage(context.Background(), chatID)
	if err != nil {
		slog.Warn("ai retry not planned: the chat couldn't be read", "chat", chatID, "err", err)
		return false
	}
	wait := time.Until(f.RetryAt)
	e.ai.mu.Lock()
	defer e.ai.mu.Unlock()
	if e.ai.retries == nil {
		e.ai.retries = map[int64]*aiRetry{}
	}
	r := e.ai.retries[chatID]
	if r == nil || r.newest != newest {
		r = &aiRetry{newest: newest}
		e.ai.retries[chatID] = r
	}
	if wait < aiLongWait && r.count >= aiQuickRetries {
		slog.Info("ai retry not planned: tried enough for this message", "chat", chatID, "tries", r.count)
		r.at = time.Time{}
		return false
	}
	r.count++
	in := max(wait, 0) + aiRetryAfterTime + time.Duration(rand.Int64N(int64(aiRetrySpread)))
	r.at, r.req = time.Now().Add(in).Round(0), req
	if !e.ai.retryLoop {
		e.ai.retryLoop = true
		go e.aiRetryLoop()
	}
	slog.Info("ai retry planned", "chat", chatID, "in_s", int(in.Seconds()), "try", r.count, "trigger", req.trigger)
	return true
}

// aiRetryLoop asks again for every planned retry whose time has come by the wall clock.
func (e *Engine) aiRetryLoop() {
	t := time.NewTicker(aiRetryTick)
	defer t.Stop()
	for range t.C {
		now := time.Now().Round(0)
		type due struct {
			chat, newest int64
			req          aiRequest
		}
		var run []due
		e.ai.mu.Lock()
		for chat, r := range e.ai.retries {
			if !r.at.IsZero() && !now.Before(r.at) {
				r.at = time.Time{}
				run = append(run, due{chat, r.newest, r.req})
			}
		}
		e.ai.mu.Unlock()
		for _, d := range run {
			go e.aiRetryNow(d.chat, d.newest, d.req)
		}
	}
}

// aiRetryNow asks again, unless the chat moved on since (that message has its own draft, or none
// is needed), or, for a draft that started by itself, automatic drafts no longer cover this chat
// (turned off, its app taken out, the chat muted, low priority or archived since).
func (e *Engine) aiRetryNow(chatID, newest int64, req aiRequest) {
	ctx := context.Background()
	if id, _, err := e.aiNewestMessage(ctx, chatID); err != nil || id != newest {
		slog.Info("ai retry skipped: the chat moved on", "chat", chatID)
		return
	}
	if req.trigger == "auto" || req.trigger == "new_messages" {
		if why := e.aiAutoBlocked(ctx, chatID, 0); why != "" {
			slog.Info("ai retry skipped", "chat", chatID, "why", why)
			_ = e.ui.Emit("ai_error", map[string]any{"chat_id": chatID, "error": errAIDraftMovedOn.Error(), "dropped": true, "blocked": true})
			return
		}
	}
	slog.Info("ai retry", "chat", chatID, "trigger", req.trigger)
	_ = e.ui.Emit("ai_drafting", map[string]any{"chat_id": chatID})
	if _, err := e.draftNow(ctx, chatID, req.popup, req.tone, req.currentDraft, req.trigger); err != nil &&
		!errors.Is(err, errAIDraftReplaced) && !errors.Is(err, errAIDraftMovedOn) {
		e.aiFailed(chatID, err, req)
	}
}

// aiStopRetry: a newer draft for the chat started (or its message was answered): its retry goes.
// The count stays with the message, so asking again yourself doesn't reset the quick tries.
// (Under mu.)
func (e *Engine) aiStopRetry(chatID int64) {
	if r := e.ai.retries[chatID]; r != nil {
		r.at = time.Time{}
	}
}
