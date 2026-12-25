package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

func newAIEngine(t *testing.T) (*Engine, *store.Store) {
	t.Helper()
	st, err := store.New(filepath.Join(t.TempDir(), "ai.db"), bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	e := New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), nil, t.TempDir())
	e.aiInit()
	// Never ask the real OpenRouter how many free requests are left.
	orig := freeAllowance
	freeAllowance = func(context.Context, string) (int, int, bool) { return 0, 0, false }
	t.Cleanup(func() { freeAllowance = orig })
	// No background refresh: it would read freeAllowance while the cleanup above puts it back.
	e.ai.allowMu.Lock()
	e.ai.allowAt = time.Now().Add(time.Hour)
	e.ai.allowMu.Unlock()
	aiPhotoFailed.Clear() // attachment ids repeat across test databases
	return e, st
}

func TestAIDefaultsDebounceAndContext(t *testing.T) {
	if aiIncomingDebounce != 650*time.Millisecond {
		t.Fatalf("debounce = %v, want 650ms", aiIncomingDebounce)
	}
	e, _ := newAIEngine(t)
	ctx := context.Background()
	cfg := e.aiConfig(ctx)
	if cfg.Context != 50 {
		t.Fatalf("default context = %d, want 50", cfg.Context)
	}
	if err := e.store.SetSetting(ctx, "ai.config", `{"context":0,"models":["custom/x"]}`); err != nil {
		t.Fatal(err)
	}
	e.aiInvalidate()
	cfg = e.aiConfig(ctx)
	if cfg.Context != 50 {
		t.Fatalf("blank context = %d, want 50", cfg.Context)
	}
	if len(cfg.Models) != 1 || cfg.Models[0] != "custom/x" {
		t.Fatalf("custom model was replaced: %v", cfg.Models)
	}
	if err := e.store.SetSetting(ctx, "ai.config", `{"context":12,"models":["custom/x"]}`); err != nil {
		t.Fatal(err)
	}
	e.aiInvalidate()
	cfg = e.aiConfig(ctx)
	if cfg.Context != 12 {
		t.Fatalf("saved context = %d, want 12", cfg.Context)
	}
}

