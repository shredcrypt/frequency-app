package engine

import (
	"bytes"
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}
func (l *lockedBuffer) String() string { l.mu.Lock(); defer l.mu.Unlock(); return l.b.String() }

// A draft that failed for a reason time fixes is asked again by the engine at that time, the same
// request (the tone you pressed, the text to rewrite), whatever automatic drafts are set to; the
// app is told so. A new message drops the retry; quick tries stop after a few.
func TestFailedDraftIsAskedAgainTheSameWay(t *testing.T) {
	e, st := newAIEngine(t)
	var out lockedBuffer
	e.ui = ipc.NewPeer(bytes.NewReader(nil), &out)
	ctx := context.Background()
	oldAfter, oldSpread, oldTick := aiRetryAfterTime, aiRetrySpread, aiRetryTick
	aiRetryAfterTime, aiRetrySpread, aiRetryTick = 10*time.Millisecond, time.Millisecond, 5*time.Millisecond
	t.Cleanup(func() { aiRetryAfterTime, aiRetrySpread, aiRetryTick = oldAfter, oldSpread, oldTick })
	acct, _ := st.UpsertAccount(ctx, "whatsapp", "+1retry", "Me")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "lee", Kind: "dm", Title: "Lee"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "k")
	// Automatic drafts only for Signal: this WhatsApp chat's draft was asked for by hand.
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":false,"networks":["signal"],"models":["m/one"]}`)
	e.aiInvalidate()
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: time.Now().UnixMilli(), Body: "dinner at 8?", SenderName: "Lee"}); err != nil {
		t.Fatal(err)
	}
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	var mu sync.Mutex
	var asked []ai.Input
	busy := true
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		mu.Lock()
		defer mu.Unlock()
		asked = append(asked, in)
		if busy {
			return ai.Draft{}, &ai.Failure{Text: "The free AI models are busy.", Reason: "The free AI models are busy.", RetryAt: time.Now().Add(20 * time.Millisecond)}
		}
		return ai.Draft{Text: "8 works!", Model: "m/one"}, nil
	}
	if _, _, err := e.handleAI(ctx, "ai.draft", []byte(`{"chat_id":`+itoa(chat)+`,"tone":"shorter","current_draft":"yes 8 is perfect for me","trigger":"tone"}`)); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), `"retrying":true`) {
		t.Fatalf("the app wasn't told it is tried again: %s", out.String())
	}
	mu.Lock()
	busy = false
	mu.Unlock()
	deadline := time.Now().Add(3 * time.Second)
	for !strings.Contains(out.String(), `"8 works!"`) && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !strings.Contains(out.String(), `"8 works!"`) {
		t.Fatalf("no retry came: %s", out.String())
	}
	mu.Lock()
	if len(asked) != 2 || asked[1].Tone != "shorter" || asked[1].CurrentDraft != "yes 8 is perfect for me" {
		t.Fatalf("the retry asked something else: %+v", asked)
	}
	mu.Unlock()

	// Busy again and again: three quick tries for the same message, then the card says to ask.
	mu.Lock()
	busy, asked = true, nil
	mu.Unlock()
	out.mu.Lock()
	out.b.Reset()
	out.mu.Unlock()
	if _, _, err := e.handleAI(ctx, "ai.draft", []byte(`{"chat_id":`+itoa(chat)+`}`)); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(3 * time.Second)
	for !strings.Contains(out.String(), `"retrying":false`) && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !strings.Contains(out.String(), `"retrying":false`) {
		t.Fatalf("quick tries never stopped: %s", out.String())
	}
	time.Sleep(100 * time.Millisecond)
	mu.Lock()
	n := len(asked)
	mu.Unlock()
	if n > 1+aiQuickRetries+1 { // (the earlier message's tries count too)
		t.Fatalf("asked %d times", n)
	}

	// A new message: a planned retry for the old one is dropped.
	mu.Lock()
	asked = nil
	mu.Unlock()
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: time.Now().UnixMilli() + 1000, Body: "or 8:30", SenderName: "Lee"}); err != nil {
		t.Fatal(err)
	}
	f := &ai.Failure{Text: "busy", RetryAt: time.Now().Add(30 * time.Millisecond)}
	if !e.aiScheduleRetry(chat, f, aiRequest{trigger: "manual"}) {
		t.Fatal("a new message's retry wasn't planned (its quick tries are its own)")
	}
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: time.Now().UnixMilli() + 2000, Body: "actually 9", SenderName: "Lee"}); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	mu.Lock()
	if len(asked) != 0 {
		t.Fatalf("a retry for an old message ran: %+v", asked)
	}
	mu.Unlock()

	// Putting the draft away (✕) drops a planned retry: nothing comes back later to fill the box.
	if !e.aiScheduleRetry(chat, &ai.Failure{Text: "busy", RetryAt: time.Now().Add(400 * time.Millisecond)}, aiRequest{trigger: "manual"}) {
		t.Fatal("not planned")
	}
	if _, _, err := e.handleAI(ctx, "ai.dismiss", []byte(`{"chat_id":`+itoa(chat)+`}`)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(700 * time.Millisecond)
	mu.Lock()
	if len(asked) != 0 {
		t.Fatalf("a dismissed draft was asked again: %+v", asked)
	}
	mu.Unlock()

	// A draft that started by itself is not asked again once automatic drafts don't cover the chat
	// (here they never did: this is WhatsApp, and they are off): the chat goes to no provider.
	if !e.aiScheduleRetry(chat, &ai.Failure{Text: "busy", RetryAt: time.Now().Add(20 * time.Millisecond)}, aiRequest{trigger: "auto"}) {
		t.Fatal("not planned")
	}
	time.Sleep(200 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	if len(asked) != 0 {
		t.Fatalf("an automatic retry ran for a chat automatic drafts don't cover: %+v", asked)
	}
}
