package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/connector"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

// A photo they sent is described once, reaches the prompt as [photo: …], and the draft's other
// answers are kept so a send of an alternative is recorded as that option, not "replaced".
func TestDraftSeesPhotosAndRecordsOptions(t *testing.T) {
	e, st := newAIEngine(t)
	seedTestContacts(t, e)
	var emitted bytes.Buffer
	e.ui = ipc.NewPeer(bytes.NewReader(nil), &emitted)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550009", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "nora", Kind: "dm", Title: "Nora"})
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: 1, Body: "Do you ever just dissociate?"}); err != nil {
		t.Fatal(err)
	}
	photo, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: 2, Kind: "image", SenderName: "Nora"})
	if err != nil {
		t.Fatal(err)
	}
	img := image.NewRGBA(image.Rect(0, 0, 40, 30))
	for x := 0; x < 40; x++ {
		img.Set(x, 10, color.RGBA{200, 0, 0, 255})
	}
	path := filepath.Join(t.TempDir(), "p.png")
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	if err := os.WriteFile(path, buf.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB.Exec(`INSERT INTO attachments (message_id, mime, name, size, local_path) VALUES (?, 'image/png', 'p.png', ?, ?)`, photo, buf.Len(), path); err != nil {
		t.Fatal(err)
	}
	_ = st.SetSecret(ctx, 0, "openrouter_key", "k")

	origD, origG, origA := describeImage, runGenerate, freeAllowance
	t.Cleanup(func() { freeAllowance = origA })
	freeAllowance = func(context.Context, string) (int, int, bool) { return 900, 1000, true }
	t.Cleanup(func() { describeImage, runGenerate = origD, origG })
	looks := 0
	describeImage = func(_ context.Context, _ string, b []byte, mime string) (string, string, int, error) {
		looks++
		if mime != "image/jpeg" || len(b) < 100 || b[0] != 0xFF || b[1] != 0xD8 {
			t.Errorf("not a JPEG: mime=%s len=%d", mime, len(b))
		}
		return "a meme of a cat staring blankly at a wall", "vision/model", 2, nil
	}
	var got ai.Input
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		got = in
		opts := []ai.Option{{Text: "lmao that's me every monday", Model: "a"}, {Text: "literally me rn", Model: "b"}, {Text: "aw babe", Model: "c", Score: -5}}
		return ai.Draft{Text: opts[0].Text, Model: "a", Options: opts, Requests: 3}, nil
	}
	// Not decided yet: the photo is NOT shown to a vision model; the app is told one is waiting.
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	if looks != 0 || got.History[len(got.History)-1].Text != "[photo]" || !strings.Contains(emitted.String(), `"photos_waiting":1`) {
		t.Fatalf("undecided: looks=%d last=%q event=%s", looks, got.History[len(got.History)-1].Text, emitted.String())
	}
	// The persona's clock, not this Mac's.
	if got.Now.Location().String() != "America/Toronto" || got.History[0].At.Location().String() != "America/Toronto" {
		t.Fatalf("clock zone = %s / %s", got.Now.Location(), got.History[0].At.Location())
	}
	emitted.Reset()
	cfg := e.aiConfig(ctx)
	cfg.Photos = "on"
	b, _ := json.Marshal(cfg)
	if _, _, err := e.handleAI(ctx, "ai.setConfig", b); err != nil {
		t.Fatal(err)
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	last := got.History[len(got.History)-1].Text
	if last != "[photo: a meme of a cat staring blankly at a wall]" {
		t.Fatalf("photo line = %q", last)
	}
	// The far-worse third answer is not offered.
	if !strings.Contains(emitted.String(), `"alternatives":["literally me rn"]`) {
		t.Fatalf("event: %s", emitted.String())
	}
	// A second draft reuses the saved description.
	if _, err := e.draftNow(ctx, chat, false, "", "", "manual"); err != nil || looks != 1 {
		t.Fatalf("looks=%d err=%v", looks, err)
	}
	var opts string
	var seen, asked, requests, photoReq int
	_ = st.DB.QueryRow(`SELECT options_json, photos_seen, photos_asked, requests, photo_requests FROM ai_events WHERE chat_id = ? AND photo_requests > 0 ORDER BY id DESC LIMIT 1`, chat).Scan(&opts, &seen, &asked, &requests, &photoReq)
	var parsed []ai.Option
	if json.Unmarshal([]byte(opts), &parsed) != nil || len(parsed) != 3 || seen != 1 || asked != 1 || requests != 3 || photoReq != 2 {
		t.Fatalf("record: opts=%s seen=%d asked=%d requests=%d photo_requests=%d", opts, seen, asked, requests, photoReq)
	}
	e.aiRecordSent(ctx, chatInfoForAI{ID: chat, Network: "signal", Title: "Nora"}, "literally me rn", 99, "composer_ai", false)
	var status string
	var picked int
	_ = st.DB.QueryRow(`SELECT status, picked_option FROM ai_events WHERE chat_id = ? ORDER BY id DESC LIMIT 1`, chat).Scan(&status, &picked)
	if status != aiStatusAsIs || picked != 1 {
		t.Fatalf("send of the alternative recorded as %s option=%d", status, picked)
	}
}

