package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

type fakeMail struct {
	mu   sync.Mutex
	sent []connector.Outgoing
}

func (f *fakeMail) Network() string                         { return "gmail" }
func (f *fakeMail) Start(context.Context) error             { return nil }
func (f *fakeMail) Stop()                                   {}
func (f *fakeMail) MarkRead(context.Context, string) error  { return nil }
func (f *fakeMail) Send(_ context.Context, o connector.Outgoing) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sent = append(f.sent, o)
	return "gm-1", nil
}

// Email: shows immediately with the clock, Undo inside the window really stops it, otherwise it goes out.
func TestMailUndoWindow(t *testing.T) {
	st, err := store.New(filepath.Join(t.TempDir(), "f.db"), bytes.Repeat([]byte{2}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	fm := &fakeMail{}
	e := New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), map[string]Factory{
		"gmail": func(store.Account, connector.Sink) (connector.Connector, error) { return fm, nil },
	}, t.TempDir())
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "gmail", "me@gmail.com", "me@gmail.com")
	_ = st.SetSetting(ctx, "mail.undo_seconds", "1")
	if err := e.Start(ctx); err != nil {
		t.Fatal(err)
	}
	send := func(subject string) int64 {
		raw, _ := json.Marshal(map[string]any{"account_id": acct, "mail": map[string]any{"to": []string{"you@x.com"}, "subject": subject, "text": "hi"}})
		res, err := e.Handle("mail.send", raw)
		if err != nil {
			t.Fatal(err)
		}
		return res.(map[string]any)["message_id"].(int64)
	}
	undone := send("oops")
	kept := send("hello")
	if m, _ := st.Message(ctx, kept); m.Status != "queued" {
		t.Fatalf("status = %s, want queued (clock) during undo window", m.Status)
	}
	if _, err := e.Handle("message.cancel", json.RawMessage(`{"message_id":`+itoa(undone)+`}`)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(2500 * time.Millisecond)
	fm.mu.Lock()
	defer fm.mu.Unlock()
	if len(fm.sent) != 1 || fm.sent[0].Mail == nil || fm.sent[0].Mail.Subject != "hello" {
		t.Fatalf("sent = %+v, want only 'hello'", fm.sent)
	}
	if m, _ := st.Message(ctx, kept); m.Status != "sent" {
		t.Fatalf("after window status = %s", m.Status)
	}
	if _, err := st.Message(ctx, undone); err == nil {
		t.Fatal("undone message still exists")
	}
}
