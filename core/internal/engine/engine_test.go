package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

type fakeConn struct {
	mu   sync.Mutex
	sent []time.Time
}

func (f *fakeConn) Network() string                       { return "whatsapp" }
func (f *fakeConn) Start(context.Context) error           { return nil }
func (f *fakeConn) Stop()                                 {}
func (f *fakeConn) MarkRead(context.Context, string) error { return nil }
func (f *fakeConn) Send(_ context.Context, out connector.Outgoing) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sent = append(f.sent, time.Now())
	return "remote-" + out.Text, nil
}

// Three messages typed back-to-back into one WhatsApp chat: all are accepted instantly
// (Enter never blocks), #2 and #3 are "queued" with a countdown, and they go out 2 s apart.
func TestSendPacingNeverBlocks(t *testing.T) {
	st, err := store.New(filepath.Join(t.TempDir(), "f.db"), bytes.Repeat([]byte{1}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	fc := &fakeConn{}
	e := New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), map[string]Factory{
		"whatsapp": func(store.Account, connector.Sink) (connector.Connector, error) { return fc, nil },
	}, t.TempDir())
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	acct, _ := st.UpsertAccount(ctx, "whatsapp", "+10000000000", "WA")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "c", Kind: "dm"})
	_, _ = st.DB.Exec(`UPDATE chats SET has_contacted = 1 WHERE id = ?`, chat)
	if err := e.Start(ctx); err != nil {
		t.Fatal(err)
	}

	var statuses []string
	start := time.Now()
	for _, text := range []string{"a", "b", "c"} {
		res, err := e.Handle("chat.send", json.RawMessage(`{"chat_id":`+itoa(chat)+`,"text":"`+text+`"}`))
		if err != nil {
			t.Fatal(err)
		}
		r := res.(map[string]any)
		m, _ := st.Message(ctx, r["message_id"].(int64))
		statuses = append(statuses, m.Status)
	}
	if time.Since(start) > 200*time.Millisecond {
		t.Fatalf("sending blocked for %v", time.Since(start))
	}
	if statuses[1] != "queued" || statuses[2] != "queued" {
		t.Fatalf("statuses = %v, want 2nd and 3rd queued (clock icon)", statuses)
	}

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		fc.mu.Lock()
		n := len(fc.sent)
		fc.mu.Unlock()
		if n == 3 {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	fc.mu.Lock()
	defer fc.mu.Unlock()
	if len(fc.sent) != 3 {
		t.Fatalf("only %d of 3 delivered", len(fc.sent))
	}
	for i := 1; i < 3; i++ {
		if gap := fc.sent[i].Sub(fc.sent[i-1]); gap < 1900*time.Millisecond {
			t.Fatalf("gap %d = %v, want ≥ 2s per-chat spacing", i, gap)
		}
	}
	var sent int
	st.DB.QueryRow(`SELECT count(*) FROM messages WHERE status = 'sent' AND remote_id LIKE 'remote-%'`).Scan(&sent)
	if sent != 3 {
		t.Fatalf("%d messages marked sent, want 3 (clock → tick)", sent)
	}
}

func itoa(v int64) string { b, _ := json.Marshal(v); return string(b) }