func TestPhotoLabels(t *testing.T) {
	for kind, want := range map[string]string{"image": "[photo]", "audio": "[voice note]", "gif": "[GIF]", "video": "[video]", "file": "[file]"} {
		if got := aiPhotoLabel(kind, ""); got != want {
			t.Errorf("%s → %q", kind, got)
		}
	}
}

// fakeFetcher stands in for Signal: a photo with no preview is downloaded through FetchAttachment.
type fakeFetcher struct {
	dir   string
	calls int
}

func (f *fakeFetcher) Network() string                                          { return "signal" }
func (f *fakeFetcher) Start(context.Context) error                              { return nil }
func (f *fakeFetcher) Stop()                                                    {}
func (f *fakeFetcher) Send(context.Context, connector.Outgoing) (string, error) { return "", nil }
func (f *fakeFetcher) MarkRead(context.Context, string) error                   { return nil }
func (f *fakeFetcher) FetchAttachment(_ context.Context, msgID int64, ref, name string) (string, error) {
	f.calls++
	p := filepath.Join(f.dir, fmt.Sprintf("%d-%s", f.calls, name))
	return p, os.WriteFile(p, []byte("jpeg bytes for "+ref), 0o600)
}

func TestPhotoWithoutPreviewDownloadsAndMissingCopyComesBack(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550010", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "nora", Kind: "dm", Title: "Nora"})
	msg, _, _ := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: 5, Kind: "image"})
	res, err := st.DB.Exec(`INSERT INTO attachments (message_id, mime, name, size, remote_ref) VALUES (?, 'image/jpeg', 'photo.jpg', 10, 'cdn-ref')`, msg)
	if err != nil {
		t.Fatal(err)
	}
	att, _ := res.LastInsertId()
	f := &fakeFetcher{dir: t.TempDir()}
	e.mu.Lock()
	if e.conns == nil {
		e.conns = map[int64]connector.Connector{}
	}
	e.conns[acct] = f
	e.mu.Unlock()

	p, err := e.openAttachment(ctx, att)
	if err != nil || f.calls != 1 {
		t.Fatalf("first open: path=%q calls=%d err=%v", p, f.calls, err)
	}
	if again, _ := e.openAttachment(ctx, att); again != p || f.calls != 1 {
		t.Fatalf("second open downloaded again: %q calls=%d", again, f.calls)
	}
	_ = os.Remove(p) // disk cleanup deletes the saved copy
	p2, err := e.openAttachment(ctx, att)
	if err != nil || f.calls != 2 || p2 == p {
		t.Fatalf("missing copy: path=%q calls=%d err=%v", p2, f.calls, err)
	}
	if _, err := os.Stat(p2); err != nil {
		t.Fatal(err)
	}
	// A file with nothing to download it from again says so in words.
	res, _ = st.DB.Exec(`INSERT INTO attachments (message_id, mime, name, size, local_path) VALUES (?, 'image/jpeg', 'x.jpg', 10, '/nonexistent/x.jpg')`, msg)
	gone, _ := res.LastInsertId()
	if _, err := e.openAttachment(ctx, gone); err == nil || !strings.Contains(err.Error(), "saved copy of this file is gone") {
		t.Fatalf("gone file: %v", err)
	}
	if _, err := e.openAttachment(ctx, 99999); err == nil || strings.Contains(err.Error(), "sql") {
		t.Fatalf("unknown attachment error: %v", err)
	}
}

