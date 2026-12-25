package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/ipc"
	"frequency/core/internal/ratelimit"
	"frequency/core/internal/store"
)

// fileConn uploads "files" slowly and lets a test hold, fail or break it.
type fileConn struct {
	mu      sync.Mutex
	got     []connector.Outgoing
	uploads chan struct{} // closed = uploads finish
	fail    []error       // one per try, then success
	crash   bool
}

func (f *fileConn) Network() string                        { return "signal" }
func (f *fileConn) Start(context.Context) error            { return nil }
func (f *fileConn) Stop()                                  {}
func (f *fileConn) MarkRead(context.Context, string) error { return nil }
func (f *fileConn) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if f.crash {
		panic("boom")
	}
	if len(out.Files) > 0 && f.uploads != nil {
		out.Progress(10, 100)
		select {
		case <-f.uploads:
		case <-ctx.Done():
			return "", context.Cause(ctx)
		}
	}
	f.mu.Lock()
	var err error
	if len(f.fail) > 0 {
		err, f.fail = f.fail[0], f.fail[1:]
	}
	f.mu.Unlock()
	if err != nil {
		return "", err
	}
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	f.mu.Lock()
	f.got = append(f.got, out)
	f.mu.Unlock()
	return "r" + itoa(out.MessageID), nil
}

func (f *fileConn) sent() []connector.Outgoing {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]connector.Outgoing(nil), f.got...)
}

func fileEngine(t *testing.T, fc *fileConn) (*Engine, *store.Store, int64, string) {
	t.Helper()
	dir := t.TempDir()
	st, err := store.New(filepath.Join(dir, "f.db"), bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	e := New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), map[string]Factory{
		"signal": func(store.Account, connector.Sink) (connector.Connector, error) { return fc, nil },
	}, dir)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(func() { cancel(); e.StopAll(); st.Close() })
	acct, _ := st.UpsertAccount(ctx, "signal", "me", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "c", Kind: "dm"})
	_, _ = st.DB.Exec(`UPDATE chats SET has_contacted = 1 WHERE id = ?`, chat)
	_ = e.limiter.SetConfig(ctx, "signal", off())
	if err := e.Start(ctx); err != nil {
		t.Fatal(err)
	}
	time.Sleep(150 * time.Millisecond) // start-up marks the account "connecting" first
	e.AccountState(acct, "connected", "")
	film := filepath.Join(t.TempDir(), "film.mp4")
	if err := os.WriteFile(film, bytes.Repeat([]byte("film"), 5000), 0o600); err != nil {
		t.Fatal(err)
	}
	return e, st, chat, film
}

func sendFile(t *testing.T, e *Engine, chat int64, text string, files ...string) int64 {
	t.Helper()
	p, _ := json.Marshal(map[string]any{"chat_id": chat, "text": text, "files": files})
	res, err := e.Handle("chat.send", p)
	if err != nil {
		t.Fatal(err)
	}
	return res.(map[string]any)["message_id"].(int64)
}

func waitStatus(t *testing.T, st *store.Store, id int64, want string) string {
	t.Helper()
	var status, reason string
	for end := time.Now().Add(8 * time.Second); time.Now().Before(end); time.Sleep(15 * time.Millisecond) {
		_ = st.DB.QueryRow(`SELECT status, error FROM messages WHERE id = ?`, id).Scan(&status, &reason)
		if status == want {
			return reason
		}
	}
	t.Fatalf("message %d is %q (%s), want %q", id, status, reason, want)
	return ""
}

// A video with a caption is a video: filed as "text", the chat showed the caption and no video.
func TestVideoWithCaptionIsAVideo(t *testing.T) {
	fc := &fileConn{}
	e, st, chat, film := fileEngine(t, fc)
	id := sendFile(t, e, chat, "look at this", film)
	waitStatus(t, st, id, "sent")
	var kind, body, local string
	var size int64
	if err := st.DB.QueryRow(`SELECT m.kind, m.body, a.local_path, a.size FROM messages m JOIN attachments a ON a.message_id = m.id WHERE m.id = ?`, id).
		Scan(&kind, &body, &local, &size); err != nil {
		t.Fatal(err)
	}
	if kind != "video" || body != "look at this" || size != 20000 {
		t.Fatalf("kind=%q body=%q size=%d", kind, body, size)
	}
	if b, err := os.ReadFile(local); err != nil || len(b) != 20000 {
		t.Fatalf("our copy: %v", err)
	}
	out := fc.sent()[0]
	if out.Text != "look at this" || len(out.Files) != 1 || out.FileMedia(0).Mime != "video/mp4" || out.TS == 0 {
		t.Fatalf("sent %+v", out)
	}
}

