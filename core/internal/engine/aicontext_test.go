package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/store"
)

// The draft reads the whole current conversation, not a fixed number of messages: a chat that
// opened with greetings 90 messages ago still shows those greetings to the models.
func TestDraftReadsTheWholeCurrentConversation(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550031", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "marcus", Kind: "dm", Title: "Alex"})
	if err := st.SetSecret(ctx, 0, "openrouter_key", "test-key"); err != nil {
		t.Fatal(err)
	}
	if err := st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"],"context":30}`); err != nil {
		t.Fatal(err)
	}
	e.aiInvalidate()
	insert := func(at time.Time, fromMe bool, body string) {
		t.Helper()
		if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: fromMe, TS: at.UnixMilli(), Body: body, SenderName: "Alex"}); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Now()
	old := now.Add(-72 * time.Hour)
	for i := range 40 {
		insert(old.Add(time.Duration(i)*time.Minute), i%2 == 0, "old talk "+itoa(int64(i)))
	}
	start := now.Add(-3 * time.Hour)
	insert(start, false, "gm friend")
	insert(start.Add(time.Minute), true, "morning you")
	for i := range 88 {
		insert(start.Add(time.Duration(2+i*2)*time.Minute), i%2 == 1, "today "+itoa(int64(i)))
	}
	insert(now.Add(-time.Minute), false, "the hamster is just fine")

	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	var got ai.Input
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		got = in
		return ai.Draft{Text: "glad to hear it", Model: "m/one", Check: &ai.Check{Ran: true, Fits: true, Model: "c/one"}}, nil
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	var joined strings.Builder
	for _, m := range got.History {
		joined.WriteString(m.Text + "\n")
	}
	h := joined.String()
	if !strings.Contains(h, "gm friend") || !strings.Contains(h, "morning you") {
		t.Fatalf("the conversation's opening is missing (%d messages read)", len(got.History))
	}
	if !strings.Contains(h, "the hamster is just fine") {
		t.Fatal("the newest message is missing")
	}
	if strings.Contains(h, "old talk") {
		t.Fatalf("a conversation from three days ago was pulled in although today's is long enough (%d messages)", len(got.History))
	}
	if len(got.History) != 91 {
		t.Fatalf("read %d messages, want the 91 of today's conversation", len(got.History))
	}
	// The check's outcome is kept with the draft.
	var check string
	if err := st.DB.QueryRow(`SELECT check_json FROM ai_events WHERE chat_id = ? AND kind = 'draft' ORDER BY id DESC LIMIT 1`, chat).Scan(&check); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(check, `"c/one"`) || !strings.Contains(check, `"fits":true`) {
		t.Fatalf("check_json = %s", check)
	}
}