func TestOneModelWhenTheFreeAllowanceIsLow(t *testing.T) {
	e, _ := newAIEngine(t)
	e.ai.allowMu.Lock()
	e.ai.allowAt = time.Time{} // this test is about the refresh newAIEngine holds off
	e.ai.allowMu.Unlock()
	orig := freeAllowance
	t.Cleanup(func() { freeAllowance = orig })
	done := make(chan struct{}, 1)
	freeAllowance = func(context.Context, string) (int, int, bool) { done <- struct{}{}; return 40, 1000, true }
	cfg := ai.DefaultConfig()
	if w, _ := e.aiWave("k", cfg); w != 2 {
		t.Fatalf("before the allowance is known: %d", w)
	}
	<-done
	for i := 0; i < 200; i++ {
		e.ai.allowMu.Lock()
		ok := e.ai.allowOK
		e.ai.allowMu.Unlock()
		if ok {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if w, why := e.aiWave("k", cfg); w != 1 || why != "allowance_low" {
		t.Fatalf("low allowance: %d %s", w, why)
	}
	cfg.Answers = 1
	if w, why := e.aiWave("k", cfg); w != 1 || why != "allowance_low" {
		t.Fatalf("one model and a low allowance must still say low (photos skipped): %d %q", w, why)
	}
	cfg.Answers = 2
	e.ai.allowMu.Lock()
	e.ai.allowLeft = 800
	e.ai.allowMu.Unlock()
	if w, _ := e.aiWave("k", cfg); w != 2 {
		t.Fatalf("setting: %d", w)
	}
	// An account without credits gets 50 a day: 40 left of 50 is plenty, 5 left is low.
	e.ai.allowMu.Lock()
	e.ai.allowLeft, e.ai.allowLimit = 40, 50
	e.ai.allowMu.Unlock()
	if w, why := e.aiWave("k", cfg); w != 2 || why != "" {
		t.Fatalf("40 of 50 left: %d %q", w, why)
	}
	e.ai.allowMu.Lock()
	e.ai.allowLeft = 5
	e.ai.allowMu.Unlock()
	if w, why := e.aiWave("k", cfg); w != 1 || why != "allowance_low" {
		t.Fatalf("5 of 50 left: %d %q", w, why)
	}
}

// A photo the models refuse is not tried again for a day, the app is told why, and a draft that
// fails still records the requests it spent.
func TestPhotoRefusedSaysWhyAndFailedDraftCountsRequests(t *testing.T) {
	e, st := newAIEngine(t)
	var emitted bytes.Buffer
	e.ui = ipc.NewPeer(bytes.NewReader(nil), &emitted)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550011", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "x", Kind: "dm", Title: "X"})
	photo, _, _ := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: 2, Kind: "image"})
	path := filepath.Join(t.TempDir(), "p.png")
	var buf bytes.Buffer
	_ = png.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 8, 8)))
	_ = os.WriteFile(path, buf.Bytes(), 0o600)
	_, _ = st.DB.Exec(`INSERT INTO attachments (message_id, mime, name, size, local_path) VALUES (?, 'image/png', 'p.png', 10, ?)`, photo, path)
	_ = st.SetSecret(ctx, 0, "openrouter_key", "k")
	cfg := e.aiConfig(ctx)
	cfg.Photos = "on"
	b, _ := json.Marshal(cfg)
	_, _, _ = e.handleAI(ctx, "ai.setConfig", b)

	origD, origG := describeImage, runGenerate
	t.Cleanup(func() { describeImage, runGenerate = origD, origG })
	looks := 0
	describeImage = func(context.Context, string, []byte, string) (string, string, int, error) {
		looks++
		return "", "", 3, ai.ErrDeclined
	}
	runGenerate = func(context.Context, string, []string, ai.Input) (ai.Draft, error) {
		return ai.Draft{Text: "ok", Model: "m", Options: []ai.Option{{Text: "ok", Model: "m"}}, Requests: 3}, nil
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(emitted.String(), `"photo_problem":"the free AI models refused to describe it"`) {
		t.Fatalf("event: %s", emitted.String())
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "manual"); err != nil || looks != 1 {
		t.Fatalf("refused photo tried again at once: looks=%d err=%v", looks, err)
	}
	runGenerate = func(context.Context, string, []string, ai.Input) (ai.Draft, error) {
		return ai.Draft{Requests: 4}, errors.New("all models busy")
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "manual"); err == nil {
		t.Fatal("expected the draft to fail")
	}
	var kind string
	var requests int
	_ = st.DB.QueryRow(`SELECT kind, requests FROM ai_events WHERE chat_id = ? ORDER BY id DESC LIMIT 1`, chat).Scan(&kind, &requests)
	if kind != aiEventFailed || requests != 4 {
		t.Fatalf("failed draft recorded kind=%s requests=%d", kind, requests)
	}
}

func TestPhotosSkippedWhenAllowanceLow(t *testing.T) {
	e, st := newAIEngine(t)
	var emitted bytes.Buffer
	e.ui = ipc.NewPeer(bytes.NewReader(nil), &emitted)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550012", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "y", Kind: "dm", Title: "Y"})
	_, _, _ = st.InsertMessage(ctx, store.Message{ChatID: chat, TS: 2, Kind: "image"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "k")
	cfg := e.aiConfig(ctx)
	cfg.Photos = "on"
	b, _ := json.Marshal(cfg)
	_, _, _ = e.handleAI(ctx, "ai.setConfig", b)
	e.ai.allowMu.Lock()
	e.ai.allowLeft, e.ai.allowOK, e.ai.allowAt = 30, true, time.Now()
	e.ai.allowMu.Unlock()
	origD, origG := describeImage, runGenerate
	t.Cleanup(func() { describeImage, runGenerate = origD, origG })
	describeImage = func(context.Context, string, []byte, string) (string, string, int, error) {
		t.Error("photo looked at with the allowance nearly gone")
		return "", "", 1, nil
	}
	var wave int
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		wave = in.Wave
		return ai.Draft{Text: "ok", Model: "m"}, nil
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	if wave != 1 || !strings.Contains(emitted.String(), "nearly used up") {
		t.Fatalf("wave=%d event=%s", wave, emitted.String())
	}
}
