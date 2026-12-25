package engine

import (
	"context"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/store"
)

func TestAIProfileMeasuresMyVoiceAndRejectedDrafts(t *testing.T) {
	e, st := newAIEngine(t)
	seedTestContacts(t, e)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550010", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "cr", Kind: "dm", Title: "Oliver"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"]}`)
	e.aiInvalidate()
	base := time.Now().Add(-3 * time.Hour).UnixMilli()
	for i := 0; i < 20; i++ {
		body := "oh nice one"
		if i%5 == 0 {
			body = "lmao yes 😂"
		}
		if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: base + int64(i)*2000, Body: body, SenderName: "Me"}); err != nil {
			t.Fatal(err)
		}
		if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: false, TS: base + int64(i)*2000 + 1000, Body: "what about you", SenderName: "Oliver"}); err != nil {
			t.Fatal(err)
		}
	}
	_, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_events (kind, chat_id, status, draft_text, created_at, source, ui_json)
		VALUES ('draft', ?, 'dismissed', 'omg that sounds so amazing tell me all about it right now', ?, 'live', '[{"e":"dismissed","at":1}]')`, chat, time.Now().UnixMilli())
	if err != nil {
		t.Fatal(err)
	}
	var got ai.Input
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		got = in
		return ai.Draft{Text: "ok", Model: "m/one"}, nil
	}
	if _, err := e.draftNow(ctx, chat, true, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	p := got.Profile
	if p == nil || p.Samples != 20 || p.MedianWords != 3 || p.MaxWords > 4 {
		t.Fatalf("voice numbers wrong: %+v", p)
	}
	if p.EmojiRate < 0.19 || p.EmojiRate > 0.21 {
		t.Fatalf("emoji rate %v", p.EmojiRate)
	}
	if len(p.Rejected) != 1 || !strings.Contains(p.Rejected[0], "amazing") {
		t.Fatalf("rejected draft not carried: %+v", p.Rejected)
	}
	if p.Place != "Texas" || p.TheirNow == "" || p.PersonaNow == "" {
		t.Fatalf("Oliver's place/time missing (title 'Oliver' must match Oliver Brooks): %+v", p)
	}
	var n int
	_ = e.store.DB.QueryRow(`SELECT COUNT(*) FROM ai_profiles WHERE chat_id = ?`, chat).Scan(&n)
	if n != 1 {
		t.Fatal("profile not saved")
	}
}

func TestAIRankModelsPrefersWhatGotUsed(t *testing.T) {
	e, _ := newAIEngine(t)
	ctx := context.Background()
	add := func(model, status string, n int) {
		for i := 0; i < n; i++ {
			if _, err := e.store.DB.ExecContext(ctx, `INSERT INTO ai_events (kind, chat_id, status, model, created_at, source) VALUES ('draft', 1, ?, ?, 1, 'live')`, status, model); err != nil {
				t.Fatal(err)
			}
		}
	}
	add("a", "replaced", 20)
	add("b", "replaced", 14)
	add("b", "sent_as_is", 6)
	add("c", "sent_as_is", 3) // too few drafts to judge
	got := e.aiRankModels(ctx, []string{"a", "c", "b"})
	// c is too new to judge: it ranks level with the best (b) and keeps its place before it.
	if strings.Join(got, ",") != "c,b,a" {
		t.Fatalf("got %v", got)
	}
	// A new model listed first stays first, ahead of models with a record.
	if got := e.aiRankModels(ctx, []string{"new", "a", "b"}); strings.Join(got, ",") != "new,b,a" {
		t.Fatalf("new model: got %v", got)
	}
}
