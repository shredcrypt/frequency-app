package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

type readConn struct {
	mu   sync.Mutex
	net  string
	told []string
	fail bool
	on   func(string)
}

func (f *readConn) Network() string             { return f.net }
func (f *readConn) Start(context.Context) error { return nil }
func (f *readConn) Stop()                       {}
func (f *readConn) Send(context.Context, connector.Outgoing) (string, error) {
	return "", nil
}
func (f *readConn) MarkRead(_ context.Context, id string) error {
	f.mu.Lock()
	f.told = append(f.told, id)
	fail, on := f.fail, f.on
	f.mu.Unlock()
	if on != nil {
		on(id)
	}
	if fail {
		return errors.New("no")
	}
	return nil
}
func (f *readConn) seen() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.told)
}

type readMail struct {
	readConn
	calls int
}

func (f *readMail) MarkManyRead(_ context.Context, ids []string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.fail {
		return errors.New("no")
	}
	f.told = append(f.told, ids...)
	return nil
}

func (l *lockedBuffer) has(s string) bool { return strings.Contains(l.String(), s) }

func readSetup(t *testing.T, wa *readConn, gm *readMail) (*Engine, *store.Store, *lockedBuffer, int64, int64) {
	t.Helper()
	old := markReadGap
	markReadGap = time.Millisecond
	t.Cleanup(func() { markReadGap = old })
	st, err := store.New(filepath.Join(t.TempDir(), "f.db"), bytes.Repeat([]byte{3}, 32))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	out := &lockedBuffer{}
	e := New(st, ipc.NewPeer(bytes.NewReader(nil), struct{ io.Writer }{out}), map[string]Factory{
		"whatsapp": func(store.Account, connector.Sink) (connector.Connector, error) { return wa, nil },
		"gmail":    func(store.Account, connector.Sink) (connector.Connector, error) { return gm, nil },
	}, t.TempDir())
	ctx := context.Background()
	w, _ := st.UpsertAccount(ctx, "whatsapp", "+1", "WA")
	g, _ := st.UpsertAccount(ctx, "gmail", "me@example.com", "me")
	if err := e.Start(ctx); err != nil {
		t.Fatal(err)
	}
	return e, st, out, w, g
}

func unreadChat(t *testing.T, st *store.Store, acct int64, remote, kind string) int64 {
	t.Helper()
	id, err := st.UpsertChat(context.Background(), acct, store.ChatInfo{RemoteID: remote, Kind: kind})
	if err != nil {
		t.Fatal(err)
	}
	_, _ = st.DB.Exec(`UPDATE chats SET unread = 2 WHERE id = ?`, id)
	return id
}