// Stop while the file is going up: nothing is sent, the message is gone, the chat's summary is back.
func TestStopWhileUploading(t *testing.T) {
	fc := &fileConn{uploads: make(chan struct{})}
	e, st, chat, film := fileEngine(t, fc)
	before := sendFile(t, e, chat, "earlier text")
	waitStatus(t, st, before, "sent")
	id := sendFile(t, e, chat, "wrong file", film)
	waitStatus(t, st, id, "sending")
	time.Sleep(50 * time.Millisecond)
	if _, err := e.Handle("message.cancel", json.RawMessage(`{"message_id":`+itoa(id)+`}`)); err != nil {
		t.Fatal(err)
	}
	close(fc.uploads)
	time.Sleep(200 * time.Millisecond)
	if n := len(fc.sent()); n != 1 {
		t.Fatalf("%d messages went out, want only the earlier text", n)
	}
	var n int
	st.DB.QueryRow(`SELECT (SELECT count(*) FROM messages WHERE id = ?1) + (SELECT count(*) FROM outbox) + (SELECT count(*) FROM attachments)`, id).Scan(&n)
	if n != 0 {
		t.Fatalf("%d rows of the stopped message are left", n)
	}
	var preview string
	st.DB.QueryRow(`SELECT last_preview FROM chats WHERE id = ?`, chat).Scan(&preview)
	if preview != "earlier text" {
		t.Fatalf("chat list still says %q", preview)
	}
	if _, err := os.Stat(filepath.Join(e.dataDir, "attachments", itoa(id))); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("our copy of the stopped file is still there: %v", err)
	}
	if _, err := os.Stat(film); err != nil {
		t.Fatalf("the person's own file was touched: %v", err)
	}
	// The next message must not get the stopped one's number, and with it the stopped file.
	if next := sendFile(t, e, chat, "", film); next <= id {
		t.Fatalf("message %d reuses the number of stopped message %d", next, id)
	}
}

// Once the message itself is out, Stop says so instead of pretending.
func TestStopTooLate(t *testing.T) {
	fc := &fileConn{}
	e, st, chat, film := fileEngine(t, fc)
	id := sendFile(t, e, chat, "", film)
	waitStatus(t, st, id, "sent")
	if _, err := e.Handle("message.cancel", json.RawMessage(`{"message_id":`+itoa(id)+`}`)); !errors.Is(err, errAlreadyOut) {
		t.Fatalf("got %v", err)
	}
	waitStatus(t, st, id, "sent")
}

// Text typed while a big file goes up is sent straight away.
func TestTextDoesNotWaitBehindAFile(t *testing.T) {
	fc := &fileConn{uploads: make(chan struct{})}
	e, st, chat, film := fileEngine(t, fc)
	file := sendFile(t, e, chat, "", film)
	text := sendFile(t, e, chat, "still here")
	waitStatus(t, st, text, "sent")
	waitStatus(t, st, file, "sending")
	close(fc.uploads)
	waitStatus(t, st, file, "sent")
}

// Try Again after a failure sends the file again, not only the caption.
func TestTryAgainKeepsTheFile(t *testing.T) {
	fc := &fileConn{fail: []error{&connector.PlainError{Plain: "no"}, &connector.PlainError{Plain: "no"}}}
	e, st, chat, film := fileEngine(t, fc)
	id := sendFile(t, e, chat, "caption", film)
	waitStatus(t, st, id, "failed")
	// The file moved meanwhile: our own copy is what counts.
	_ = os.Remove(film)
	retry := json.RawMessage(`{"message_id":` + itoa(id) + `}`)
	if _, err := e.Handle("message.retry", retry); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	waitStatus(t, st, id, "failed")
	// The same for a message that failed in an older version, which kept nothing in the outbox.
	_, _ = st.DB.Exec(`DELETE FROM outbox`)
	if _, err := e.Handle("message.retry", retry); err != nil {
		t.Fatal(err)
	}
	waitStatus(t, st, id, "sent")
	got := fc.sent()
	if len(got) != 1 || len(got[0].Files) != 1 || got[0].Text != "caption" {
		t.Fatalf("sent %+v", got)
	}
}

