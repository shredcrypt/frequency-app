package ratelimit

import (
	"context"
	"testing"
	"time"
)

func newTestLimiter(start time.Time) (*Limiter, *time.Time) {
	l := New(nil)
	now := start
	l.now = func() time.Time { return now }
	return l, &now
}

func TestPerChatSpacing(t *testing.T) {
	start := time.UnixMilli(1_000_000)
	l, _ := newTestLimiter(start)
	req := Request{AccountID: 1, Network: "whatsapp", ChatID: 7, Actions: []Action{Message}}
	got := []time.Duration{}
	for i := 0; i < 3; i++ {
		got = append(got, l.Reserve(context.Background(), req).Sub(start))
	}
	want := []time.Duration{0, 2 * time.Second, 4 * time.Second}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("send %d at %v, want %v (all: %v)", i, got[i], want[i], got)
		}
	}
	// A different chat is not held up by chat 7's spacing.
	other := req
	other.ChatID = 8
	if d := l.Reserve(context.Background(), other).Sub(start); d != 0 {
		t.Fatalf("other chat waited %v", d)
	}
}

func TestAccountWindow(t *testing.T) {
	start := time.UnixMilli(5_000_000)
	l, _ := newTestLimiter(start)
	// WhatsApp: 20/min total. Spread over 30 different chats so per-chat spacing doesn't apply.
	var last time.Duration
	for i := 0; i < 30; i++ {
		req := Request{AccountID: 1, Network: "whatsapp", ChatID: int64(100 + i), Actions: []Action{Message}}
		last = l.Reserve(context.Background(), req).Sub(start)
		if i < 20 && last != 0 {
			t.Fatalf("send %d should be immediate, got %v", i, last)
		}
		if i == 20 && last != time.Minute {
			t.Fatalf("21st send should wait a full minute, got %v", last)
		}
	}
	if last != time.Minute {
		t.Fatalf("sends 21-30 should all fit in the second minute, last at %v", last)
	}
}

func TestNewContactDaily(t *testing.T) {
	start := time.UnixMilli(9_000_000)
	l, _ := newTestLimiter(start)
	var waits []time.Duration
	for i := 0; i < 6; i++ {
		req := Request{AccountID: 2, Network: "signal", ChatID: int64(i), Actions: []Action{Message, NewContact}}
		waits = append(waits, l.Reserve(context.Background(), req).Sub(start))
	}
	if waits[4] != 0 || waits[5] != time.Hour {
		t.Fatalf("signal: 5 new people/hour then wait an hour, got %v", waits)
	}
}

func TestDisabledAndPresets(t *testing.T) {
	start := time.UnixMilli(1)
	l, _ := newTestLimiter(start)
	ctx := context.Background()
	req := Request{AccountID: 3, Network: "gmail", ChatID: 1, Actions: []Action{Message}}
	for i := 0; i < 500; i++ {
		if d := l.Reserve(ctx, req).Sub(start); d != 0 {
			t.Fatalf("gmail is off by default, but send %d waited %v", i, d)
		}
	}
	_ = l.SetConfig(ctx, "linkedin", NetworkConfig{Enabled: true, Preset: ExtraSafe})
	req = Request{AccountID: 4, Network: "linkedin", ChatID: 1, Actions: []Action{Message}}
	l.Reserve(ctx, req)
	if d := l.Reserve(ctx, req).Sub(start); d != 10*time.Second {
		t.Fatalf("extra-safe doubles LinkedIn's 5s per-chat spacing to 10s, got %v", d)
	}
}

func TestPenalizeDoublesServerWait(t *testing.T) {
	start := time.UnixMilli(1_000)
	l, _ := newTestLimiter(start)
	l.Penalize(5, 15*time.Second)
	req := Request{AccountID: 5, Network: "telegram", ChatID: 1, Actions: []Action{Message}}
	if d := l.Reserve(context.Background(), req).Sub(start); d != 30*time.Second {
		t.Fatalf("FLOOD_WAIT 15s should pause 30s, got %v", d)
	}
}

func TestTimeAdvanceFreesSlots(t *testing.T) {
	start := time.UnixMilli(2_000_000)
	l, now := newTestLimiter(start)
	req := Request{AccountID: 1, Network: "instagram", ChatID: 1, Actions: []Action{Message}}
	l.Reserve(context.Background(), req)
	*now = start.Add(5 * time.Second)
	if d := l.Reserve(context.Background(), req).Sub(*now); d != 0 {
		t.Fatalf("after the 3s spacing passed, send should be immediate, got %v", d)
	}
}

func TestLimiterCompact(t *testing.T) {
	start := time.UnixMilli(20_000_000)
	l, now := newTestLimiter(start)
	ctx := context.Background()
	for i := int64(1); i <= 48; i++ {
		_ = l.Reserve(ctx, Request{AccountID: 1, Network: "whatsapp", ChatID: i, Actions: []Action{Message}})
	}
	// Advance past MaxWindow so all buckets expire and compact.
	*now = start.Add(MaxWindow + time.Hour)
	l.Compact()
	l.mu.Lock()
	n, peak := len(l.events), l.peakEvents
	l.mu.Unlock()
	if n != 0 || peak != 0 {
		t.Fatalf("expected limiter events compacted after expiry, got len=%d peak=%d", n, peak)
	}
}

func BenchmarkReserveHighVolume(b *testing.B) {
	start := time.UnixMilli(10_000_000)
	l, now := newTestLimiter(start)
	ctx := context.Background()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		*now = start.Add(time.Duration(i) * time.Second)
		_ = l.Reserve(ctx, Request{
			AccountID: 1,
			Network:   "whatsapp",
			ChatID:    int64(i % 50),
			Actions:   []Action{Message, Media},
		})
	}
}