// A short new conversation still gets at least the configured number of messages, so the models
// know what came before; but never an unbounded history.
func TestDraftContextFloorAndCap(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550032", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "ana", Kind: "dm", Title: "Ana"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"],"context":30}`)
	e.aiInvalidate()
	insert := func(at time.Time, fromMe bool, body string) {
		t.Helper()
		if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: fromMe, TS: at.UnixMilli(), Body: body, SenderName: "Ana"}); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Now()
	for i := range 60 {
		insert(now.Add(-10*24*time.Hour).Add(time.Duration(i)*time.Minute), i%2 == 0, "last week "+itoa(int64(i)))
	}
	insert(now.Add(-2*time.Minute), false, "hey stranger")
	insert(now.Add(-time.Minute), false, "finally settled in")

	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	var got ai.Input
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		got = in
		return ai.Draft{Text: "yay", Model: "m/one"}, nil
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	if len(got.History) != 30 {
		t.Fatalf("read %d messages, want the configured floor of 30", len(got.History))
	}
	if got.History[len(got.History)-1].Text != "finally settled in" {
		t.Fatalf("history out of order: last = %q", got.History[len(got.History)-1].Text)
	}

	// A marathon conversation is capped.
	for i := range 400 {
		insert(now.Add(time.Duration(i)*time.Second), i%2 == 0, "marathon "+itoa(int64(i)))
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	if len(got.History) != aiContextCap {
		t.Fatalf("read %d messages, want the cap of %d", len(got.History), aiContextCap)
	}
}

// A slow draft for an earlier message must never land on top of a newer one, and a draft written
// while the chat moved on (they wrote again, or I replied) is neither saved nor shown, whether it
// succeeded or failed.
func TestSlowDraftForAnEarlierMomentIsDropped(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550032", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "emma", Kind: "dm", Title: "Emma"})
	if err := st.SetSecret(ctx, 0, "openrouter_key", "test-key"); err != nil {
		t.Fatal(err)
	}
	if err := st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"],"context":30}`); err != nil {
		t.Fatal(err)
	}
	e.aiInvalidate()
	now := time.Now()
	insert := func(at time.Time, fromMe bool, body string) {
		t.Helper()
		if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: fromMe, TS: at.UnixMilli(), Body: body, SenderName: "Emma"}); err != nil {
			t.Fatal(err)
		}
	}
	saved := func() string {
		var s string
		_ = st.DB.QueryRow(`SELECT text FROM ai_drafts WHERE chat_id = ?`, chat).Scan(&s)
		return s
	}
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	release := make(chan struct{})
	started := make(chan struct{}, 4)
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		last := in.History[len(in.History)-1].Text
		started <- struct{}{}
		if last == "coffee saturday?" {
			<-release // slow, and deaf to being stopped, like a model call already on the wire
			return ai.Draft{Text: "yes! what time", Model: "m/one"}, nil
		}
		return ai.Draft{Text: "haha ok 10 then", Model: "m/one"}, nil
	}

	insert(now.Add(-2*time.Minute), false, "coffee saturday?")
	first := make(chan error, 1)
	go func() { _, err := e.draftNow(ctx, chat, false, "", "", "auto"); first <- err }()
	<-started
	insert(now.Add(-time.Minute), false, "actually make it 10am")
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	<-started
	close(release)
	if err := <-first; !errors.Is(err, errAIDraftReplaced) {
		t.Fatalf("the slow, older draft returned %v, want it dropped as replaced", err)
	}
	if got := saved(); got != "haha ok 10 then" {
		t.Fatalf("saved draft = %q, want the one for the newest message", got)
	}

	// I replied myself while a draft was being written: no newer draft runs, and the old one,
	// success or failure, must not appear.
	for _, fail := range []bool{false, true} {
		hold := make(chan struct{})
		runGenerate = func(context.Context, string, []string, ai.Input) (ai.Draft, error) {
			started <- struct{}{}
			<-hold
			if fail {
				return ai.Draft{}, errors.New("no draft fits this moment: x")
			}
			return ai.Draft{Text: "late answer", Model: "m/one"}, nil
		}
		if _, err := st.DB.Exec(`DELETE FROM ai_drafts WHERE chat_id = ?`, chat); err != nil {
			t.Fatal(err)
		}
		at := time.Now().Add(time.Minute) // after every earlier message, my last reply included
		if fail {
			at = at.Add(time.Minute)
		}
		insert(at, false, "you there?")
		done := make(chan error, 1)
		go func() { _, err := e.draftNow(ctx, chat, false, "", "", "auto"); done <- err }()
		<-started
		insert(at.Add(time.Second), true, "yep here")
		close(hold)
		if err := <-done; !errors.Is(err, errAIDraftMovedOn) {
			t.Fatalf("fail=%v: err = %v, want the chat-moved-on drop", fail, err)
		}
		if got := saved(); got != "" {
			t.Fatalf("fail=%v: a draft for a passed moment was saved: %q", fail, got)
		}
	}
}