func TestSendRecordsMaterialEditsOnly(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "signal", "+15550001", "Signal")
	if err != nil {
		t.Fatal(err)
	}
	chat, err := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "sam", Kind: "dm", Title: "Sam"})
	if err != nil {
		t.Fatal(err)
	}
	_, _ = st.DB.Exec(`UPDATE chats SET has_contacted = 1 WHERE id = ?`, chat)

	insertDraft := func(text string) {
		t.Helper()
		if _, err := st.DB.Exec(`INSERT INTO ai_drafts (chat_id, text, model, for_message, created_at) VALUES (?, ?, 'm', 1, 1)
			ON CONFLICT(chat_id) DO UPDATE SET text = excluded.text`, chat, text); err != nil {
			t.Fatal(err)
		}
	}
	feedbackCount := func() int {
		t.Helper()
		var n int
		if err := st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback`).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	insertDraft("hello friend")
	if _, err := e.send(ctx, chat, "hey", "", nil); err != nil {
		t.Fatal(err)
	}
	var drafted, sent, network string
	if err := st.DB.QueryRow(`SELECT drafted, sent, network FROM ai_feedback`).Scan(&drafted, &sent, &network); err != nil {
		t.Fatal(err)
	}
	if drafted != "hello friend" || sent != "hey" || network != "signal" {
		t.Fatalf("saved drafted=%q sent=%q network=%q", drafted, sent, network)
	}
	var left int
	if err := st.DB.QueryRow(`SELECT COUNT(*) FROM ai_drafts`).Scan(&left); err != nil {
		t.Fatal(err)
	}
	if left != 0 {
		t.Fatalf("draft row left behind: %d", left)
	}

	insertDraft("same text")
	if _, err := e.send(ctx, chat, "same text", "", nil); err != nil {
		t.Fatal(err)
	}
	if feedbackCount() != 1 {
		t.Fatal("an unchanged draft should not be stored as feedback")
	}

	insertDraft("hey there")
	if _, err := e.send(ctx, chat, "hey  there", "", nil); err != nil {
		t.Fatal(err)
	}
	if feedbackCount() != 1 {
		t.Fatal("a spacing-only change should not be stored as feedback")
	}

	insertDraft("please dismiss me")
	if _, ok, err := e.handleAI(ctx, "ai.dismiss", json.RawMessage(`{"chat_id":`+itoa(chat)+`}`)); err != nil || !ok {
		t.Fatalf("dismiss ok=%v err=%v", ok, err)
	}
	if feedbackCount() != 1 {
		t.Fatal("dismissing a draft is not an edit")
	}
}

func TestFeedbackPruneStatsAndClear(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550002", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "sam", Kind: "dm", Title: "Sam"})
	_, _ = st.DB.Exec(`UPDATE chats SET has_contacted = 1 WHERE id = ?`, chat)
	for i := 1; i <= 40; i++ {
		if _, err := st.DB.Exec(`INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, 'signal', 'old', 'older', ?)`, chat, i); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := st.DB.Exec(`INSERT INTO ai_drafts (chat_id, text, model, for_message, created_at) VALUES (?, 'brand new draft', 'm', 1, 1)`, chat); err != nil {
		t.Fatal(err)
	}
	e.recordAIFeedback(ctx, chat, "signal", "what i sent")
	var n, minAt int
	if err := st.DB.QueryRow(`SELECT COUNT(*), MIN(created_at) FROM ai_feedback`).Scan(&n, &minAt); err != nil {
		t.Fatal(err)
	}
	// Every edit is kept now (up to 5,000 per app) so a week of data can be studied.
	if n != 41 {
		t.Fatalf("kept %d feedback rows, want 41", n)
	}
	if minAt != 1 {
		t.Fatalf("oldest row was dropped, min created_at=%d", minAt)
	}
	var kept int
	if err := st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE sent = 'what i sent'`).Scan(&kept); err != nil {
		t.Fatal(err)
	}
	if kept != 1 {
		t.Fatalf("new feedback missing, count=%d", kept)
	}

	stats, ok, err := e.handleAI(ctx, "ai.feedbackStats", nil)
	if err != nil || !ok {
		t.Fatalf("stats ok=%v err=%v", ok, err)
	}
	got := stats.(map[string]any)
	if got["total"] != 41 {
		t.Fatalf("total = %v", got["total"])
	}
	by := got["by_network"].(map[string]int)
	if by["signal"] != 41 {
		t.Fatalf("by network = %v", by)
	}
	if _, ok, err := e.handleAI(ctx, "ai.clearFeedback", nil); err != nil || !ok {
		t.Fatalf("clear ok=%v err=%v", ok, err)
	}
	stats, _, err = e.handleAI(ctx, "ai.feedbackStats", nil)
	if err != nil {
		t.Fatal(err)
	}
	if stats.(map[string]any)["total"] != 0 {
		t.Fatalf("after clear: %+v", stats)
	}
}