func markAll(t *testing.T, e *Engine, private bool, ids ...int64) int {
	t.Helper()
	raw, _ := json.Marshal(map[string]any{"chat_ids": ids, "private": private})
	res, err := e.Handle("chats.markAllRead", raw)
	if err != nil {
		t.Fatal(err)
	}
	return res.(map[string]any)["marked"].(int)
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(3 * time.Second); time.Now().Before(end); time.Sleep(5 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatal("never happened: " + what)
}

func stillUnread(st *store.Store) (n int) {
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM chats WHERE unread > 0 OR marked_unread > 0`).Scan(&n)
	return n
}

// Everything asked for is cleared, chats left out stay unread, and each service hears about its own chats.
func TestMarkAllRead(t *testing.T) {
	wa, gm := &readConn{net: "whatsapp"}, &readMail{readConn: readConn{net: "gmail"}}
	e, st, _, w, g := readSetup(t, wa, gm)
	a, b := unreadChat(t, st, w, "a", "dm"), unreadChat(t, st, w, "b", "group")
	_, _ = st.DB.Exec(`UPDATE chats SET unread = 0, marked_unread = 1 WHERE id = ?`, b)
	kept := unreadChat(t, st, w, "kept", "dm")
	read, _ := st.UpsertChat(context.Background(), w, store.ChatInfo{RemoteID: "already", Kind: "dm"})
	m1, m2 := unreadChat(t, st, g, "t1", "mail_thread"), unreadChat(t, st, g, "t2", "mail_thread")
	if n := markAll(t, e, false, a, b, read, m1, m2); n != 4 {
		t.Fatalf("marked %d, want 4", n)
	}
	if n := stillUnread(st); n != 1 {
		t.Fatalf("%d chats still unread, want only the one left out (%d)", n, kept)
	}
	eventually(t, "both told", func() bool { return len(wa.seen()) == 2 && len(gm.seen()) == 2 })
	if got := wa.seen(); !slices.Contains(got, "a") || !slices.Contains(got, "b") {
		t.Fatalf("told %v", got)
	}
	if gm.calls != 1 {
		t.Fatalf("mail took %d requests, want one", gm.calls)
	}
}

// Nobody is told when you asked for that: privately, in one chat, or with read receipts off. Mail always hears it.
func TestMarkAllReadPrivate(t *testing.T) {
	wa, gm := &readConn{net: "whatsapp"}, &readMail{readConn: readConn{net: "gmail"}}
	e, st, _, w, g := readSetup(t, wa, gm)
	ctx := context.Background()
	markAll(t, e, true, unreadChat(t, st, w, "a", "dm"), unreadChat(t, st, g, "t1", "mail_thread"))
	eventually(t, "mail told", func() bool { return len(gm.seen()) == 1 })

	quiet, open := unreadChat(t, st, w, "quiet", "dm"), unreadChat(t, st, w, "open", "dm")
	_ = st.SetSetting(ctx, "noreceipts:"+itoa(quiet), "1")
	markAll(t, e, false, quiet, open)
	eventually(t, "open told", func() bool { return len(wa.seen()) == 1 })

	_ = st.SetSetting(ctx, "privacy.send_read_receipts", "false")
	markAll(t, e, false, unreadChat(t, st, w, "off", "dm"))
	time.Sleep(60 * time.Millisecond)
	if got := wa.seen(); !slices.Equal(got, []string{"open"}) {
		t.Fatalf("told %v, want only open", got)
	}
	if n := stillUnread(st); n != 0 {
		t.Fatalf("%d still unread here", n)
	}
}

// A message that comes in while the others are being told isn't reported as read.
func TestMarkAllReadLeavesNewMessages(t *testing.T) {
	wa, gm := &readConn{net: "whatsapp"}, &readMail{readConn: readConn{net: "gmail"}}
	e, st, _, w, _ := readSetup(t, wa, gm)
	a, b, c := unreadChat(t, st, w, "a", "dm"), unreadChat(t, st, w, "b", "dm"), unreadChat(t, st, w, "c", "dm")
	wa.on = func(id string) {
		if id == "a" {
			_, _ = st.DB.Exec(`UPDATE chats SET unread = 1 WHERE id = ?`, b)
		}
	}
	markAll(t, e, false, a, b, c)
	eventually(t, "c told", func() bool { return slices.Contains(wa.seen(), "c") })
	if slices.Contains(wa.seen(), "b") {
		t.Fatal("b has a new message and was reported as read")
	}
}

// A service that doesn't work is asked three times, not once per chat, and the person hears it once.
func TestMarkAllReadFailure(t *testing.T) {
	wa, gm := &readConn{net: "whatsapp", fail: true}, &readMail{readConn: readConn{net: "gmail"}}
	e, st, out, w, _ := readSetup(t, wa, gm)
	var ids []int64
	for _, r := range []string{"a", "b", "c", "d", "e"} {
		ids = append(ids, unreadChat(t, st, w, r, "dm"))
	}
	markAll(t, e, false, ids...)
	eventually(t, "the person is told", func() bool { return out.has("5 of 5 chats couldn't be marked read on WhatsApp") })
	if n := len(wa.seen()); n != 3 {
		t.Fatalf("asked %d times, want 3", n)
	}
	if n := stillUnread(st); n != 0 {
		t.Fatalf("%d still unread here", n)
	}
}
