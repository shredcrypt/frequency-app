package engine

import (
	"context"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/store"
)

// The app asks which chats already have a draft coming, so opening one never starts a second.
func TestAIBusy(t *testing.T) {
	e, _ := newAIEngine(t)
	if got := e.aiBusy([]int64{1, 2}); len(got) != 0 {
		t.Fatalf("nothing running: %v", got)
	}
	_, _, done := e.aiStartRun(context.Background(), 1)
	e.ai.mu.Lock()
	if e.ai.timerDue == nil {
		e.ai.timerDue = map[int64]time.Time{}
	}
	e.ai.timerDue[2] = time.Now().Add(time.Second) // their message just came in; the draft starts soon
	e.ai.timerDue[3] = time.Now().Add(-time.Minute)
	e.ai.mu.Unlock()
	if got := e.aiBusy([]int64{1, 2, 3}); len(got) != 2 || got[0] != 1 || got[1] != 2 {
		t.Fatalf("busy = %v, want [1 2]", got)
	}
	done()
	if got := e.aiBusy([]int64{1}); len(got) != 0 {
		t.Fatalf("finished run still busy: %v", got)
	}
}

// They edit the message a draft answers: the moment changed, as much as by a new message.
func TestEditIsANewMoment(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+1edit", "Me")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "edit-chat", Kind: "dm", Title: "Sam"})
	id, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: 1000, Kind: "text", Body: "8pm works", RemoteID: "r1"})
	if err != nil {
		t.Fatal(err)
	}
	n, ed, err := e.aiNewestMessage(ctx, chat)
	if err != nil || n != id || ed != 0 {
		t.Fatalf("newest %d edited %d err %v", n, ed, err)
	}
	if _, err := st.DB.Exec(`UPDATE messages SET body = 'cant make it', edited_ts = 5000 WHERE id = ?`, id); err != nil {
		t.Fatal(err)
	}
	if n, ed, _ = e.aiNewestMessage(ctx, chat); n != id || ed != 500000 {
		t.Fatalf("after an edit: newest %d mark %d", n, ed)
	}
	// They unsend an earlier one: the newest is the same, what there is to answer isn't.
	last, _, _ := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: 2000, Kind: "text", Body: "lol", RemoteID: "r2"})
	_, before, _ := e.aiNewestMessage(ctx, chat)
	if _, err := st.DB.Exec(`UPDATE messages SET deleted = 1, body = '' WHERE id = ?`, id); err != nil {
		t.Fatal(err)
	}
	if n, ed, _ = e.aiNewestMessage(ctx, chat); n != last || ed == before {
		t.Fatalf("after an unsend: newest %d mark %d (before %d)", n, ed, before)
	}
}

// A muted chat gets no draft by itself: the free requests go to the chats you answer.
func TestMutedChatsAreNotDraftedByThemselves(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	_ = st.SetSecret(ctx, 0, "openrouter_key", "k")
	e.ai.hasKey.Store(true)
	acct, _ := st.UpsertAccount(ctx, "signal", "+1mute", "Me")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "mute-chat", Kind: "dm", Title: "Group"})
	_, _ = st.DB.Exec(`UPDATE chats SET muted_until = -1 WHERE id = ?`, chat)
	e.onIncoming(acct, chat, 1)
	if got := e.aiBusy([]int64{chat}); len(got) != 0 {
		t.Fatal("a muted chat was drafted by itself")
	}
	// The app asking "new messages" in the engine's place is refused too, quietly (no failure, so it
	// doesn't ask again); asking yourself ("opened", New draft) still writes one.
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: time.Now().UnixMilli(), Body: "hi", SenderName: "G"}); err != nil {
		t.Fatal(err)
	}
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	calls := 0
	runGenerate = func(context.Context, string, []string, ai.Input) (ai.Draft, error) {
		calls++
		return ai.Draft{Text: "hey", Model: "m"}, nil
	}
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m"]}`)
	e.aiInvalidate()
	res, _, err := e.handleAI(ctx, "ai.draft", []byte(`{"chat_id":`+itoa(chat)+`,"trigger":"new_messages"}`))
	if err != nil || calls != 0 {
		t.Fatalf("a muted chat was drafted for new messages: %v calls=%d", err, calls)
	}
	if m, _ := res.(map[string]any); m["blocked"] != true {
		t.Fatalf("not said to be blocked: %v", res)
	}
	if _, _, err := e.handleAI(ctx, "ai.draft", []byte(`{"chat_id":`+itoa(chat)+`,"trigger":"opened"}`)); err != nil || calls != 1 {
		t.Fatalf("opening a muted chat wrote no draft: %v calls=%d", err, calls)
	}
	_, _ = st.DB.Exec(`UPDATE chats SET muted_until = 0, archived = 1 WHERE id = ?`, chat)
	e.onIncoming(acct, chat, 1)
	if got := e.aiBusy([]int64{chat}); len(got) != 0 {
		t.Fatal("an archived chat was drafted by itself")
	}
	_, _ = st.DB.Exec(`UPDATE chats SET archived = 0 WHERE id = ?`, chat)
	e.onIncoming(acct, chat, 1)
	if got := e.aiBusy([]int64{chat}); len(got) != 1 {
		t.Fatal("an ordinary chat wasn't")
	}
	e.ai.mu.Lock()
	for _, tm := range e.ai.timers {
		tm.Stop()
	}
	e.ai.mu.Unlock()
}

// Settings refuse a model that could cost money, and keep what was saved.
func TestSettingsRefusePaidModels(t *testing.T) {
	e, _ := newAIEngine(t)
	ctx := context.Background()
	if _, _, err := e.handleAI(ctx, "ai.setConfig", []byte(`{"enabled":true,"models":["openai/gpt-5"]}`)); err == nil {
		t.Fatal("a paid model was saved")
	}
	for _, m := range e.aiConfig(ctx).Models {
		if !ai.IsFreeModel(m) {
			t.Fatalf("kept %q", m)
		}
	}
}