// Every draft says whether a checker judged it; one no checker judged says "not checked" and why,
// and that mark is saved with the draft so it survives reopening the chat.
func TestDraftCheckMarkIsShownAndSaved(t *testing.T) {
	for _, c := range []struct {
		d       ai.Draft
		checked bool
		problem string
	}{
		{ai.Draft{}, false, "not checked"},
		{ai.Draft{Check: &ai.Check{Ran: true, Fits: true}}, true, ""},
		{ai.Draft{Check: &ai.Check{Ran: true, Problem: "redoes the opener"}}, false, "redoes the opener"},
		{ai.Draft{Check: &ai.Check{Skipped: "the check ran out of time"}}, false, "not checked: the check ran out of time"},
	} {
		if ok, p := aiCheckMark(c.d); ok != c.checked || p != c.problem {
			t.Errorf("mark(%+v) = %v %q, want %v %q", c.d.Check, ok, p, c.checked, c.problem)
		}
	}

	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550033", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "lee", Kind: "dm", Title: "Lee"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"]}`)
	e.aiInvalidate()
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: time.Now().UnixMilli(), Body: "you up?", SenderName: "Lee"}); err != nil {
		t.Fatal(err)
	}
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	runGenerate = func(context.Context, string, []string, ai.Input) (ai.Draft, error) {
		return ai.Draft{Text: "yeah lol", Model: "m/one", Check: &ai.Check{Skipped: "c/one: HTTP 429"}, Options: []ai.Option{
			{Text: "yeah lol", Score: 9}, {Text: "barely haha", Score: 1, Fits: true}, {Text: "good morning!", Score: 8, Unfit: true},
		}}, nil
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	var checked bool
	var problem, opts string
	if err := st.DB.QueryRow(`SELECT checked, check_problem, options_json FROM ai_drafts WHERE chat_id = ?`, chat).Scan(&checked, &problem, &opts); err != nil {
		t.Fatal(err)
	}
	if checked || problem != "not checked: c/one: HTTP 429" {
		t.Fatalf("saved mark = %v %q", checked, problem)
	}
	// A draft the checker judged to fit is offered however the old scoring rated it; a thrown-out one never.
	if !strings.Contains(opts, "barely haha") || strings.Contains(opts, "good morning!") {
		t.Fatalf("alternatives = %s", opts)
	}
}

// I replied (from my phone, before the short wait ended): the draft that was about to start for
// their message spends nothing and saves nothing. A draft I ask for myself still runs.
func TestNoAutomaticDraftAfterIReplied(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550034", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "kai", Kind: "dm", Title: "Kai"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"]}`)
	e.aiInvalidate()
	now := time.Now()
	_, _, _ = st.InsertMessage(ctx, store.Message{ChatID: chat, TS: now.Add(-2 * time.Second).UnixMilli(), Body: "dinner at 8?", SenderName: "Kai"})
	_, _, _ = st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: now.Add(-time.Second).UnixMilli(), Body: "yes!!"})
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	calls := 0
	runGenerate = func(context.Context, string, []string, ai.Input) (ai.Draft, error) {
		calls++
		return ai.Draft{Text: "late draft", Model: "m/one"}, nil
	}
	for _, trigger := range []string{"auto", "new_messages"} {
		if _, err := e.draftNow(ctx, chat, false, "", "", trigger); !errors.Is(err, errAIDraftMovedOn) {
			t.Fatalf("%s: err = %v", trigger, err)
		}
	}
	var n int
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_drafts WHERE chat_id = ?`, chat).Scan(&n)
	if calls != 0 || n != 0 {
		t.Fatalf("models asked %d times, %d drafts saved", calls, n)
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "regenerate"); err != nil || calls != 1 {
		t.Fatalf("a draft I asked for: err = %v calls = %d", err, calls)
	}
	var based int64
	_ = st.DB.QueryRow(`SELECT based_on FROM ai_drafts WHERE chat_id = ?`, chat).Scan(&based)
	if based == 0 {
		t.Fatal("the draft doesn't say which newest message it was written against")
	}
}

// A reply of mine that didn't go out answers nothing: the draft is written as if it was never
// there, and its question still waits for an answer.
func TestFailedReplyAnswersNothing(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+1failed", "Me")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "nina", Kind: "dm", Title: "Nina"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"]}`)
	e.aiInvalidate()
	now := time.Now()
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, TS: now.Add(-2 * time.Minute).UnixMilli(), Body: "are you free friday?", SenderName: "Nina"}); err != nil {
		t.Fatal(err)
	}
	failed, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: now.Add(-time.Minute).UnixMilli(), Body: "yes! what time"})
	if err != nil {
		t.Fatal(err)
	}
	_ = st.SetMessageStatus(ctx, failed, "failed", "", "Signal is not connected", 0)
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	var got ai.Input
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		got = in
		return ai.Draft{Text: "yes! what time", Model: "m/one"}, nil
	}
	if _, err := e.draftNow(ctx, chat, false, "", "", "auto"); err != nil {
		t.Fatalf("no draft although my reply never went out: %v", err)
	}
	for _, m := range got.History {
		if m.FromMe {
			t.Fatalf("the reply that didn't go out was read as said: %+v", got.History)
		}
	}
	if id, _, _ := e.aiNewestMessage(ctx, chat); id == failed {
		t.Fatal("the failed reply counts as the newest message")
	}
}