func TestDraftNowPassesVoiceFeedbackAndTone(t *testing.T) {
	e, st := newAIEngine(t)
	var emitted bytes.Buffer
	e.ui = ipc.NewPeer(bytes.NewReader(nil), &emitted)
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "signal", "+15550003", "Signal")
	if err != nil {
		t.Fatal(err)
	}
	chat, err := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "sam", Kind: "dm", Title: "Sam"})
	if err != nil {
		t.Fatal(err)
	}
	other, err := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "other", Kind: "dm", Title: "Other"})
	if err != nil {
		t.Fatal(err)
	}
	insert := func(chatID, ts int64, fromMe bool, body string) {
		t.Helper()
		if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chatID, IsFromMe: fromMe, TS: ts, Body: body, SenderName: "Sam"}); err != nil {
			t.Fatal(err)
		}
	}
	insert(chat, 1, true, "alpha")
	insert(chat, 2, true, "beta")
	insert(chat, 3, false, "you there")
	insert(other, 4, true, "gamma")
	if _, err := st.DB.Exec(`INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, 'signal', 'too long', 'nah', 10)`, chat); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB.Exec(`INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, 'signal', 'other draft', 'other sent', 11)`, other); err != nil {
		t.Fatal(err)
	}
	if err := st.SetSecret(ctx, 0, "openrouter_key", "test-key"); err != nil {
		t.Fatal(err)
	}

	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	var got ai.Input
	var gotKey string
	runGenerate = func(_ context.Context, key string, _ []string, in ai.Input) (ai.Draft, error) {
		got, gotKey = in, key
		return ai.Draft{Text: "yo", Model: "test/model", LatencyMs: 42, FeedbackCount: len(in.Feedback), Tone: in.Tone}, nil
	}

	res, ok, err := e.handleAI(ctx, "ai.draft", json.RawMessage(`{"chat_id":`+itoa(chat)+`,"tone":"playful","current_draft":"hello there"}`))
	if err != nil || !ok {
		t.Fatalf("draft ok=%v err=%v", ok, err)
	}
	d := res.(ai.Draft)
	if d.Text != "yo" || d.LatencyMs != 42 || d.Tone != "playful" || d.FeedbackCount != 1 {
		t.Fatalf("draft = %+v", d)
	}
	if gotKey != "test-key" || got.Tone != "playful" || got.CurrentDraft != "hello there" || got.Conversation != "Sam" {
		t.Fatalf("input = %+v key=%q", got, gotKey)
	}
	if strings.Join(got.MySamples, ",") != "beta,alpha" {
		t.Fatalf("samples leaked cross-chat data: %v", got.MySamples)
	}
	if len(got.Feedback) != 1 || got.Feedback[0].Sent != "nah" {
		t.Fatalf("feedback leaked cross-chat data: %+v", got.Feedback)
	}
	var ev struct {
		Event string `json:"event"`
		Data  struct {
			LatencyMs     int64  `json:"latency_ms"`
			FeedbackCount int    `json:"feedback_count"`
			Tone          string `json:"tone"`
			Text          string `json:"text"`
		} `json:"data"`
	}
	if err := json.Unmarshal(emitted.Bytes(), &ev); err != nil {
		t.Fatalf("event %q: %v", emitted.String(), err)
	}
	if ev.Event != "ai_draft" || ev.Data.LatencyMs != 42 || ev.Data.FeedbackCount != 1 || ev.Data.Tone != "playful" || ev.Data.Text != "yo" {
		t.Fatalf("event = %+v", ev)
	}

	// A request with only the chat id still drafts.
	got = ai.Input{}
	if _, _, err := e.handleAI(ctx, "ai.draft", json.RawMessage(`{"chat_id":`+itoa(chat)+`}`)); err != nil {
		t.Fatal(err)
	}
	if got.Tone != "" || got.CurrentDraft != "" {
		t.Fatalf("optional fields leaked: %+v", got)
	}
}