func TestChatsChangedCoalescingBurst(t *testing.T) {
	st, err := store.New(filepath.Join(t.TempDir(), "cc.db"), bytes.Repeat([]byte{2}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	pr, pw := io.Pipe()
	defer pr.Close()
	defer pw.Close()

	e := New(st, ipc.NewPeer(bytes.NewReader(nil), pw), nil, t.TempDir())
	defer e.StopAll()

	var mu sync.Mutex
	var emits [][]int64
	uiPeer := ipc.NewPeer(pr, io.Discard)
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = uiPeer.Run(nil, func(event string, data json.RawMessage) {
			if event != "chats_changed" {
				return
			}
			var p struct {
				ChatIDs []int64 `json:"chat_ids"`
			}
			if json.Unmarshal(data, &p) == nil {
				mu.Lock()
				emits = append(emits, p.ChatIDs)
				mu.Unlock()
			}
		})
	}()

	for i := 0; i < 50; i++ {
		e.ChatsChanged(int64(10-i%10), int64(1+i%5))
		time.Sleep(time.Millisecond)
	}
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(emits)
		mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	_ = pw.Close()
	<-done
	mu.Lock()
	defer mu.Unlock()
	if len(emits) != 1 {
		t.Fatalf("emitted %d times during 50ms burst, want 1", len(emits))
	}
	if len(emits[0]) != 10 {
		t.Fatalf("got %d deduplicated chat IDs (%v), want 10", len(emits[0]), emits[0])
	}
}

func TestOutboxWakeAccount(t *testing.T) {
	st, err := store.New(filepath.Join(t.TempDir(), "ob.db"), bytes.Repeat([]byte{3}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "whatsapp", "+1", "WA")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "c1", Kind: "dm"})
	idErr, _, _ := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: 1, Body: "retry", Status: "queued"})
	_ = st.SetMessageStatus(ctx, idErr, "queued", "", "Waiting for internet", time.Now().Add(time.Minute).UnixMilli())
	idRL, _, _ := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: 2, Body: "rl", Status: "queued"})
	_ = st.SetMessageStatus(ctx, idRL, "queued", "", "", time.Now().Add(time.Minute).UnixMilli())

	e := New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), nil, t.TempDir())
	future := time.Now().Add(time.Minute).UnixMilli()
	_ = e.out.put(ctx, store.OutboxItem{MessageID: idErr, AccountID: acct, NotBefore: future, Payload: "{}"})
	_ = e.out.put(ctx, store.OutboxItem{MessageID: idRL, AccountID: acct, NotBefore: future, Payload: "{}"})

	e.out.wakeAccount(acct)

	e.out.mu.Lock()
	nbErr := e.out.items[idErr].NotBefore
	nbRL := e.out.items[idRL].NotBefore
	e.out.mu.Unlock()
	if nbErr >= future {
		t.Fatalf("error-waiting item was not woken: %d", nbErr)
	}
	if nbRL != future {
		t.Fatalf("rate-limited item should stay at %d, got %d", future, nbRL)
	}
}

type refusingConn struct {
	mu    sync.Mutex
	tries int
	err   error
}

func (f *refusingConn) Network() string                       { return "telegram" }
func (f *refusingConn) Start(context.Context) error           { return nil }
func (f *refusingConn) Stop()                                 {}
func (f *refusingConn) MarkRead(context.Context, string) error { return nil }
func (f *refusingConn) Send(context.Context, connector.Outgoing) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.tries++
	return "", f.err
}

// A refusal that trying again can't fix: the message fails at once, with the plain reason saved
// for the person to read (not after 5 silent tries, and never a stack trace).
func TestPermanentSendFailureIsNotRetried(t *testing.T) {
	st, err := store.New(filepath.Join(t.TempDir(), "p.db"), bytes.Repeat([]byte{4}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	fc := &refusingConn{err: &connector.PlainError{Plain: "You blocked this person on Telegram."}}
	e := New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), map[string]Factory{
		"telegram": func(store.Account, connector.Sink) (connector.Connector, error) { return fc, nil },
	}, t.TempDir())
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	acct, _ := st.UpsertAccount(ctx, "telegram", "1", "TG")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "u5", Kind: "dm"})
	_, _ = st.DB.Exec(`UPDATE chats SET has_contacted = 1 WHERE id = ?`, chat)
	if err := e.Start(ctx); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond) // the account's start-up marks it "connecting" first
	e.AccountState(acct, "connected", "")
	res, err := e.Handle("chat.send", json.RawMessage(`{"chat_id":`+itoa(chat)+`,"text":"hi"}`))
	if err != nil {
		t.Fatal(err)
	}
	id := res.(map[string]any)["message_id"].(int64)
	deadline := time.Now().Add(5 * time.Second)
	var status, reason string
	for time.Now().Before(deadline) {
		_ = st.DB.QueryRow(`SELECT status, error FROM messages WHERE id = ?`, id).Scan(&status, &reason)
		if status == "failed" {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if status != "failed" || reason != "You blocked this person on Telegram." {
		t.Fatalf("status=%q reason=%q", status, reason)
	}
	time.Sleep(300 * time.Millisecond)
	fc.mu.Lock()
	defer fc.mu.Unlock()
	if fc.tries != 1 {
		t.Fatalf("a permanent failure was tried %d times", fc.tries)
	}
}

func TestBriefDropsStackTraces(t *testing.T) {
	err := errors.New("send text:\n    github.com/gotd/td/telegram/message.(*Builder).Text\n        github.com/gotd/td@v0.166.1/telegram/message/text.go:44\n  - rpcDoRequest:\n    github.com/gotd/td/mtproto.(*Conn).invoke\n        github.com/gotd/td@v0.166.1/mtproto/rpc.go:117\n  - rpc error code 400: PEER_ID_INVALID")
	if got := connector.Brief(err); got != "rpc error code 400: PEER_ID_INVALID" {
		t.Fatalf("Brief = %q", got)
	}
}
