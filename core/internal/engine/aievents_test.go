package engine

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ai"
	"frequency/core/internal/store"
)

func TestAIRecordKeepsEveryDraftAndOutcome(t *testing.T) {
	e, st := newAIEngine(t)
	seedTestContacts(t, e)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550009", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "rh", Kind: "dm", Title: "Robert Hartley"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	if err := st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one","m/two"],"style":"short and warm","no_periods":true}`); err != nil {
		t.Fatal(err)
	}
	e.aiInvalidate()

	base := time.Now().Add(-time.Hour).UnixMilli()
	insert := func(ts int64, fromMe bool, body string) int64 {
		t.Helper()
		id, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: fromMe, TS: ts, Body: body, SenderName: "Robert"})
		if err != nil {
			t.Fatal(err)
		}
		return id
	}
	insert(base, true, "hey")
	insert(base+1000, false, "hi")
	insert(base+2000, false, "brb hopping on fanvue")

	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	reply := "take your time babe"
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		return ai.Draft{Text: reply, Model: "m/one", LatencyMs: 900}, nil
	}

	// 1. A draft is kept with the messages it answered, the model, the style and the times.
	if _, err := e.draftNow(ctx, chat, true, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	var status, model, style, incoming, theirTZ, persona, theirLocal, trigger string
	var noPeriods bool
	if err := st.DB.QueryRow(`SELECT status, model, style, no_periods, incoming_json, their_tz, persona_tz, created_their_local, trigger
		FROM ai_events WHERE chat_id = ? AND kind = 'draft'`, chat).Scan(&status, &model, &style, &noPeriods, &incoming, &theirTZ, &persona, &theirLocal, &trigger); err != nil {
		t.Fatal(err)
	}
	if status != "ready" || model != "m/one" || style != "short and warm" || !noPeriods || trigger != "auto" {
		t.Fatalf("row = %s %s %q %v %s", status, model, style, noPeriods, trigger)
	}
	var burst []map[string]any
	_ = json.Unmarshal([]byte(incoming), &burst)
	if len(burst) != 2 || burst[1]["text"] != "brb hopping on fanvue" {
		t.Fatalf("incoming burst = %s", incoming)
	}
	if theirTZ != "America/Denver" || persona != "America/Toronto" || theirLocal == "" {
		t.Fatalf("zones = %q %q %q", theirTZ, persona, theirLocal)
	}

	// 2. Sent exactly as written.
	ctxSent := withSendSource(ctx, "overlay", false)
	if _, err := e.send(ctxSent, chat, reply, "", nil); err != nil {
		t.Fatal(err)
	}
	if got := lastStatus(t, st, chat); got != "sent_as_is" {
		t.Fatalf("as-is send recorded as %q", got)
	}
	var surface, sentTheirs string
	_ = st.DB.QueryRow(`SELECT sent_surface, sent_their_local FROM ai_events WHERE chat_id = ? AND status = 'sent_as_is'`, chat).Scan(&surface, &sentTheirs)
	if surface != "overlay" || sentTheirs == "" {
		t.Fatalf("surface=%q their time=%q", surface, sentTheirs)
	}

	// 3. Edited before sending.
	insert(time.Now().UnixMilli(), false, "back, tipped you")
	reply = "omg thank you so much love"
	if _, err := e.draftNow(ctx, chat, true, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	if _, err := e.send(withSendSource(ctx, "overlay", true), chat, "omg thank you so much love 🥹", "", nil); err != nil {
		t.Fatal(err)
	}
	if got := lastStatus(t, st, chat); got != "edited" {
		t.Fatalf("edited send recorded as %q", got)
	}

	// 4. A newer draft replaces an unused one; then your own words replace the draft.
	time.Sleep(5 * time.Millisecond)
	insert(time.Now().UnixMilli(), false, "what are you up to")
	reply = "just relaxing, you?"
	_, _ = e.draftNow(ctx, chat, true, "", "", "auto")
	reply = "chilling at home tonight"
	_, _ = e.draftNow(ctx, chat, false, "playful", "just relaxing, you?", "tone")
	var superseded int
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_events WHERE chat_id = ? AND status = 'superseded'`, chat).Scan(&superseded)
	if superseded != 1 {
		t.Fatalf("superseded = %d, want 1", superseded)
	}
	if _, err := e.send(ctx, chat, "making dinner rn", "", nil); err != nil {
		t.Fatal(err)
	}
	if got := lastStatus(t, st, chat); got != "replaced" {
		t.Fatalf("own words recorded as %q", got)
	}

	// 5. With no draft waiting, a send is still kept, with what it answered.
	if _, err := e.send(ctx, chat, "also miss you", "", nil); err != nil {
		t.Fatal(err)
	}
	var manual int
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_events WHERE chat_id = ? AND kind = 'manual' AND status = 'sent_without_ai' AND for_message_text = 'what are you up to'`, chat).Scan(&manual)
	if manual != 1 {
		t.Fatalf("manual send rows = %d", manual)
	}

	// 6. A reply sent from the phone (arrives as your own message) closes the open draft.
	insert(time.Now().UnixMilli()+10, false, "night!")
	reply = "goodnight love"
	_, _ = e.draftNow(ctx, chat, true, "", "", "auto")
	if err := e.aiRecordUI(ctx, chat, "shown", "on screen"); err != nil {
		t.Fatal(err)
	}
	insert(time.Now().UnixMilli()+20, true, "goodnight love")
	e.aiSweep(ctx, chat)
	var phoneSurface, ui string
	_ = st.DB.QueryRow(`SELECT sent_surface, ui_json FROM ai_events WHERE chat_id = ? AND kind = 'draft' ORDER BY id DESC LIMIT 1`, chat).Scan(&phoneSurface, &ui)
	if got := lastStatus(t, st, chat); got != "sent_as_is" || phoneSurface != "other_device" {
		t.Fatalf("phone reply recorded as %q via %q", got, phoneSurface)
	}
	if !strings.Contains(ui, `"e":"shown"`) {
		t.Fatalf("ui steps = %s", ui)
	}

	stats, err := e.aiRecordStats(ctx)
	if err != nil || stats["total"].(int) < 6 {
		t.Fatalf("stats = %v err=%v", stats, err)
	}
}

func lastStatus(t *testing.T, st *store.Store, chat int64) string {
	t.Helper()
	var s string
	if err := st.DB.QueryRow(`SELECT status FROM ai_events WHERE chat_id = ? AND kind = 'draft' ORDER BY id DESC LIMIT 1`, chat).Scan(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

// Made-up people, saved the way ai.setContact saves them.
var testContacts = []aiContact{
	{Key: "robert hartley", Display: "Robert Hartley", HomeTZ: "America/Denver", HomePlace: "Denver"},
	{Key: "oliver brooks", Display: "Oliver Brooks", HomeTZ: "America/Chicago", HomePlace: "Texas"},
	{Key: "thomas greene", Display: "Thomas Greene", HomeTZ: "Europe/Dublin", HomePlace: "Ireland"},
	{Key: "dan", Display: "Dan", HomeTZ: "America/New_York", HomePlace: "Ohio"},
}

func seedTestContacts(t *testing.T, e *Engine) {
	t.Helper()
	ctx := context.Background()
	if err := e.store.SetSetting(ctx, "ai.persona", `{"place":"Toronto","tz":"America/Toronto"}`); err != nil {
		t.Fatal(err)
	}
	// As the app does when the setting changes: a background read may have cached the empty one already.
	e.aiInvalidatePersona()
	for _, c := range testContacts {
		b, _ := json.Marshal(c)
		if _, _, err := e.handleAI(ctx, "ai.setContact", b); err != nil {
			t.Fatal(err)
		}
	}
}

func TestAIStartsWithNobodySaved(t *testing.T) {
	e, st := newAIEngine(t)
	var n int
	if err := st.DB.QueryRow(`SELECT COUNT(*) FROM ai_contacts`).Scan(&n); err != nil || n != 0 {
		t.Fatalf("a new library has %d saved people, want 0 (err %v)", n, err)
	}
	if p := e.aiPersona(context.Background()); p != (aiPersona{}) {
		t.Fatalf("a new library has a persona: %+v", p)
	}
}

func TestAIContactMatchAndClassify(t *testing.T) {
	all := testContacts
	if c, ok := matchAIContact("Dan", all); !ok || c.HomeTZ != "America/New_York" {
		t.Fatalf("Dan → %+v %v", c, ok)
	}
	if _, ok := matchAIContact("Daniel Parker", all); ok {
		t.Fatal("Daniel must not match Dan")
	}
	if c, ok := matchAIContact("thomas  greene 🍀", all); !ok || c.HomeTZ != "Europe/Dublin" {
		t.Fatalf("Thomas → %+v %v", c, ok)
	}
	if c, ok := matchAIContact("Oliver Brooks", all); !ok || c.HomePlace != "Texas" {
		t.Fatalf("Oliver → %+v", c)
	}
	if s, _ := classifyAISend("hey you", "hey  you"); s != "sent_as_is" {
		t.Fatalf("spacing-only change = %s", s)
	}
	if s, _ := classifyAISend("thank you so much love", "thank you so much love!!"); s != "edited" {
		t.Fatalf("small edit = %s", s)
	}
	if s, _ := classifyAISend("thank you so much love", "k"); s != "replaced" {
		t.Fatalf("own words = %s", s)
	}
	// Offsets come from the Mac's own time-zone data never hard-coded.
	if got := localStamp(time.Date(2026, 12, 10, 14, 0, 0, 0, time.UTC), "Europe/Dublin"); !strings.Contains(got, "14:00") {
		t.Fatalf("dublin stamp = %s", got)
	}
	if got := localStamp(time.Date(2026, 12, 10, 14, 0, 0, 0, time.UTC), "America/Toronto"); !strings.Contains(got, "09:00") {
		t.Fatalf("toronto stamp = %s", got)
	}
}

func TestAIRecordBackfillsEarlierEditsOnce(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550010", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "cs", Kind: "dm", Title: "Oliver Brooks"})
	_, _ = st.DB.Exec(`DELETE FROM settings WHERE key = 'ai.record.backfill.v1'`)
	_, _ = st.DB.Exec(`INSERT INTO ai_feedback (chat_id, network, drafted, sent, created_at) VALUES (?, 'signal', 'a', 'b', 5)`, chat)
	e.aiBackfill(ctx)
	e.aiBackfill(ctx)
	var n int
	_ = st.DB.QueryRow(`SELECT COUNT(*) FROM ai_events WHERE source = 'backfill_feedback'`).Scan(&n)
	if n != 1 {
		t.Fatalf("backfilled %d rows, want 1", n)
	}
}

func TestAIRecordPopupRejectReopenAndEcho(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "signal", "+15550011", "Signal")
	chat, _ := st.UpsertChat(ctx, acct, store.ChatInfo{RemoteID: "sam2", Kind: "dm", Title: "Sam"})
	_ = st.SetSecret(ctx, 0, "openrouter_key", "test-key")
	if err := st.SetSetting(ctx, "ai.config", `{"enabled":true,"networks":["signal"],"models":["m/one"]}`); err != nil {
		t.Fatal(err)
	}
	e.aiInvalidate()
	base := time.Now().Add(-time.Hour).UnixMilli()
	_, _, _ = st.InsertMessage(ctx, store.Message{ChatID: chat, IsFromMe: true, TS: base, Body: "bought way too many peaches"})
	_, _, _ = st.InsertMessage(ctx, store.Message{ChatID: chat, TS: base + 1000, Body: "lol nice"})
	orig := runGenerate
	t.Cleanup(func() { runGenerate = orig })
	runGenerate = func(_ context.Context, _ string, _ []string, in ai.Input) (ai.Draft, error) {
		return ai.Draft{Text: "what are you up to later", Model: "m/one", Echo: "way too many peaches", EchoRetried: true}, nil
	}
	if _, err := e.draftNow(ctx, chat, true, "", "", "auto"); err != nil {
		t.Fatal(err)
	}
	var echo string
	_ = st.DB.QueryRow(`SELECT echo FROM ai_events WHERE chat_id = ? AND kind = 'draft'`, chat).Scan(&echo)
	if echo != "retried: way too many peaches" {
		t.Fatalf("echo = %q", echo)
	}
	event := func(name, detail string) {
		t.Helper()
		b, _ := json.Marshal(map[string]any{"chat_id": chat, "event": name, "detail": detail})
		if _, _, err := e.handleAI(ctx, "ai.event", b); err != nil {
			t.Fatal(err)
		}
	}
	event("cleared_draft", "popup: what are you up to later")
	event("dismissed", "popup_x")
	if got := lastStatus(t, st, chat); got != "dismissed" {
		t.Fatalf("✕ on the pop-up recorded as %q", got)
	}
	event("reopened", "")
	if got := lastStatus(t, st, chat); got != "ready" {
		t.Fatalf("reopened pop-up recorded as %q", got)
	}
	var ui string
	_ = st.DB.QueryRow(`SELECT ui_json FROM ai_events WHERE chat_id = ? AND kind = 'draft'`, chat).Scan(&ui)
	if !strings.Contains(ui, `"e":"cleared_draft"`) || !strings.Contains(ui, `"d":"popup_x"`) {
		t.Fatalf("steps = %s", ui)
	}
}

func TestMatchAIContactHandlesShortNamesAndHandles(t *testing.T) {
	all := []aiContact{{Key: "robert hartley"}, {Key: "oliver brooks"}, {Key: "thomas greene"}, {Key: "dan"}}
	for title, want := range map[string]string{
		"Oliver": "oliver brooks", "thomasgreene12 Greene": "thomas greene", "roberthartley34": "robert hartley",
		"Dan": "dan", "Dan R": "dan", "Robert Hartley": "robert hartley",
	} {
		c, ok := matchAIContact(title, all)
		if !ok || c.Key != want {
			t.Errorf("%q → %q ok=%v, want %q", title, c.Key, ok, want)
		}
	}
	for _, title := range []string{"Daniel", "Note to Self", "maria lopez", "Oliver Jones"} {
		if c, ok := matchAIContact(title, all); ok {
			t.Errorf("%q wrongly matched %q", title, c.Key)
		}
	}
}