func TestFeedbackStaleGuardAndLifecycleCleanup(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct1, _ := st.UpsertAccount(ctx, "signal", "+15550010", "Signal 1")
	acct2, _ := st.UpsertAccount(ctx, "signal", "+15550011", "Signal 2")
	chatA, _ := st.UpsertChat(ctx, acct1, store.ChatInfo{RemoteID: "a", Kind: "dm", Title: "A"})
	chatB, _ := st.UpsertChat(ctx, acct1, store.ChatInfo{RemoteID: "b", Kind: "dm", Title: "B"})
	chatOtherAcct, _ := st.UpsertChat(ctx, acct2, store.ChatInfo{RemoteID: "c", Kind: "dm", Title: "C"})

	msg1, _, _ := st.InsertMessage(ctx, store.Message{ChatID: chatA, IsFromMe: false, TS: 100, Body: "first", SenderName: "A"})
	_, _, _ = st.InsertMessage(ctx, store.Message{ChatID: chatA, IsFromMe: false, TS: 200, Body: "newer", SenderName: "A"})

	// Draft targeted msg1 (stale compared to msg2) must NOT be stored as feedback.
	if _, err := st.DB.Exec(`INSERT INTO ai_drafts (chat_id, text, model, for_message, created_at) VALUES (?, 'stale draft', 'm', ?, 1)`, chatA, msg1); err != nil {
		t.Fatal(err)
	}
	e.recordAIFeedback(ctx, chatA, "signal", "fresh manual reply")
	var cnt int
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE chat_id = ?`, chatA).Scan(&cnt)
	if cnt != 0 {
		t.Fatalf("stale draft feedback was saved (%d rows)", cnt)
	}

	// Updating draft to target latest incoming msg records feedback, then message.cancel cleans it.
	var latestID int64
	_ = st.DB.QueryRow(`SELECT id FROM messages WHERE chat_id = ? ORDER BY ts DESC LIMIT 1`, chatA).Scan(&latestID)
	_, _ = st.DB.Exec(`UPDATE ai_drafts SET for_message = ? WHERE chat_id = ?`, latestID, chatA)
	_, _ = st.DB.Exec(`UPDATE chats SET has_contacted = 1 WHERE id = ?`, chatA)
	res, err := e.send(ctx, chatA, "edited reply", "", nil)
	if err != nil {
		t.Fatal(err)
	}
	sentMsgID := res.(map[string]any)["message_id"].(int64)
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE chat_id = ?`, chatA).Scan(&cnt)
	if cnt != 1 {
		t.Fatalf("expected 1 feedback row after matching send, got %d", cnt)
	}
	if _, err := e.Handle("message.cancel", json.RawMessage(`{"message_id":`+itoa(sentMsgID)+`}`)); err != nil {
		t.Fatal(err)
	}
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE chat_id = ?`, chatA).Scan(&cnt)
	if cnt != 0 {
		t.Fatalf("message.cancel left %d feedback rows", cnt)
	}

	// MergeChats repoints ai_feedback and drops merged source's ai_drafts.
	_, _ = st.DB.Exec(`INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, 'signal', 'd1', 's1', 10)`, chatA)
	_, _ = st.DB.Exec(`INSERT INTO ai_drafts (chat_id, text, model, for_message, created_at) VALUES (?, 'temp', 'm', 1, 1)`, chatA)
	if err := st.MergeChats(ctx, chatA, chatB); err != nil {
		t.Fatal(err)
	}
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE chat_id = ?`, chatB).Scan(&cnt)
	if cnt != 1 {
		t.Fatalf("MergeChats did not repoint feedback to chatB (%d)", cnt)
	}
	var draftLeft int
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_drafts WHERE chat_id = ?`, chatA).Scan(&draftLeft)
	if draftLeft != 0 {
		t.Fatalf("MergeChats left old draft (%d)", draftLeft)
	}

	// DeleteAccount removes its chats' feedback while preserving other accounts'.
	_, _ = st.DB.Exec(`INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, 'signal', 'd2', 's2', 11)`, chatOtherAcct)
	if err := st.DeleteAccount(ctx, acct1); err != nil {
		t.Fatal(err)
	}
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE chat_id = ?`, chatB).Scan(&cnt)
	if cnt != 0 {
		t.Fatalf("DeleteAccount left %d feedback rows", cnt)
	}
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_feedback WHERE chat_id = ?`, chatOtherAcct).Scan(&cnt)
	if cnt != 1 {
		t.Fatalf("DeleteAccount deleted another account's feedback (%d)", cnt)
	}
}
