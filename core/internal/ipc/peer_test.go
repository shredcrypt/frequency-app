package ipc

import (
	"bytes"
	"encoding/json"
	"io"
	"strings"
	"testing"
)

func TestPeerRoundTripAndLargeFrame(t *testing.T) {
	r1, w1 := io.Pipe()
	r2, w2 := io.Pipe()
	srv := NewPeer(r1, w2)
	cli := NewPeer(r2, w1)

	events := make(chan string, 1)
	go func() {
		_ = srv.Run(func(method string, params json.RawMessage) (any, error) {
			if method == "echo" {
				var s string
				_ = json.Unmarshal(params, &s)
				return s, nil
			}
			return "ok", nil
		}, nil)
	}()
	go func() {
		_ = cli.Run(nil, func(event string, data json.RawMessage) {
			events <- event + ":" + string(data)
		})
	}()

	var pong string
	if err := cli.Call("ping", nil, &pong); err != nil || pong != "ok" {
		t.Fatalf("ping failed: %q err=%v", pong, err)
	}

	// Larger than bufio's 64 KB buffer to exercise the ErrBufferFull fallback path.
	big := strings.Repeat("x", 96<<10)
	var echoed string
	if err := cli.Call("echo", big, &echoed); err != nil || echoed != big {
		t.Fatalf("large frame failed: len=%d err=%v", len(echoed), err)
	}

	if err := srv.Emit("hi", map[string]int{"n": 7}); err != nil {
		t.Fatal(err)
	}
	gotEv := <-events
	if !strings.Contains(gotEv, "hi:") {
		t.Fatalf("unexpected event: %s", gotEv)
	}

	_ = w1.Close()
	_ = w2.Close()
	<-srv.Done()
	<-cli.Done()
}

func TestPeerCallWriteErrorCleansPending(t *testing.T) {
	p := NewPeer(bytes.NewReader(nil), errWriter{})
	if err := p.Call("ping", nil, nil); err == nil {
		t.Fatal("expected write error")
	}
	p.pmu.Lock()
	n := len(p.pending)
	p.pmu.Unlock()
	if n != 0 {
		t.Fatalf("pending leaked %d entries on write error", n)
	}
}

func TestPeerPendingMapCompaction(t *testing.T) {
	p := NewPeer(bytes.NewReader(nil), io.Discard)
	p.pmu.Lock()
	for id := int64(1); id <= 70; id++ {
		p.pending[id] = make(chan frame, 1)
	}
	p.peakPending = len(p.pending)
	for id := int64(1); id <= 70; id++ {
		p.deletePendingLocked(id)
	}
	n, peak := len(p.pending), p.peakPending
	p.pmu.Unlock()
	if n != 0 || peak != 0 {
		t.Fatalf("expected pending map compacted after burst drain, got len=%d peak=%d", n, peak)
	}
}

type errWriter struct{}

func (errWriter) Write([]byte) (int, error) { return 0, io.ErrClosedPipe }

func BenchmarkPeerEmit(b *testing.B) {
	p := NewPeer(bytes.NewReader(nil), io.Discard)
	payload := map[string]any{"chat_ids": []int64{1, 2, 3, 4, 5}}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if err := p.Emit("chats_changed", payload); err != nil {
			b.Fatal(err)
		}
	}
}