func TestEngineMarksHistoryTrimmedWhenOlderRowsExist(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+1trim", "Me")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "trim@test", Kind: "dm", Title: "Sam"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	oldRun := runGenerate
	var got ai.Input
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		got = in
		return ai.Draft{Text: "ok", Model: "fake"}, nil
	}
	t.Cleanup(func() { runGenerate = oldRun })

	base := time.Now().Add(-48 * time.Hour)
	for i := 0; i < 60; i++ {
		if _, _, err := st.InsertMessage(ctx, store.Message{
			ChatID: chat, IsFromMe: i%2 == 0, SenderName: "Sam",
			Body: fmt.Sprintf("old %d", i), Kind: "text", TS: base.Add(time.Duration(i) * time.Minute).UnixMilli(),
		}); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Now()
	if _, _, err := st.InsertMessage(ctx, store.Message{
		ChatID: chat, IsFromMe: true, SenderName: "Me",
		Body: "starting fresh", Kind: "text", TS: now.Add(-2 * time.Minute).UnixMilli(),
	}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.InsertMessage(ctx, store.Message{
		ChatID: chat, IsFromMe: false, SenderName: "Sam",
		Body: "hey what's up", Kind: "text", TS: now.Add(-1 * time.Minute).UnixMilli(),
	}); err != nil {
		t.Fatal(err)
	}
	cfg := e.aiConfig(ctx)
	cfg.Context = 2
	b, _ := json.Marshal(cfg)
	_ = st.SetSetting(ctx, "ai.config", string(b))
	e.aiInvalidate()

	if _, err := e.draftNow(ctx, chat, false, "", "", "manual"); err != nil {
		t.Fatal(err)
	}
	if !got.HistoryTrimmed {
		t.Fatalf("expected HistoryTrimmed=true when older rows exist outside the window (got %d messages)", len(got.History))
	}
}

func TestEngineBurstDebounceExtendsForRapidMessages(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+1burst", "Me")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "burst@test", Kind: "dm", Title: "Sam"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "fake-key")
	_ = st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"]}`)
	e.aiInvalidate()
	e.ai.hasKey.Store(true)
	oldGen := runGenerate
	runGenerate = func(_ context.Context, _ string, _ []string, _ ai.Input) (ai.Draft, error) {
		return ai.Draft{Text: "ok", Model: "fake"}, nil
	}
	t.Cleanup(func() { runGenerate = oldGen })

	// First isolated message uses the fast 650ms debounce.
	t0 := time.Now()
	e.onIncoming(acct, chat, 1)
	e.ai.mu.Lock()
	due1 := e.ai.timerDue[chat]
	e.ai.mu.Unlock()
	if d := due1.Sub(t0); d > 1200*time.Millisecond {
		t.Fatalf("first message should use fast debounce, got %v", d)
	}
	// Rapid second message extends the debounce to aiBurstDebounce.
	t1 := time.Now()
	e.onIncoming(acct, chat, 2)
	e.ai.mu.Lock()
	due2 := e.ai.timerDue[chat]
	if tm := e.ai.timers[chat]; tm != nil {
		tm.Stop()
	}
	e.ai.mu.Unlock()
	if d := due2.Sub(t1); d < 2*time.Second {
		t.Fatalf("rapid burst message should extend debounce (>= 2s), got %v", d)
	}
}