// A failed message is never sent by itself after a restart.
func TestFailedMessageStaysPutAfterRestart(t *testing.T) {
	fc := &fileConn{fail: []error{&connector.PlainError{Plain: "no"}}}
	e, st, chat, film := fileEngine(t, fc)
	id := sendFile(t, e, chat, "", film)
	waitStatus(t, st, id, "failed")
	again := newOutbox(e)
	if err := again.load(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(again.items) != 0 {
		t.Fatalf("%d failed messages would go out by themselves", len(again.items))
	}
	if _, err := e.Handle("message.cancel", json.RawMessage(`{"message_id":`+itoa(id)+`}`)); err != nil {
		t.Fatalf("removing a failed message: %v", err)
	}
}

// Running out of time is written down, so the message never shows "sending" for ever.
func TestStalledUploadIsNotStuck(t *testing.T) {
	oldStall, oldText := fileStall, textLimit
	fileStall = 100 * time.Millisecond
	defer func() { fileStall, textLimit = oldStall, oldText }()
	fc := &fileConn{uploads: make(chan struct{})}
	e, st, chat, film := fileEngine(t, fc)
	id := sendFile(t, e, chat, "", film)
	reason := waitStatus(t, st, id, "queued")
	if reason != "The connection to Signal was too slow or dropped." {
		t.Fatalf("reason %q", reason)
	}
	close(fc.uploads)
	waitStatus(t, st, id, "sent")
}

// A crash while sending fails that message and nothing else.
func TestCrashInOneSendIsContained(t *testing.T) {
	fc := &fileConn{crash: true}
	e, st, chat, film := fileEngine(t, fc)
	waitStatus(t, st, sendFile(t, e, chat, "", film), "failed")
	fc.crash = false
	waitStatus(t, st, sendFile(t, e, chat, "", film), "sent")
}

// A file that can't be read is refused up front: never a message without its file.
func TestUnreadableFileIsRefused(t *testing.T) {
	fc := &fileConn{}
	e, st, chat, film := fileEngine(t, fc)
	empty := filepath.Join(t.TempDir(), "empty.mp4")
	_ = os.WriteFile(empty, nil, 0o600)
	for _, bad := range []string{film + ".gone", filepath.Dir(film), empty} {
		p, _ := json.Marshal(map[string]any{"chat_id": chat, "text": "caption", "files": []string{bad}})
		if _, err := e.Handle("chat.send", p); !isPlain(err) {
			t.Fatalf("%s: %v", bad, err)
		}
	}
	var n int
	st.DB.QueryRow(`SELECT count(*) FROM messages`).Scan(&n)
	if n != 0 || len(fc.sent()) != 0 {
		t.Fatalf("%d messages were made", n)
	}
}

func TestSendTimesAreNeverShared(t *testing.T) {
	e := &Engine{}
	now := time.Now()
	seen := map[int64]bool{}
	for range 100 {
		ts := e.sendTime(now)
		if seen[ts] {
			t.Fatal("two messages got the same time")
		}
		seen[ts] = true
	}
}

func off() ratelimit.NetworkConfig {
	return ratelimit.NetworkConfig{Enabled: false, Preset: ratelimit.Safe}
}

type selfConn struct {
	fileConn
	alone bool
}

func (s *selfConn) OnlyMe(_ context.Context, chat string) (bool, error) { return s.alone, nil }

// The self check never reaches a chat with anyone else in it, whatever it is called.
func TestSelfCheckOnlyReachesMe(t *testing.T) {
	fc := &selfConn{}
	e, st, chat, film := fileEngine(t, &fc.fileConn)
	e.mu.Lock()
	for id := range e.conns {
		e.conns[id] = fc
	}
	e.mu.Unlock()
	p, _ := json.Marshal(map[string]any{"chat_id": chat, "text": "x", "files": []string{film}, "only_me": true})
	if _, err := e.Handle("chat.send", p); !errors.Is(err, errNotOnlyMe) {
		t.Fatalf("sent to a chat with other people: %v", err)
	}
	if n := len(fc.sent()); n != 0 {
		t.Fatalf("%d messages went out", n)
	}
	fc.alone = true
	if _, err := e.Handle("chat.send", p); err != nil {
		t.Fatal(err)
	}
	_, _ = st.DB.Exec(`UPDATE chats SET remote_id = 'me' WHERE id = ?`, chat)
	res, err := e.Handle("self.chat", json.RawMessage(`{"network":"signal"}`))
	if err != nil || res.(map[string]any)["chat_id"] != chat {
		t.Fatalf("%v %v", res, err)
	}
	fc.alone = false
	for _, m := range []string{"self.chat", "self.report", "self.unsend", "self.stop"} {
		if _, err := e.Handle(m, json.RawMessage(`{"network":"signal","message_id":1}`)); !errors.Is(err, errNotOnlyMe) {
			t.Fatalf("%s: %v", m, err)
		}
	}
}

// Try Again on a message that says "failed" while it is still being tried: it says it is on its way
// again and goes out once, never twice.
func TestTryAgainWhileStillWaitingShowsItOnItsWay(t *testing.T) {
	fc := &fileConn{uploads: make(chan struct{})}
	e, st, chat, film := fileEngine(t, fc)
	id := sendFile(t, e, chat, "caption", film)
	waitStatus(t, st, id, "sending")
	if _, err := st.DB.Exec(`UPDATE messages SET status = 'failed', error = 'no' WHERE id = ?`, id); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Handle("message.retry", json.RawMessage(`{"message_id":`+itoa(id)+`}`)); err != nil {
		t.Fatal(err)
	}
	waitStatus(t, st, id, "sending")
	close(fc.uploads)
	waitStatus(t, st, id, "sent")
	if got := fc.sent(); len(got) != 1 {
		t.Fatalf("sent %d times", len(got))
	}
}
