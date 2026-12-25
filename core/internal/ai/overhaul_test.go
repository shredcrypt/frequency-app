package ai

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// These tests specify the overhauled AI reply engine and were written BEFORE the implementation.

func TestNoPromptPoisoning(t *testing.T) {
	now := time.Date(2026, 12, 21, 10, 30, 0, 0, bt)
	hist := []Msg{
		{FromMe: false, Text: "good morning sunshine", At: now.Add(-3 * time.Hour)},
		{FromMe: true, Text: "UNIQUE_MORNING_LINE_ALPHA", At: now.Add(-179 * time.Minute)},
		{FromMe: false, Text: "sleep ok?", At: now.Add(-170 * time.Minute)},
		{FromMe: true, Text: "UNIQUE_SLEEP_LINE_BETA", At: now.Add(-169 * time.Minute)},
		{FromMe: false, Text: "gym time", At: now.Add(-100 * time.Minute)},
		{FromMe: true, Text: "UNIQUE_GYM_LINE_GAMMA", At: now.Add(-99 * time.Minute)},
		{FromMe: false, Text: "back now", At: now.Add(-20 * time.Minute)},
		{FromMe: true, Text: "UNIQUE_BACK_LINE_DELTA", At: now.Add(-19 * time.Minute)},
		{FromMe: false, Text: "dead tired", At: now.Add(-10 * time.Minute)},
		{FromMe: true, Text: "UNIQUE_TIRED_LINE_EPSILON", At: now.Add(-9 * time.Minute)},
		{FromMe: false, Text: "what u doing rn", At: now.Add(-1 * time.Minute)},
	}
	in := Input{
		Conversation: "Alex",
		Now:          now,
		History:      hist,
		MySamples: []string{
			"UNIQUE_BACK_LINE_DELTA",
			"UNIQUE_TIRED_LINE_EPSILON",
			"UNIQUE_OLDER_SAMPLE_NOT_IN_CHAT",
		},
		Feedback: []FeedbackPair{
			{Drafted: "STALE_DRAFTED_TOPIC_ZETA", Sent: "STALE_SENT_TOPIC_OMEGA"},
		},
		Profile: &Profile{
			Samples:     40,
			MedianWords: 4,
			MaxWords:    9,
			EmojiRate:   0.05,
			Rejected:    []string{"OLD_REJECTED_DRAFT_SIGMA"},
		},
	}
	sys := buildMessages(in)[0]["content"]
	// The writer system prompt must NEVER echo messages already in the transcript,
	// dump recentMine as a negative list, or leak unrelated Feedback / Profile.Rejected text.
	for _, forbidden := range []string{
		"UNIQUE_MORNING_LINE_ALPHA",
		"UNIQUE_SLEEP_LINE_BETA",
		"UNIQUE_GYM_LINE_GAMMA",
		"UNIQUE_BACK_LINE_DELTA",
		"UNIQUE_TIRED_LINE_EPSILON",
		"Already said by me",
		"STALE_DRAFTED_TOPIC_ZETA",
		"STALE_SENT_TOPIC_OMEGA",
		"OLD_REJECTED_DRAFT_SIGMA",
		"UNIQUE_OLDER_SAMPLE_NOT_IN_CHAT", // chat already has >= 5 of my own messages
	} {
		if strings.Contains(sys, forbidden) {
			t.Errorf("system prompt leaked %q:\n%s", forbidden, sys)
		}
	}
	// Numeric voice stats MUST still be present.
	if !strings.Contains(sys, "median") || !strings.Contains(sys, "lowercase") {
		t.Errorf("system prompt missing numeric voice stats:\n%s", sys)
	}
	// Even when the chat itself has few of my messages (< 5), older voice samples are NEVER quoted
	// verbatim into the writer prompt (numeric voice stats only) so stale lines can't leak back.
	shortIn := Input{
		Conversation: "NewGuy",
		Now:          now,
		History: []Msg{
			{FromMe: true, Text: "ALREADY_HERE_ONE", At: now.Add(-5 * time.Minute)},
			{FromMe: false, Text: "hey wyd", At: now.Add(-1 * time.Minute)},
		},
		MySamples: []string{"ALREADY_HERE_ONE", "OLD_STYLE_1", "OLD_STYLE_2", "OLD_STYLE_3", "OLD_STYLE_4"},
	}
	shortSys := buildMessages(shortIn)[0]["content"]
	for _, forbidden := range []string{"ALREADY_HERE_ONE", "OLD_STYLE_1", "OLD_STYLE_2", "OLD_STYLE_3", "OLD_STYLE_4"} {
		if strings.Contains(shortSys, forbidden) {
			t.Errorf("short chat leaked voice sample %q into writer prompt:\n%s", forbidden, shortSys)
		}
	}
	if !strings.Contains(shortSys, "median") {
		t.Errorf("short chat missing numeric voice stats:\n%s", shortSys)
	}
	// Long stretch (> 12 messages): neither writer nor checker prompt may quote the opening lines.
	long := longMorning(40)
	longSys := buildMessages(long)[0]["content"]
	if strings.Contains(longSys, "It opened with:") || strings.Contains(longSys, "Good morning sunshine") {
		t.Errorf("writer system prompt re-quoted opening lines on a 40+ message stretch:\n%s", longSys)
	}
	longCheck := checkMessages(long, long.Now, []candidate{{text: "glad he survived", model: "m"}})[1]["content"]
	if strings.Contains(longCheck, "It opened with:") {
		t.Errorf("checker timelineFacts re-quoted opening lines:\n%s", longCheck)
	}
}

func TestTimestampedTurnCadence(t *testing.T) {
	now := time.Date(2026, 12, 21, 14, 0, 0, 0, bt)
	m := buildMessages(Input{
		Conversation: "Sam",
		Now:          now,
		History: []Msg{
			{FromMe: false, Text: "hey morning", At: now.Add(-3 * time.Hour)},
			{FromMe: true, Text: "morning!", At: now.Add(-179 * time.Minute)},
			{FromMe: false, Text: "heading to the gym", At: now.Add(-130 * time.Minute)}, // 49m gap (< 3h!)
			{FromMe: true, Text: "have fun", At: now.Add(-129 * time.Minute)},
			{FromMe: false, Text: "just got back", At: now.Add(-1 * time.Minute)}, // 128m gap (< 3h!)
		},
	})
	joined := allText(m[1:])
	if !strings.Contains(joined, "later)") {
		t.Fatalf("expected compact gap marker for pauses >= 20m (< 3h):\n%s", joined)
	}
	// Still no full "[Mon 21 Dec, 18:14] Me:" transcript prefixes to copy.
	for _, turn := range m[1:] {
		if strings.Contains(turn["content"], "Me:") || strings.Contains(turn["content"], "[") {
			t.Fatalf("turn has copyable stamp/label: %q", turn["content"])
		}
	}
	// My own messages separated by a long gap must NOT merge into one turn and must show timing.
	myGap := buildMessages(Input{
		Conversation: "Sam",
		Now:          now,
		History: []Msg{
			{FromMe: false, Text: "im tired", At: now.Add(-32 * time.Hour)},
			{FromMe: true, Text: "night night", At: now.Add(-31*time.Hour - 59*time.Minute)},
			{FromMe: true, Text: "how did the exam go", At: now.Add(-59 * time.Minute)},
			{FromMe: false, Text: "went well!", At: now.Add(-1 * time.Minute)},
		},
	})
	myJoined := allText(myGap[1:])
	if !strings.Contains(myJoined, "later)") {
		t.Fatalf("expected timing divider between my delayed messages:\n%s", myJoined)
	}
	for i := 1; i < len(myGap); i++ {
		if i > 1 && myGap[i]["role"] == myGap[i-1]["role"] {
			t.Fatalf("turns must stay alternating, got consecutive %s at index %d: %+v", myGap[i]["role"], i, myGap[1:])
		}
	}
	for _, turn := range myGap[1:] {
		if turn["role"] == "assistant" && strings.Contains(turn["content"], "night night") && strings.Contains(turn["content"], "how did the exam go") {
			t.Fatalf("my messages merged across 31-hour gap: %q", turn["content"])
		}
	}
}

func TestStructuredStateParsing(t *testing.T) {
	cases := []struct {
		raw      string
		wantText string
		wantRead string
	}{
		{"DONE: greeted good morning, asked about sleep\nNEED: react to his gym joke\nREPLY: lol arms dead already?", "lol arms dead already?", "DONE: greeted good morning, asked about sleep | NEED: react to his gym joke"},
		{"**DONE:** dinner settled at 7\n**NEED:** match excitement\n**REPLY:** can't wait", "can't wait", "DONE: dinner settled at 7 | NEED: match excitement"},
		{"DONE: greeted earlier\nNEED: answer food question", "", "DONE: greeted earlier | NEED: answer food question"},
		{"READ: ongoing flirt\nREPLY: hehe maybe", "hehe maybe", "ongoing flirt"},
		{"REPLY: yep see u there\nDONE: confirmed time", "yep see u there", "confirmed time"},
		{"DONE: none\nNEED: say hi\nREPLY: hey!", "hey!", "DONE: none | NEED: say hi"},
	}
	for _, tc := range cases {
		read, reply := splitReadReply(tc.raw)
		if reply != tc.wantText {
			t.Errorf("splitReadReply(%q) reply = %q, want %q", tc.raw, reply, tc.wantText)
		}
		if tc.wantRead != "" && !strings.Contains(read, strings.TrimPrefix(tc.wantRead, "DONE: ")) && read != tc.wantRead {
			t.Errorf("splitReadReply(%q) read = %q, want %q", tc.raw, read, tc.wantRead)
		}
		if !labeled(tc.raw) {
			t.Errorf("labeled(%q) = false, want true", tc.raw)
		}
	}
	// Writer system prompt asks for DONE / NEED / REPLY dynamically.
	sys := buildMessages(Input{Conversation: "Alex", History: []Msg{{Text: "wyd"}}})[0]["content"]
	for _, want := range []string{"DONE:", "NEED:", "REPLY:"} {
		if !strings.Contains(sys, want) {
			t.Errorf("writer prompt missing %q:\n%s", want, sys)
		}
	}
}

func TestStructuredVerdictParsing(t *testing.T) {
	// Boolean flags and real legacy fault strings override a confused fits=true.
	raw := `{"moment":"ongoing chat after greeting","verdicts":[
		{"n":1,"repeat_move":true,"misses_point":false,"timing_issue":false,"reason":"not answering her question","fits":true,"score":7},
		{"n":2,"already_done":"No issues","misses_point":"no repetition","timing_off":"None found","fits":true,"score":9,"problem":""},
		{"n":3,"already_done":"not applicable","misses_point":"not answering her question","timing_off":"-","fits":true,"score":6,"problem":""},
		{"n":4,"repeat_move":false,"misses_point":false,"timing_issue":false,"reason":"","fits":true,"score":8},
		{"n":5,"already_done":"no answer to her earlier question","fits":true,"score":8},
		{"n":6,"misses_point":"never reacts to what she said","fits":true,"score":8}
	],"best":1}`
	v, err := parseVerdict(raw, 6)
	if err != nil {
		t.Fatalf("parseVerdict err: %v", err)
	}
	if v.Items[0].Fits || v.Items[0].Problem != "not answering her question" {
		t.Fatalf("item 1 must be unfit and keep negative-worded reason: %+v", v.Items[0])
	}
	if !v.Items[1].Fits {
		t.Fatalf("item 2 must fit when legacy strings say No issues/no repetition/None found: %+v", v.Items[1])
	}
	if v.Items[2].Fits || !strings.Contains(v.Items[2].Problem, "not answering her question") {
		t.Fatalf("item 3 must be unfit when misses_point says 'not answering her question': %+v", v.Items[2])
	}
	if !v.Items[3].Fits {
		t.Fatalf("item 4 must fit when all boolean flags are false: %+v", v.Items[3])
	}
	if v.Items[4].Fits || !strings.Contains(v.Items[4].Problem, "no answer to her earlier question") {
		t.Fatalf("item 5 must be unfit on 'no answer...': %+v", v.Items[4])
	}
	if v.Items[5].Fits || !strings.Contains(v.Items[5].Problem, "never reacts to what she said") {
		t.Fatalf("item 6 must be unfit on 'never reacts...': %+v", v.Items[5])
	}
	if v.Best != 2 {
		t.Fatalf("best = %d, want 2 (highest fitting after override)", v.Best)
	}
	// Checker prompt asks for the boolean fit fields.
	cm := checkMessages(Input{Conversation: "Alex", History: []Msg{{Text: "hi"}}}, time.Now(), []candidate{{text: "hey", model: "m"}})
	for _, want := range []string{"repeat_move", "misses_point", "timing_issue", "reason"} {
		if !strings.Contains(cm[0]["content"], want) {
			t.Errorf("checker prompt missing %q", want)
		}
	}
}

func TestHTTP400UpstreamCooldown(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	// First HTTP 400 strike must NOT bench a healthy model across all chats.
	noteFailure("nvidia/nemotron-3-ultra-550b-a55b:free", errors.New("HTTP 400: Provider returned error"))
	healthMu.Lock()
	_, firstCooled := modelHealth.cooldownUntil["nvidia/nemotron-3-ultra-550b-a55b:free"]
	healthMu.Unlock()
	if firstCooled {
		t.Fatal("single HTTP 400 must not bench a model for 20 minutes")
	}
	// Second and third HTTP 400s bench it for 20 minutes globally.
	noteFailure("nvidia/nemotron-3-ultra-550b-a55b:free", errors.New("HTTP 400: Provider returned error"))
	noteFailure("nvidia/nemotron-3-ultra-550b-a55b:free", errors.New("HTTP 400: Provider returned error"))
	// Retrying the exact same chat signature twice must NOT bench a model.
	sameReq := &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: "same-chat"}
	noteFailure("same-req-model", sameReq)
	noteFailure("same-req-model", sameReq)
	healthMu.Lock()
	_, sameReqCooled := modelHealth.cooldownUntil["same-req-model"]
	healthMu.Unlock()
	if sameReqCooled {
		t.Fatal("two upstream 400s on the same chat must not bench a healthy model")
	}
	// A strike older than bad400StrikeWindow expires and resets to 1.
	healthMu.Lock()
	modelHealth.last400At["expired-strike"] = time.Now().Add(-(bad400StrikeWindow + time.Minute))
	modelHealth.bad400Count["expired-strike"] = 1
	modelHealth.last400Sig["expired-strike"] = "old-chat"
	healthMu.Unlock()
	noteFailure("expired-strike", &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: "new-chat"})
	healthMu.Lock()
	_, expiredCooled := modelHealth.cooldownUntil["expired-strike"]
	healthMu.Unlock()
	if expiredCooled {
		t.Fatal("upstream 400 strikes past the expiry window must not bench a model")
	}
	// A second distinct chat must NOT bench globally yet; a THIRD distinct chat within the window DOES.
	noteFailure("same-req-model", &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: "other-chat"})
	healthMu.Lock()
	_, twoDiffCooled := modelHealth.cooldownUntil["same-req-model"]
	healthMu.Unlock()
	if twoDiffCooled {
		t.Fatal("upstream 400s on only two different chats must not bench a healthy model globally")
	}
	noteFailure("same-req-model", &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: "third-chat"})
	healthMu.Lock()
	_, diffReqCooled := modelHealth.cooldownUntil["same-req-model"]
	healthMu.Unlock()
	if !diffReqCooled {
		t.Fatal("upstream 400s on three different chats within the window must bench the model")
	}
	// chatSignature is stable across timestamps AND new messages when ChatID is set, and differs across ChatIDs.
	base := longMorning(10)
	base.ChatID = "chat-42"
	later := longMorning(12)
	later.ChatID = "chat-42"
	later.Now = base.Now.Add(5 * time.Minute)
	if chatSignature(base) != chatSignature(later) {
		t.Fatalf("chatSignature changed inside same ChatID: %s vs %s", chatSignature(base), chatSignature(later))
	}
	other := longMorning(10)
	other.ChatID = "chat-99"
	if chatSignature(base) == chatSignature(other) {
		t.Fatalf("chatSignature collided across different ChatIDs: %s", chatSignature(base))
	}
	// When all models are cooling, rankModelsState probes the one expiring soonest.
	now := time.Now()
	healthMu.Lock()
	modelHealth.cooldownUntil["m-late"] = now.Add(15 * time.Minute)
	modelHealth.cooldownUntil["m-soon"] = now.Add(2 * time.Minute)
	modelHealth.cooldownUntil[safetyNet] = now.Add(10 * time.Minute)
	healthMu.Unlock()
	order, allCool := rankModelsState([]string{"m-late", "m-soon"}, now)
	if !allCool || len(order) == 0 || order[0] != "m-soon" {
		t.Fatalf("rankModelsState when all cooling = (%v, %v), want first=m-soon", order, allCool)
	}
	noteFailure("reasoning-err", errors.New("HTTP 400: Provider returned error (Reasoning is mandatory for this endpoint)"))
	noteFailure("reasoning-err", errors.New("HTTP 400: Provider returned error (Reasoning is mandatory for this endpoint)"))
	noteFailure("too-long", errors.New("HTTP 400: context length exceeded"))
	noteFailure("too-long", errors.New("HTTP 400: context length exceeded"))
	noteFailure("gen-word", errors.New("HTTP 400: model failed to generate"))
	noteFailure("gen-word", errors.New("HTTP 400: model failed to generate"))
	noteFailure("gen-word", errors.New("HTTP 400: model failed to generate"))
	healthMu.Lock()
	ultraUntil := modelHealth.cooldownUntil["nvidia/nemotron-3-ultra-550b-a55b:free"]
	_, reasoningCooled := modelHealth.cooldownUntil["reasoning-err"]
	_, tooLongCooled := modelHealth.cooldownUntil["too-long"]
	genWordUntil := modelHealth.cooldownUntil["gen-word"]
	healthMu.Unlock()
	if time.Until(ultraUntil) < 15*time.Minute {
		t.Fatalf("repeated HTTP 400 Provider returned error cooldown = %v, want >= 15m", time.Until(ultraUntil))
	}
	if reasoningCooled {
		t.Fatal("reasoning-rejected 400 inside metadata must not cool down the model")
	}
	if tooLongCooled {
		t.Fatal("context length 400 must not cool down the model")
	}
	if isRateLimited("http 400: model failed to generate") {
		t.Fatal(`"generate" must not match "rate" cooldown`)
	}
	if time.Until(genWordUntil) < 15*time.Minute {
		t.Fatalf("repeated non-upstream HTTP 400 should trigger 20m strike cooldown, got %v", time.Until(genWordUntil))
	}
	// verify completeOnce keeps error.metadata.raw out of Error() and logs, while classifiers still see it
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(400)
		_, _ = w.Write([]byte(`{"error":{"message":"Provider returned error","metadata":{"raw":"context length exceeded SECRET_CHAT_TEXT"}}}`))
	}))
	defer srv.Close()
	old := endpointURL
	endpointURL = srv.URL
	defer func() { endpointURL = old }()
	_, err := complete(context.Background(), "k", "m/meta", []map[string]string{{"role": "user", "content": "hi"}})
	if err == nil {
		t.Fatal("expected error from HTTP 400")
	}
	if strings.Contains(err.Error(), "SECRET_CHAT_TEXT") || strings.Contains(err.Error(), "context length exceeded") {
		t.Fatalf("Error() must not expose metadata.raw: %q", err.Error())
	}
	if strings.Contains(errLogSummary(err), "SECRET_CHAT_TEXT") || !strings.Contains(errLogSummary(err), "context too long") {
		t.Fatalf("errLogSummary must classify safely without raw text: %q", errLogSummary(err))
	}
	if !strings.Contains(errClassText(err), "context length exceeded") || isUpstream400(err) {
		t.Fatalf("classifiers must still inspect metadata.raw internally: class=%q upstream=%v", errClassText(err), isUpstream400(err))
	}
	// Provider-specific per-minute 429 or free-models-per-min inside metadata.raw must NOT stop the key.
	if _, acct := isAccountPerMinLimit(&providerErr{msg: "HTTP 429: model X exceeded 20 requests per minute upstream", status: 429}); acct {
		t.Fatal("provider-specific per-minute 429 must not trigger account-wide minute cooldown")
	}
	if _, acct := isAccountPerMinLimit(&providerErr{msg: "HTTP 429: Rate limit exceeded", meta: "free-models-per-min", status: 429}); acct {
		t.Fatal("free-models-per-min inside metadata.raw must not trigger account-wide minute cooldown")
	}
}

func TestCutOffReplyRejected(t *testing.T) {
	// Labeled replies with finish_reason="length" must be rejected even when > 20 runes.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"length","message":{"content":"DONE: greeted earlier\nNEED: share travel dates\nREPLY: I leave on the fourt"}}]}`))
	}))
	defer srv.Close()
	old := endpointURL
	endpointURL = srv.URL
	defer func() { endpointURL = old }()
	if _, err := complete(context.Background(), "k", "m/cut", []map[string]string{{"role": "user", "content": "when do you leave"}}); err == nil {
		t.Fatal("OpenRouter complete must reject finish_reason=length even when output > 20 chars")
	}
	// Backup provider must also reject finish_reason="length".
	bp := &backupProvider{name: "groq", label: "Groq", url: srv.URL}
	if _, _, err := askBackup(context.Background(), bp, "bk", map[string]any{"model": "x"}); err == nil {
		t.Fatal("askBackup must reject finish_reason=length even when output > 20 chars")
	}
}

func TestMinuteCooldownUsesBackupCheckerAndSkipsRewrite(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var orCheckCalls atomic.Int32
	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Model    string `json:"model"`
			Messages []struct {
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		all := ""
		for _, m := range body.Messages {
			all += m.Content
		}
		if strings.Contains(all, checkMarker) {
			orCheckCalls.Add(1)
			w.WriteHeader(429)
			_, _ = w.Write([]byte(`{"error":{"message":"Rate limit exceeded: free-models-per-min."}}`))
			return
		}
		// m/2 returns free-models-per-min FIRST (0ms); m/1 answers 40ms later and must NOT be canceled.
		if body.Model == "m/2" {
			w.Header().Set("Retry-After", "45")
			w.WriteHeader(429)
			_, _ = w.Write([]byte(`{"error":{"message":"Rate limit exceeded: free-models-per-min."}}`))
			return
		}
		time.Sleep(40 * time.Millisecond)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: greeted\nNEED: answer\nREPLY: pizza sounds good"}}]}`))
	}))
	defer orSrv.Close()
	useFitEndpoint(t, orSrv.URL, 5*time.Second)

	var backupCheckCalls atomic.Int32
	bkSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		backupCheckCalls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"ok\",\"verdicts\":[{\"n\":1,\"repeat_move\":false,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"\",\"fits\":true,\"score\":9}],\"best\":1}"}}]}`))
	}))
	defer bkSrv.Close()
	oldP := *backupProviders["groq"]
	backupProviders["groq"].url = bkSrv.URL
	_ = SetBackupKey("groq", "test-groq-key")
	t.Cleanup(func() { *backupProviders["groq"] = oldP; _ = SetBackupKey("groq", "") })

	d, err := Generate(context.Background(), "k-mix", []string{"m/1", "m/2"}, longMorning(10))
	if err != nil {
		t.Fatalf("Generate err: %v", err)
	}
	if orCheckCalls.Load() != 0 {
		t.Fatalf("expected 0 OpenRouter check calls during minuteCooldown, got %d", orCheckCalls.Load())
	}
	if backupCheckCalls.Load() == 0 || d.Check == nil || !d.Check.Ran {
		t.Fatalf("expected backup checker to judge draft during minuteCooldown: backupCalls=%d check=%+v", backupCheckCalls.Load(), d.Check)
	}
	// When backup checker rejects every draft during minuteCooldown, rewrite on OpenRouter is skipped.
	resetAIRuntime()
	orWriteCalls := atomic.Int32{}
	orSrv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		orWriteCalls.Add(1)
		var body struct {
			Model string `json:"model"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body.Model == "m/2" {
			w.Header().Set("Retry-After", "45")
			w.WriteHeader(429)
			_, _ = w.Write([]byte(`{"error":{"message":"Rate limit exceeded: free-models-per-min."}}`))
			return
		}
		time.Sleep(40 * time.Millisecond)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: greeted\nNEED: answer\nREPLY: good morning friend"}}]}`))
	}))
	defer orSrv2.Close()
	useFitEndpoint(t, orSrv2.URL, 5*time.Second)
	bkSrv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"ok\",\"verdicts\":[{\"n\":1,\"repeat_move\":true,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"repeats opener\",\"fits\":false,\"score\":2}],\"best\":0}"}}]}`))
	}))
	defer bkSrv2.Close()
	backupProviders["groq"].url = bkSrv2.URL
	if _, err := Generate(context.Background(), "k-mix2", []string{"m/1", "m/2"}, longMorning(10)); !errors.Is(err, errNoFit) {
		t.Fatalf("expected errNoFit when backup rejects and rewrite skipped, got %v", err)
	}
	if orWriteCalls.Load() > 2 {
		t.Fatalf("expected rewrite skipped during minuteCooldown (<= 2 OpenRouter writer calls), got %d", orWriteCalls.Load())
	}
}

func TestLegitimateRepeatReachesCheckerWithoutStorm(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	now := time.Date(2026, 12, 21, 22, 0, 0, 0, time.UTC)
	in := Input{
		ChatID:       "chat-love",
		Conversation: "Alex",
		Now:          now,
		History: []Msg{
			{FromMe: true, Text: "love you too", At: now.Add(-9 * time.Minute)},
			{FromMe: false, Text: "goodnight babe love you", At: now.Add(-1 * time.Minute)},
		},
	}
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var body struct {
			Messages []struct {
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		all := ""
		for _, m := range body.Messages {
			all += m.Content
		}
		w.Header().Set("Content-Type", "application/json")
		if strings.Contains(all, checkMarker) {
			_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"goodnight sign-off\",\"verdicts\":[{\"n\":1,\"repeat_move\":false,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"\",\"fits\":true,\"score\":9}],\"best\":1}"}}]}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: prior goodnight\nNEED: return goodnight\nREPLY: love you too"}}]}`))
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 5*time.Second)

	d, err := Generate(context.Background(), "k-love", []string{"m/1", "m/2", "m/3", "m/4"}, in)
	if err != nil {
		t.Fatalf("legitimate repeat should be checked, not dropped: %v", err)
	}
	if d.Text != "love you too" {
		t.Fatalf("got %q, want %q", d.Text, "love you too")
	}
	if calls.Load() > 3 {
		t.Fatalf("expected lean 1-wave + check (<= 3 calls), got %d", calls.Load())
	}
}

func TestSplitReadReplyPreservesLowercaseLabels(t *testing.T) {
	_, r1 := splitReadReply("DONE: greeted\nNEED: chill\nREPLY: need: a nap rn")
	if r1 != "need: a nap rn" {
		t.Fatalf("lowercase need: on REPLY line lost: %q", r1)
	}
	_, r2 := splitReadReply("REPLY: ok\ndone: nothing much")
	if r2 != "ok\ndone: nothing much" {
		t.Fatalf("lowercase done: on later line lost: %q", r2)
	}
	_, r3 := splitReadReply("REPLY: sounds good\nDONE: greeted earlier")
	if r3 != "sounds good" {
		t.Fatalf("trailing uppercase DONE: should be stripped: %q", r3)
	}
}

func TestAccountPerMinRateLimitStopsWaveAndHonorsHeader(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("Retry-After", "45")
		w.WriteHeader(429)
		_, _ = w.Write([]byte(`{"error":{"message":"Rate limit exceeded: free-models-per-min."}}`))
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	models := []string{"m/1", "m/2", "m/3", "m/4", "m/5", "m/6"}
	_, err := Generate(context.Background(), "k-permin", models, longMorning(10))
	if err == nil {
		t.Fatal("expected error on account-wide 429")
	}
	if c := calls.Load(); c > int32(firstWave) {
		t.Fatalf("account-wide 429 must stop the wave immediately (no 6 doomed calls), saw %d calls", c)
	}
	if OpenRouterOut("k-permin") {
		t.Fatal("per-min 429 must not mark daily keyCooldown")
	}
	before := calls.Load()
	// Second draft during minute cooldown must make ZERO OpenRouter requests.
	if _, err2 := Generate(context.Background(), "k-permin", models, longMorning(10)); err2 == nil {
		t.Fatal("expected transient failure during minute cooldown")
	}
	if calls.Load() != before {
		t.Fatalf("expected 0 OpenRouter calls during minute cooldown, got %d extra", calls.Load()-before)
	}
	if until, ok := minuteCooling("k-permin", time.Now()); !ok || time.Until(until) < 35*time.Second {
		t.Fatalf("Retry-After=45 header not honored: ok=%v until=%v", ok, time.Until(until))
	}
	// Failure.RetryAt must honor Retry-After=45 (never fall back to the 3m default).
	var fe *Failure
	if !errors.As(err, &fe) || time.Until(fe.RetryAt) > 105*time.Second {
		t.Fatalf("RetryAt ignored Retry-After=45: %+v", err)
	}
	// shortReason must never echo raw upstream provider text (e.g. HTTP 422 body).
	if sr := shortReason("HTTP 422: bad input: SECRET chat line about tonight"); strings.Contains(sr, "SECRET") || strings.Contains(sr, "tonight") || !strings.Contains(sr, "422") {
		t.Fatalf("shortReason leaked raw provider text: %q", sr)
	}
}

func TestFeedbackStyleNoteNonQuoting(t *testing.T) {
	fb := []FeedbackPair{
		{Drafted: "Hey there! That sounds really awesome and fun! 😊", Sent: "nice sounds fun"},
		{Drafted: "Oh wow! I am so excited for you! 🎉", Sent: "sick happy for u"},
	}
	note := feedbackStyleNote(fb)
	for _, want := range []string{"shorten drafts", "remove emoji", "drop exclamation marks"} {
		if !strings.Contains(note, want) {
			t.Errorf("feedbackStyleNote missing %q: %q", want, note)
		}
	}
	for _, secret := range []string{"awesome", "excited", "sick", "happy"} {
		if strings.Contains(note, secret) {
			t.Errorf("feedbackStyleNote leaked verbatim word %q: %q", secret, note)
		}
	}
}

func TestKnownMandatoryReasoningNoExtra400(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Model     string `json:"model"`
			Reasoning *struct {
				Effort string `json:"effort"`
			} `json:"reasoning"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		eff := "omitted"
		if body.Reasoning != nil {
			eff = body.Reasoning.Effort
		}
		seen = append(seen, body.Model+"="+eff)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}`))
	}))
	defer srv.Close()
	old := endpointURL
	endpointURL = srv.URL
	defer func() { endpointURL = old }()

	for _, m := range []string{"z-ai/glm-5.3:free", "recursive/flint-v1.1:free", "prime-intellect/intellect-4:free"} {
		if _, err := complete(context.Background(), "k", m, []map[string]string{{"role": "user", "content": "hi"}}); err != nil {
			t.Fatalf("%s err: %v", m, err)
		}
	}
	if len(seen) != 3 {
		t.Fatalf("expected 3 calls (no 400 retries), got %v", seen)
	}
	for _, s := range seen {
		if !strings.HasSuffix(s, "=minimal") {
			t.Errorf("expected minimal reasoning on first call, got %s", s)
		}
	}
}

func TestLeanRequestBudgetAndHealthyCheckers(t *testing.T) {
	if firstWave > 2 {
		t.Fatalf("firstWave = %d, want <= 2 to stop request storms", firstWave)
	}
	if len(DefaultCheckModels) == 0 {
		t.Fatal("DefaultCheckModels empty")
	}
	if DefaultCheckModels[0] == "nvidia/nemotron-3-ultra-550b-a55b:free" {
		t.Fatal("broken nemotron-3-ultra must not lead DefaultCheckModels")
	}
	// Verify a healthy round with checker uses at most 3 calls (2 writers + 1 check).
	var calls atomic.Int32
	f := &fakeRouter{
		write: func(model, _, _ string, _ int) (int, string) {
			calls.Add(1)
			return 200, "DONE: greeted\nNEED: reply naturally\nREPLY: lol good"
		},
		check: func(model, _, _ string, _ int) (int, string) {
			calls.Add(1)
			return 200, `{"moment":"ongoing","verdicts":[{"n":1,"already_done":"","misses_point":"","timing_off":"","fits":true,"score":9},{"n":2,"already_done":"","misses_point":"","timing_off":"","fits":true,"score":8}],"best":1}`
		},
	}
	srv := f.serve(t)
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "k", []string{"w/a", "w/b", "w/c"}, longMorning(10))
	if err != nil {
		t.Fatalf("Generate err: %v", err)
	}
	if d.Requests > 3 || calls.Load() > 3 {
		t.Fatalf("healthy draft used %d requests (server saw %d), want <= 3", d.Requests, calls.Load())
	}
}

func TestOpenRouterBusyFallsBackToBackupOnce(t *testing.T) {
	var orCalls, groqCalls atomic.Int32
	r := &threeRouters{
		or: func(string, bool) (int, string) {
			orCalls.Add(1)
			return 429, `{"error":{"message":"Rate limit exceeded: free-models-per-min."}}`
		},
		groq: func(_ string, isCheck bool) (int, string) {
			groqCalls.Add(1)
			if isCheck {
				return 200, `{"moment":"ongoing","verdicts":[{"n":1,"already_done":"","misses_point":"","timing_off":"","fits":true,"score":9}],"best":1}`
			}
			return 200, "DONE: greeted earlier\nNEED: play off joke\nREPLY: glad he survived lol"
		},
		google: okDraft("unused"),
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq", "google")
	d, err := Generate(context.Background(), "or-key", []string{"w/a", "w/b"}, longMorning(10))
	if err != nil {
		t.Fatalf("expected backup failover on total OpenRouter 429 storm, got err=%v", err)
	}
	if d.Backup != "Groq" || d.Text != "glad he survived lol" {
		t.Fatalf("draft = %+v", d)
	}
	if orCalls.Load() == 0 || groqCalls.Load() == 0 {
		t.Fatalf("orCalls=%d groqCalls=%d", orCalls.Load(), groqCalls.Load())
	}
	// Crucial: a temporary OpenRouter 429 must NOT mark OpenRouter as out for the day!
	if OpenRouterOut("or-key") {
		t.Fatal("transient 429 storm must not set daily keyCooldown")
	}
	// And Groq failover must stay ultra-lean (<= 2 calls: 1 writer + 1 check).
	if groqCalls.Load() > 2 {
		t.Fatalf("backup failover made %d calls, want <= 2 to protect free daily tier", groqCalls.Load())
	}
}

func TestCheckCooldownProtectsWriter(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var checks []string
	f := &fakeRouter{
		write: func(_, _, _ string, _ int) (int, string) { return 200, "DONE: none\nNEED: reply\nREPLY: sounds fun" },
		check: func(model, _, _ string, _ int) (int, string) {
			checks = append(checks, model)
			if model == "bad/json" {
				return 200, "Sure! Here are my thoughts on the draft messages..."
			}
			return 200, `{"moment":"ok","verdicts":[{"n":1,"already_done":"","misses_point":"","timing_off":"","fits":true,"score":9}],"best":1}`
		},
	}
	srv := f.serve(t)
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := longMorning(10)
	// First check hits bad/json (fails parse -> check-cooled) then good/json.
	if _, m, _, err := checkDrafts(context.Background(), "k", []string{"bad/json", "good/json"}, nil, in, in.Now, []candidate{{text: "hey", model: "w"}}); err != nil || m != "good/json" {
		t.Fatalf("first check m=%q err=%v", m, err)
	}
	// Second check skips bad/json immediately (goes straight to good/json).
	checks = nil
	if _, m, _, err := checkDrafts(context.Background(), "k", []string{"bad/json", "good/json"}, nil, in, in.Now, []candidate{{text: "hey", model: "w"}}); err != nil || m != "good/json" {
		t.Fatalf("second check m=%q err=%v", m, err)
	}
	if len(checks) != 1 || checks[0] != "good/json" {
		t.Fatalf("expected bad/json skipped via checkCooldown, got checks=%v", checks)
	}
	// Writer health must NOT be penalized just because JSON checking failed.
	healthMu.Lock()
	until := modelHealth.cooldownUntil["bad/json"]
	healthMu.Unlock()
	if time.Now().Before(until) {
		t.Fatalf("checkCooldown must not mark bad/json as a cooling writer (until=%v)", until)
	}
}

func TestParseVerdictRepairsMinorModelJSONGlitches(t *testing.T) {
	// Exact failure seen live on nemotron-3.5-super-vl: extra '}' after array element.
	rawExtraBrace := `{"moment":"ongoing","done_already":"morning","verdicts":[{"n":1,"opening_act":"answers","repeat_move":false,"misses_point":false,"timing_issue":false,"reason":"","fits":true,"score":8}},{"n":2,"opening_act":"repeats opener","repeat_move":true,"misses_point":false,"timing_issue":false,"reason":"repeats greeting","fits":false,"score":2}],"best":1}`
	v, err := parseVerdict(rawExtraBrace, 2)
	if err != nil {
		t.Fatalf("expected extra brace repair to succeed, got err=%v", err)
	}
	if !v.Items[0].Fits || v.Items[1].Fits || v.Best != 1 {
		t.Fatalf("unexpected repaired verdict: %+v", v)
	}
	// Trailing commas inside object and array.
	rawTrailingComma := `{"moment":"ok","verdicts":[{"n":1,"repeat_move":false,"misses_point":false,"timing_issue":false,"reason":"","fits":true,"score":9,},],"best":1,}`
	v2, err := parseVerdict(rawTrailingComma, 1)
	if err != nil || !v2.Items[0].Fits || v2.Best != 1 {
		t.Fatalf("expected trailing comma repair to succeed: v=%+v err=%v", v2, err)
	}
	// Truly broken prose/truncated JSON must still fail.
	if _, err := parseVerdict(`{"moment":"broken`, 1); err == nil {
		t.Fatal("expected truncated JSON to fail")
	}
}

func TestCheckOrderSkipsCoolingAndProbesSoonest(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	now := time.Now()
	healthMu.Lock()
	modelHealth.cooldownUntil["cool/later"] = now.Add(5 * time.Minute)
	modelHealth.cooldownUntil["cool/soon"] = now.Add(1 * time.Minute)
	healthMu.Unlock()

	got := checkOrder([]string{"cool/later", "healthy/1", "cool/soon"}, nil, nil, now)
	if len(got) != 1 || got[0] != "healthy/1" {
		t.Fatalf("expected cooling models skipped when healthy checker exists, got %v", got)
	}
	// When every model is cooling, probe only the soonest-expiring one.
	gotAll := checkOrder([]string{"cool/later", "cool/soon"}, nil, nil, now)
	if len(gotAll) != 1 || gotAll[0] != "cool/soon" {
		t.Fatalf("expected single soonest-expiring probe when all cooling, got %v", gotAll)
	}
}

func TestToneRewriteRejectsUnchangedCurrentDraft(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	orig := "haha I'm so glad the hamster survived, that wheel never stopped last night did it"
	in := longMorning(10)
	in.Tone = "shorter"
	in.CurrentDraft = orig
	f := &fakeRouter{
		write: func(model, _, _ string, _ int) (int, string) {
			if model == "w/echo" {
				return 200, "DONE: greeted\nNEED: shorten\nREPLY: Haha I'm so glad the hamster survived, that wheel never stopped last night did it"
			}
			return 200, "DONE: greeted\nNEED: shorten\nREPLY: glad he survived lol"
		},
		check: func(_, _, _ string, _ int) (int, string) {
			return 200, `{"moment":"rewrite shorter","verdicts":[{"n":1,"opening_act":"answers","repeat_move":false,"misses_point":false,"timing_issue":false,"reason":"","fits":true,"score":9}],"best":1}`
		},
	}
	srv := f.serve(t)
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "k-tone", []string{"w/echo", "w/short"}, in)
	if err != nil {
		t.Fatalf("Generate err: %v", err)
	}
	if d.Text != "glad he survived lol" {
		t.Fatalf("tone rewrite returned unchanged/wrong draft %q", d.Text)
	}
	// Checker prompt must explicitly evaluate opening_act and tone rewrite profile4.
	msgs := checkMessages(in, in.Now, []candidate{{text: orig, model: "m"}})
	if !strings.Contains(msgs[0]["content"], "opening_act") {
		t.Fatalf("checkMessages system prompt missing opening_act: %s", msgs[0]["content"])
	}
	if !strings.Contains(msgs[0]["content"], "misses_point") || !strings.Contains(msgs[1]["content"], "misses_point") {
		t.Fatalf("checkMessages must tie tone rewrite failure to misses_point")
	}
}

func TestBackupErrorTextAndHTTP200ErrorRedaction(t *testing.T) {
	// Non-JSON raw upstream body must never leak private chat text.
	if s := backupErrorText(nil, []byte("SECRET private message echoed in HTML 500")); s != "" {
		t.Fatalf("backupErrorText leaked raw non-JSON body: %q", s)
	}
	// HTTP 200 with embedded error object must be wrapped in providerErr so errLogSummary redacts it.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"error":{"message":"SECRET echoed chat line"}}`))
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	_, _, err := completeOnce(context.Background(), "k", "m/free", []map[string]string{{"role": "user", "content": "hi"}}, reasoningNone, draftCall)
	if err == nil {
		t.Fatal("expected error from HTTP 200 error payload")
	}
	var pe *providerErr
	if !errors.As(err, &pe) {
		t.Fatalf("expected HTTP 200 error wrapped in *providerErr, got %T", err)
	}
	if sum := errLogSummary(err); strings.Contains(sum, "SECRET") || strings.Contains(sum, "echoed") {
		t.Fatalf("errLogSummary leaked HTTP 200 error text: %q", sum)
	}
}

func TestBackupNoFitNotReportedAsBusy(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	old := *backupProviders["groq"]
	var groqCalls atomic.Int32
	gsrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := groqCalls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		var body struct {
			Messages []map[string]string `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		isCheck := len(body.Messages) > 0 && strings.Contains(body.Messages[0]["content"], "You review draft")
		if isCheck {
			_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"{\"moment\":\"chat\",\"verdicts\":[{\"n\":1,\"opening_act\":\"repeats\",\"repeat_move\":true,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"already greeted\",\"fits\":false,\"score\":2}],\"best\":0}"}}]}`))
			return
		}
		_ = n
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"DONE: none\nNEED: reply\nREPLY: good morning again"}}]}`))
	}))
	defer gsrv.Close()
	backupProviders["groq"].url = gsrv.URL
	_ = SetBackupKey("groq", "test-groq-key")
	defer func() { *backupProviders["groq"] = old; _ = SetBackupKey("groq", "") }()

	in := Input{
		ChatID:       "backup-nofit",
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 15, 0, 0, 0, time.UTC),
		History:      []Msg{{FromMe: false, Text: "what about lunch?", At: time.Date(2026, 12, 21, 14, 58, 0, 0, time.UTC)}},
	}

	// Path A: minuteCooling active on OpenRouter → backup returns errNoFit.
	noteMinuteCooldown("k-min", time.Minute)
	groqCalls.Store(0)
	d, err := Generate(context.Background(), "k-min", []string{"m/a:free"}, in)
	if !errors.Is(err, errNoFit) {
		t.Fatalf("minuteCooling path: expected errNoFit, got %T %v", err, err)
	}
	var f *Failure
	if errors.As(err, &f) && !f.RetryAt.IsZero() {
		t.Fatalf("minuteCooling path: errNoFit must not set RetryAt (got %v)", f.RetryAt)
	}
	if errors.As(err, &f) && !f.Private {
		t.Fatalf("minuteCooling path: errNoFit Failure must be Private")
	}
	if got := groqCalls.Load(); got == 0 || d.Requests != int(got) {
		t.Fatalf("minuteCooling path: d.Requests=%d, actual groqCalls=%d", d.Requests, got)
	}

	// Path B: OpenRouter total transient 503 outage → failover to backup → errNoFit.
	resetAIRuntime()
	var orCalls atomic.Int32
	orsrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		orCalls.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
	}))
	defer orsrv.Close()
	useFitEndpoint(t, orsrv.URL, 2*time.Second)
	groqCalls.Store(0)
	d2, err2 := Generate(context.Background(), "k-failover", []string{"m/a:free"}, in)
	if !errors.Is(err2, errNoFit) {
		t.Fatalf("failover path: expected errNoFit, got %T %v", err2, err2)
	}
	var f2 *Failure
	if errors.As(err2, &f2) && !f2.RetryAt.IsZero() {
		t.Fatalf("failover path: errNoFit must not set RetryAt (got %v)", f2.RetryAt)
	}
	wantTotal := int(orCalls.Load() + groqCalls.Load())
	if d2.Requests != wantTotal {
		t.Fatalf("failover path: d.Requests=%d, want %d (or=%d groq=%d)", d2.Requests, wantTotal, orCalls.Load(), groqCalls.Load())
	}
}

func TestCleanDraftStripsAllGapWords(t *testing.T) {
	in := Input{Conversation: "Sam"}
	durations := []time.Duration{
		time.Minute, 20 * time.Minute, 45 * time.Minute, 59 * time.Minute,
		time.Hour, 2 * time.Hour, 23 * time.Hour, 24 * time.Hour, 36 * time.Hour,
		48 * time.Hour, 7 * 24 * time.Hour, 14 * 24 * time.Hour,
	}
	for _, d := range durations {
		raw := "(" + gapWords(d) + " later) haha yes"
		if got := cleanDraft(raw, in); got != "haha yes" {
			t.Errorf("cleanDraft(%q) = %q, want %q", raw, got, "haha yes")
		}
	}
	for _, extra := range []string{"(a minute later) yo", "(an hour later) yo", "(a few days later) yo", "(2 weeks later) yo"} {
		if got := cleanDraft(extra, in); got != "yo" {
			t.Errorf("cleanDraft(%q) = %q, want %q", extra, got, "yo")
		}
	}
}

func TestUpstream400RestsPerChatWithoutGlobalBench(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	sigA := chatSignature(Input{ChatID: "chat-A", Conversation: "Alice"})
	sigB := chatSignature(Input{ChatID: "chat-B", Conversation: "Bob"})
	errA := &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: sigA}
	noteFailure("m/flaky:free", errA)
	noteFailure("m/flaky:free", errA)

	models := []string{"m/flaky:free", "m/good:free"}
	// Chat A must now skip m/flaky:free (cooling for chat A only).
	orderA, allA := rankModelsFor(models, sigA, time.Now())
	if allA || len(orderA) == 0 || orderA[0] != "m/good:free" {
		t.Fatalf("chat A should skip m/flaky:free after 2 400s, got order=%v allCooling=%v", orderA, allA)
	}
	// Chat B must still treat m/flaky:free as healthy (not globally benched).
	orderB, allB := rankModelsFor(models, sigB, time.Now())
	if allB || len(orderB) == 0 || orderB[0] != "m/flaky:free" {
		t.Fatalf("chat B should still keep m/flaky:free healthy, got order=%v allCooling=%v", orderB, allB)
	}
	// A checker for chat A must also skip m/flaky:free.
	cOrderA := checkOrderFor([]string{"m/flaky:free", "m/good:free"}, nil, nil, sigA, time.Now())
	if len(cOrderA) == 0 || cOrderA[0] != "m/good:free" {
		t.Fatalf("checkOrderFor chat A should skip m/flaky:free, got %v", cOrderA)
	}
	// One upstream 400 on chat B does NOT bench globally yet; a 3rd distinct chat DOES.
	errB := &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: sigB}
	noteFailure("m/flaky:free", errB)
	orderB2, _ := rankModelsFor(models, sigB, time.Now())
	if len(orderB2) == 0 || orderB2[0] != "m/flaky:free" {
		t.Fatalf("after only 2nd distinct chat 400, m/flaky:free must still be healthy globally, got %v", orderB2)
	}
	errC := &providerErr{msg: "HTTP 400: Provider returned error", status: 400, chatSig: "chat-c"}
	noteFailure("m/flaky:free", errC)
	orderC, _ := rankModelsFor(models, "chat-d", time.Now())
	if len(orderC) == 0 || orderC[0] != "m/good:free" {
		t.Fatalf("after 3rd distinct chat 400, m/flaky:free must be globally benched, got %v", orderC)
	}
}

func TestUncheckedSuspiciousUnlabeledRejected(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	monologue := "The user just asked about dinner plans so I should reply casually about wanting tacos tonight while avoiding any repeated morning greeting or old conversation topic that already finished hours ago"
	in := Input{
		ChatID:       "unchecked-mono",
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History:      []Msg{{FromMe: false, Text: "dinner?", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)}},
		SaveRequests: true, // check skipped
		Profile:      &Profile{Samples: 30, MedianWords: 4, MaxWords: 10, EmojiRate: 0.2},
	}
	rawServer := func(content string) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"choices": []map[string]any{{"message": map[string]any{"content": content}}},
			})
		}))
	}
	srv := rawServer(monologue)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "k-mono", []string{"m/mono:free"}, in)
	if err == nil {
		t.Fatalf("expected suspicious unlabeled monologue to be rejected when unchecked, got %q", d.Text)
	}

	// Short natural unlabeled reply must still be accepted when unchecked.
	srv2 := rawServer("tacos sound great")
	defer srv2.Close()
	useFitEndpoint(t, srv2.URL, 2*time.Second)
	d2, err2 := Generate(context.Background(), "k-short", []string{"m/short:free"}, in)
	if err2 != nil || d2.Text != "tacos sound great" {
		t.Fatalf("short unlabeled reply should pass unchecked, got %q err=%v", d2.Text, err2)
	}
}

func TestProfilePromptBlockNoShorterIsSafer(t *testing.T) {
	blk := trustedProfile().promptBlock()
	if strings.Contains(strings.ToLower(blk), "shorter is safer") {
		t.Fatalf("profile promptBlock must not contain conflicting 'shorter is safer': %s", blk)
	}
}

func TestUncheckedRewriteDropsSuspiciousUnlabeledMonologue(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	monologue := "The user just asked about the hamster so I should reply casually about him surviving while making sure I do not repeat any earlier morning greeting from the conversation"
	var round atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Messages []map[string]string `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		isCheck := len(body.Messages) > 0 && strings.Contains(body.Messages[0]["content"], "You review draft")
		w.Header().Set("Content-Type", "application/json")
		if isCheck {
			if round.Load() == 1 {
				_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"{\"moment\":\"chat\",\"verdicts\":[{\"n\":1,\"opening_act\":\"repeats\",\"repeat_move\":true,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"already greeted\",\"fits\":false,\"score\":2}],\"best\":0}"}}]}`))
				return
			}
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
			return
		}
		if round.Add(1) == 1 {
			_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"DONE: greeted\nNEED: answer\nREPLY: good morning again"}}]}`))
			return
		}
		// Round 2 returns raw unlabeled monologue (no REPLY label).
		_ = json.NewEncoder(w).Encode(map[string]any{
			"choices": []map[string]any{{"message": map[string]any{"content": monologue}}},
		})
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := Input{
		ChatID:       "rewrite-mono",
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History:      []Msg{{FromMe: false, Text: "how is the hamster?", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)}},
		Profile:      &Profile{Samples: 30, MedianWords: 4, MaxWords: 10, EmojiRate: 0.2},
	}
	d, err := Generate(context.Background(), "k-rmono", []string{"m/rw:free"}, in)
	if !errors.Is(err, errNoFit) {
		t.Fatalf("expected errNoFit when rewrite is unchecked monologue after round 1 rejection, got text=%q err=%v", d.Text, err)
	}
}

func TestDismissedDraftsPenalizedLocallyNotQuoted(t *testing.T) {
	dismissed := "rough one? wanna grab tacos later?"
	in := Input{
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History:      []Msg{{FromMe: false, Text: "finally done with that meeting", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)}},
		Profile:      &Profile{Samples: 25, MedianWords: 6, MaxWords: 12, Rejected: []string{dismissed}},
	}
	for _, m := range buildMessages(in) {
		if strings.Contains(m["content"], dismissed) {
			t.Fatalf("writer prompt leaked dismissed draft text: %s", m["content"])
		}
	}
	js := []judged{
		{candidate: candidate{model: "m/1", text: dismissed}},
		{candidate: candidate{model: "m/2", text: "finally free"}},
	}
	opts := rankJudged(js, in, false)
	if len(opts) == 0 || opts[0].Text != "finally free" {
		t.Fatalf("dismissed draft must not beat fresh draft, got %+v", opts)
	}
}

func TestInvalidModelID400RestsImmediately(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	err := &providerErr{msg: "HTTP 400: google/fake-removed:free is not a valid model ID", status: 400, chatSig: "c1"}
	noteFailure("google/fake-removed:free", err)
	order, allCooling := rankModelsFor([]string{"google/fake-removed:free", "m/good:free"}, "c1", time.Now())
	if allCooling || len(order) == 0 || order[0] != "m/good:free" {
		t.Fatalf("invalid model ID 400 must rest immediately on strike 1, got order=%v allCooling=%v", order, allCooling)
	}
	order2, _ := rankModelsFor([]string{"google/fake-removed:free", "m/good:free"}, "c2", time.Now())
	if len(order2) == 0 || order2[0] != "m/good:free" {
		t.Fatalf("invalid model ID 400 must rest globally, got order=%v", order2)
	}
}

func TestSingleLineStateBlockParsed(t *testing.T) {
	raw := "DONE: greeted this morning NEED: answer their lunch question REPLY: tacos sound good"
	if !labeled(raw) {
		t.Fatalf("expected labeled(single-line state block) == true")
	}
	read, reply := splitReadReply(raw)
	if reply != "tacos sound good" {
		t.Fatalf("splitReadReply(%q) reply=%q, want %q", raw, reply, "tacos sound good")
	}
	if strings.Contains(reply, "DONE") || strings.Contains(reply, "NEED") || read == "" {
		t.Fatalf("unexpected state split: read=%q reply=%q", read, reply)
	}
	// Ordinary prose containing lowercase "reply:" must NOT be treated as a state label.
	prose := "don't wait for my reply: go ahead without me"
	if labeled(prose) {
		t.Fatalf("ordinary lowercase prose must not match labeled()")
	}
}

func TestSaveRequestsSkipsEchoRewrite(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"DONE: chatted\nNEED: respond\nREPLY: pineapple on pizza is elite and I stand by it"}}]}`))
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := Input{
		ChatID:       "save-echo",
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History: []Msg{
			{FromMe: true, Text: "pineapple on pizza is elite and I stand by it", At: time.Date(2026, 12, 21, 17, 50, 0, 0, time.UTC)},
			{FromMe: false, Text: "lol ok", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)},
		},
		SaveRequests: true,
	}
	d, err := Generate(context.Background(), "k-se", []string{"m/echo:free"}, in)
	if err != nil {
		t.Fatalf("Generate err: %v", err)
	}
	if calls.Load() != 1 {
		t.Fatalf("SaveRequests must skip echo rewrite round, got %d writer calls", calls.Load())
	}
	if !d.EchoKept {
		t.Fatalf("expected EchoKept=true when echo rewrite is skipped under SaveRequests")
	}
}

func TestStyleRuleKeepsMonologueGuard(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	monologue := "The user just asked about dinner plans so I should reply casually about wanting tacos tonight while avoiding any repeated morning greeting or old conversation topic that already finished hours ago"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Messages []map[string]string `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		if len(body.Messages) > 0 && strings.Contains(body.Messages[0]["content"], "You review draft") {
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"choices": []map[string]any{{"message": map[string]any{"content": monologue}}},
		})
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)

	// Style: "keep it casual" must NOT disable the monologue guard.
	in := Input{
		ChatID:       "style-mono",
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History:      []Msg{{FromMe: false, Text: "dinner?", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)}},
		Style:        "keep it casual",
		Profile:      &Profile{Samples: 30, MedianWords: 4, MaxWords: 10},
	}
	if d, err := Generate(context.Background(), "k-smono", []string{"m/s:free"}, in); err == nil {
		t.Fatalf("Style='keep it casual' must keep monologue guard on when checker fails, got %q", d.Text)
	}

	// Style explicitly asking for long detailed replies relaxes the guard.
	inLong := in
	inLong.Style = "write a detailed long paragraph"
	if d, err := Generate(context.Background(), "k-slong", []string{"m/s:free"}, inLong); err != nil || d.Text == "" {
		t.Fatalf("Style asking for long paragraph should relax length guard, got %q err=%v", d.Text, err)
	}
}

func TestSplitReadReplyStripsTrailingCommentary(t *testing.T) {
	cases := []struct {
		raw  string
		want string
	}{
		{"DONE: greeted\nNEED: confirm\nREPLY: sounds good\nExplanation: this answers their question", "sounds good"},
		{"DONE: greeted\nNEED: confirm\nREPLY: sounds good\nNote: kept it short", "sounds good"},
		{"DONE: greeted\nNEED: confirm\nREPLY: sounds good\n(this answers their question directly without repeating)", "sounds good"},
		// Real multi-line texts and tiny parentheticals must stay intact.
		{"DONE: greeted\nNEED: confirm\nREPLY: sounds good\nmeet at 7?", "sounds good\nmeet at 7?"},
		{"DONE: greeted\nNEED: joke\nREPLY: yeah sure\n(jk)", "yeah sure\n(jk)"},
	}
	for _, tc := range cases {
		_, got := splitReadReply(tc.raw)
		if got != tc.want {
			t.Errorf("splitReadReply(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}
}

func TestTrimForBackupReportsCutAndGoogleLargerCap(t *testing.T) {
	base := time.Date(2026, 12, 18, 9, 0, 0, 0, time.UTC)
	var h []Msg
	for i := range 120 {
		h = append(h, Msg{
			FromMe: i%2 == 1,
			Text:   fmt.Sprintf("SECRET_OLD_MSG_%d %s", i, strings.Repeat("word ", 22)),
			At:     base.Add(time.Duration(i) * 15 * time.Minute),
		})
	}
	kept, note := trimForBackupNote(h, backupHistoryChars, backupStretchChars)
	if len(kept) >= len(h) {
		t.Fatalf("expected Groq backup trim to drop older messages, kept %d/%d", len(kept), len(h))
	}
	if note == "" || !strings.Contains(note, "not shown") {
		t.Fatalf("expected non-empty TrimmedNote explaining omitted messages, got %q", note)
	}
	if strings.Contains(note, "SECRET_OLD_MSG") {
		t.Fatalf("TrimmedNote must never quote chat text: %q", note)
	}
	keptG, _ := trimForBackupNote(h, googleBackupHistoryChars, googleBackupStretchChars)
	if len(keptG) <= len(kept) {
		t.Fatalf("Google backup cap should retain more history than Groq (%d <= %d)", len(keptG), len(kept))
	}
	// Note must appear in writer and checker prompts without quoting old text.
	in := Input{Conversation: "Sam", Now: base.Add(40 * time.Hour), History: kept, TrimmedNote: note}
	if !strings.Contains(buildMessages(in)[0]["content"], note) {
		t.Fatalf("writer system prompt missing TrimmedNote")
	}
	if !strings.Contains(checkMessages(in, in.Now, []candidate{{text: "yo", model: "m"}})[1]["content"], note) {
		t.Fatalf("checker prompt missing TrimmedNote")
	}
}

func TestRetryPromptNeverLeaksFreeTextOrDoneAlready(t *testing.T) {
	raw := `{"moment":"chat","done_already":"morning opener and sleep check-in","verdicts":[{"n":1,"opening_act":"restarts","repeat_move":true,"misses_point":false,"timing_issue":false,"reason":"repeats \"good morning sunshine\"","fits":false,"score":2}],"best":0}`
	v, err := parseVerdict(raw, 1)
	if err != nil {
		t.Fatalf("parseVerdict err: %v", err)
	}
	if len(v.Items[0].Flags) != 1 || v.Items[0].Flags[0] != "repeat_move" {
		t.Fatalf("expected canonical flag repeat_move, got %+v", v.Items[0].Flags)
	}
	// Free-text checker reasons keep their text for the card, never for the writer's retry prompt.
	if !strings.Contains(v.Items[0].Problem, "good morning sunshine") {
		t.Fatalf("expected Problem retained for UI card, got %q", v.Items[0].Problem)
	}
	in := Input{
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History:      []Msg{{FromMe: false, Text: "dinner?", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)}},
		Rejected:     []Rejection{{Text: "gm", Why: v.Items[0].Problem, Flags: v.Items[0].Flags}},
	}
	sysMsg := buildMessages(in)[0]["content"]
	if strings.Contains(strings.ToLower(sysMsg), "good morning sunshine") || strings.Contains(strings.ToLower(sysMsg), "morning opener") {
		t.Fatalf("retry prompt leaked free-text checker wording:\n%s", sysMsg)
	}
	if !strings.Contains(sysMsg, "repeated a conversational move") {
		t.Fatalf("retry prompt missing fixed non-quoting repeat_move guidance:\n%s", sysMsg)
	}
	// End-to-end: checkMessages no longer asks for free-text done_already at all.
	chkPrompt := checkMessages(in, in.Now, []candidate{{text: "tacos?", model: "m"}})[0]["content"]
	if strings.Contains(chkPrompt, "done_already") {
		t.Fatalf("checker prompt should not ask for free-text done_already:\n%s", chkPrompt)
	}
}

func TestParseVerdictErrorRedactsChatText(t *testing.T) {
	raw := `{"moment":"chat","verdicts":SECRET_CHAT_BANANA_42}`
	_, err := parseVerdict(raw, 1)
	if err == nil {
		t.Fatal("expected parseVerdict error for malformed JSON")
	}
	if strings.Contains(err.Error(), "SECRET_CHAT_BANANA_42") || strings.Contains(err.Error(), "invalid character") {
		t.Fatalf("parseVerdict error leaked raw JSON/chat text: %q", err.Error())
	}
	if got := errLogSummary(err); got != "(unreadable verdict)" {
		t.Fatalf("errLogSummary = %q, want %q", got, "(unreadable verdict)")
	}
	// Also verify no-JSON response maps cleanly without echoing content.
	_, err2 := parseVerdict("SECRET_CHAT_BANANA_42 not json at all", 1)
	if err2 == nil || strings.Contains(err2.Error(), "SECRET_CHAT_BANANA_42") {
		t.Fatalf("unexpected no-JSON error: %v", err2)
	}
	if got := errLogSummary(err2); got != "(missing verdict)" {
		t.Fatalf("errLogSummary(missing) = %q, want %q", got, "(missing verdict)")
	}
}

func TestGenerateRetryDoesNotMutateCallerSlices(t *testing.T) {
	avoidBacking := make([]string, 1, 4)
	avoidBacking[0] = "prior avoid"
	rejBacking := make([]Rejection, 1, 4)
	rejBacking[0] = Rejection{Text: "prior rej", Why: "old", Flags: []string{"timing_issue"}}
	in := Input{
		Conversation: "Sam",
		Now:          time.Date(2026, 12, 21, 18, 0, 0, 0, time.UTC),
		History: []Msg{
			{FromMe: true, Text: "see you tonight at eight", At: time.Date(2026, 12, 21, 17, 50, 0, 0, time.UTC)},
			{FromMe: false, Text: "what should i bring?", At: time.Date(2026, 12, 21, 17, 58, 0, 0, time.UTC)},
		},
		Avoid:    avoidBacking,
		Rejected: rejBacking,
	}
	var calls int
	f := &fakeRouter{
		write: func(model, _, _ string, n int) (int, string) {
			calls++
			if calls == 1 {
				return 200, "DONE: plan settled\nNEED: answer what to bring\nREPEATS: no\nREPLY: see you tonight at eight"
			}
			return 200, "DONE: plan settled\nNEED: answer what to bring\nREPEATS: no\nREPLY: bring drinks"
		},
		check: func(model, _, body string, n int) (int, string) {
			if strings.Contains(body, "bring drinks") {
				return 200, `{"moment":"ok","verdicts":[{"n":1,"opening_act":"answers","repeat_move":false,"misses_point":false,"timing_issue":false,"reason":"","fits":true,"score":9}],"best":1}`
			}
			return 200, `{"moment":"ok","verdicts":[{"n":1,"opening_act":"repeats","repeat_move":true,"misses_point":false,"timing_issue":false,"reason":"repeated plan","fits":false,"score":2}],"best":0}`
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	if _, err := Generate(context.Background(), "key", []string{"w/a"}, in); err != nil {
		t.Fatalf("Generate err: %v", err)
	}
	if len(in.Avoid) != 1 || avoidBacking[:4][1] != "" {
		t.Fatalf("caller Avoid slice backing array mutated: %q", avoidBacking[:4])
	}
	if len(in.Rejected) != 1 || rejBacking[:4][1].Text != "" {
		t.Fatalf("caller Rejected slice backing array mutated: %+v", rejBacking[:4])
	}
}

func TestFindEchoCatchesRepeatedTwoWordOpenerInLongStretch(t *testing.T) {
	base := time.Date(2026, 12, 21, 8, 0, 0, 0, time.UTC)
	hist := []Msg{
		{FromMe: false, Text: "good morning sunshine", At: base},
		{FromMe: true, Text: "good morning handsome", At: base.Add(2 * time.Minute)},
	}
	// Add 26 more messages in the same stretch so the opener is far beyond the last 6 FromMe msgs.
	for i := 0; i < 13; i++ {
		ts := base.Add(time.Duration(10+i*12) * time.Minute)
		hist = append(hist,
			Msg{FromMe: false, Text: fmt.Sprintf("update number %d at work", i), At: ts},
			Msg{FromMe: true, Text: fmt.Sprintf("i think that sounds wild %d", i), At: ts.Add(3 * time.Minute)},
		)
	}
	hist = append(hist,
		Msg{FromMe: true, Text: "wait what happened with the presentation", At: base.Add(180 * time.Minute)},
		Msg{FromMe: true, Text: "love you too", At: base.Add(182 * time.Minute)},
		Msg{FromMe: false, Text: "dinner at 7 tonight?", At: base.Add(200 * time.Minute)},
	)
	in := Input{Conversation: "Sam", Now: base.Add(201 * time.Minute), History: hist}

	// Repeated 2-word opener from earlier in the same stretch must be caught generically.
	if got := FindEcho("good morning! yeah dinner at 7 works", in); got == "" {
		t.Fatalf("expected FindEcho to catch repeated 2-word opener in same stretch")
	}
	// Also works for unrelated 2-word openers (no phrase list).
	histOther := append(append([]Msg(nil), hist...), Msg{FromMe: true, Text: "happy birthday legend", At: base.Add(20 * time.Minute)})
	inOther := in
	inOther.History = histOther
	if got := FindEcho("happy birthday again, yes 7 works", inOther); got == "" {
		t.Fatalf("expected FindEcho to catch repeated generic 2-word opener")
	}
	// Fresh reply passes.
	if got := FindEcho("yeah dinner at 7 works", in); got != "" {
		t.Fatalf("fresh reply falsely flagged as echo: %q", got)
	}
	// Common short/stop-word starters never false-positive.
	for _, draft := range []string{"i think so", "wait what time works", "love you so much right now", "yeah sure sounds fun"} {
		if got := FindEcho(draft, in); got != "" {
			t.Errorf("common starter %q falsely flagged as echo: %q", draft, got)
		}
	}
	// New day stretch: yesterday's opener is outside currentStretch, so not flagged.
	nextDay := base.Add(24 * time.Hour)
	newDayHist := append(append([]Msg(nil), hist...), Msg{FromMe: false, Text: "good morning!", At: nextDay})
	inNewDay := Input{Conversation: "Sam", Now: nextDay.Add(time.Minute), History: newDayHist}
	if got := FindEcho("good morning! slept great", inNewDay); got != "" {
		t.Fatalf("new day opener falsely flagged as echo: %q", got)
	}
	// Same stretch where THEIR latest unanswered burst contains those words: allowed to mirror.
	inReask := in
	inReask.History = append(append([]Msg(nil), hist...), Msg{FromMe: false, Text: "say good morning to the cat for me", At: base.Add(201 * time.Minute)})
	if got := FindEcho("good morning to you too cat", inReask); got != "" {
		t.Fatalf("reply mirroring latest unanswered burst falsely flagged: %q", got)
	}

	// End-to-end with no checker answering (503): repeated opener triggers rewrite.
	var calls int
	f := &fakeRouter{
		write: func(model, _, _ string, n int) (int, string) {
			calls++
			if calls == 1 {
				return 200, "DONE: chatted\nNEED: answer dinner\nREPEATS: no\nREPLY: good morning! yeah dinner works"
			}
			return 200, "DONE: chatted\nNEED: answer dinner\nREPEATS: no\nREPLY: yeah 7 works great"
		},
		check: func(string, string, string, int) (int, string) { return 503, "busy" },
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a"}, in)
	if err != nil {
		t.Fatalf("Generate err: %v", err)
	}
	if strings.Contains(strings.ToLower(d.Text), "good morning") {
		t.Fatalf("unchecked draft kept repeated 2-word opener: %q", d.Text)
	}
	if !d.EchoRetried {
		t.Fatalf("expected EchoRetried=true for repeated 2-word opener, got %+v", d)
	}
}

func TestNonUpstreamHTTP400BenchedByStrikeLogic(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	m := "google/broken-400:free"
	err1 := &providerErr{status: 400, msg: "HTTP 400: Developer instruction is not enabled for this model", chatSig: "chat-1"}
	noteFailure(m, err1)
	if _, cool := effectiveCooldown(m, "chat-1", time.Now()); cool {
		t.Fatalf("single 400 should not bench immediately")
	}
	// Second 400 on same chat rests it for that chat only.
	noteFailure(m, err1)
	if _, cool := effectiveCooldown(m, "chat-1", time.Now()); !cool {
		t.Fatalf("two 400s on same chat must rest model for that chat")
	}
	if _, cool := effectiveCooldown(m, "chat-2", time.Now()); cool {
		t.Fatalf("two 400s on same chat must not bench model globally yet")
	}
	// Failure on a second DIFFERENT chat still avoids benching globally; a THIRD chat benches globally.
	err2 := &providerErr{status: 400, msg: "HTTP 400: Developer instruction is not enabled for this model", chatSig: "chat-2"}
	noteFailure(m, err2)
	if _, cool := effectiveCooldown(m, "chat-3", time.Now()); cool {
		t.Fatalf("400s across only two different chats must not bench model globally yet")
	}
	err3 := &providerErr{status: 400, msg: "HTTP 400: Developer instruction is not enabled for this model", chatSig: "chat-3"}
	noteFailure(m, err3)
	if _, cool := effectiveCooldown(m, "chat-4", time.Now()); !cool {
		t.Fatalf("400s across three different chats must bench model globally")
	}
	// Context-length and reasoning 400s must NOT trigger upstream 400 benching.
	if isUpstream400(&providerErr{status: 400, msg: "HTTP 400: context length exceeded", chatSig: "c"}) {
		t.Fatalf("context-length 400 must not be treated as strikeable upstream 400")
	}
	if isUpstream400(&providerErr{status: 400, msg: "HTTP 400: reasoning parameter unsupported", chatSig: "c"}) {
		t.Fatalf("reasoning 400 must not be treated as strikeable upstream 400")
	}
	if isUpstream400(&providerErr{status: 400, msg: "HTTP 400: API key not valid", chatSig: "c"}) {
		t.Fatalf("key-error 400 must not be treated as strikeable upstream 400")
	}
}

func TestFindEchoUsesDynamicCommonWordsNotStaticList(t *testing.T) {
	base := time.Date(2026, 12, 21, 12, 0, 0, 0, time.UTC)
	in := Input{
		Conversation: "Sam",
		Now:          base.Add(30 * time.Minute),
		History: []Msg{
			{FromMe: true, Text: "im definitely going to skip the gym later", At: base},
			{FromMe: false, Text: "cool", At: base.Add(2 * time.Minute)},
			{FromMe: true, Text: "maybe we can catch up saturday afternoon", At: base.Add(5 * time.Minute)},
			{FromMe: false, Text: "what about lunch", At: base.Add(10 * time.Minute)},
			{FromMe: true, Text: "grabbing ramen near waterfront", At: base.Add(12 * time.Minute)},
			{FromMe: false, Text: "sounds fun", At: base.Add(14 * time.Minute)},
			{FromMe: true, Text: "definitely saturday though", At: base.Add(16 * time.Minute)},
		},
	}
	// "definitely" and "saturday" appear in 2+ messages of mine -> treated dynamically as common habit words, not echoes on their own.
	if got := FindEcho("definitely free saturday", in); got != "" {
		t.Fatalf("habitual repeated words falsely flagged as echo: %q", got)
	}
	// Two novel words from my recent message ("ramen", "waterfront") still get caught.
	if got := FindEcho("ramen by the waterfront later", in); got == "" {
		t.Fatalf("expected novel word pair echo to be caught")
	}
}

func TestParseVerdictHandlesStringAndIntBoolFlags(t *testing.T) {
	raw := `{"moment":"chat","verdicts":[
		{"n":1,"repeat_move":"true","misses_point":"false","timing_issue":0,"reason":"","fits":true,"score":8},
		{"n":2,"repeat_move":1,"misses_point":0,"timing_issue":"no","reason":"","fits":true,"score":7}
	],"best":1}`
	v, err := parseVerdict(raw, 2)
	if err != nil {
		t.Fatalf("parseVerdict err: %v", err)
	}
	if v.Items[0].Fits {
		t.Fatalf("repeat_move:\"true\" must mark Fits=false")
	}
	if v.Items[0].Problem != "repeats an earlier move" {
		t.Fatalf("repeat_move:\"true\" gave problem=%q, want 'repeats an earlier move'", v.Items[0].Problem)
	}
	if v.Items[1].Fits {
		t.Fatalf("repeat_move:1 must mark Fits=false")
	}
	if v.Items[1].Problem != "repeats an earlier move" {
		t.Fatalf("repeat_move:1 gave problem=%q, want 'repeats an earlier move'", v.Items[1].Problem)
	}
}

func TestMandatoryReasoningSelfHealsWhenUnsupported(t *testing.T) {
	resetAIRuntime()
	defer resetAIRuntime()
	model := "z-ai/glm-5.3:free"
	var sawReasoning []bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		_, hasR := body["reasoning"]
		sawReasoning = append(sawReasoning, hasR)
		w.Header().Set("Content-Type", "application/json")
		if hasR {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte(`{"error":{"message":"reasoning parameter is unsupported for this model"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"DONE: none\nNEED: reply\nREPLY: sounds good"}}]}`))
	}))
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)

	got, err := completeWith(context.Background(), "k-mr", model, []map[string]string{{"role": "user", "content": "hi"}}, draftCall)
	if err != nil || !strings.Contains(got, "sounds good") {
		t.Fatalf("expected self-heal retry without reasoning, got %q err=%v", got, err)
	}
	if len(sawReasoning) != 2 || !sawReasoning[0] || sawReasoning[1] {
		t.Fatalf("expected [true, false] reasoning attempts, got %v", sawReasoning)
	}
	reasoningMu.Lock()
	stillMandatory := mandatoryReasoning[model]
	reasoningMu.Unlock()
	if stillMandatory {
		t.Fatalf("expected %s removed from mandatoryReasoning after unsupported 400", model)
	}
}

func TestSuspiciousUnlabeledEmptyReturnsFailure(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	monologue := "The user just asked about dinner plans so I should reply casually without repeating anything from earlier in the conversation and make sure I keep the tone friendly and short enough to sound natural."
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		raw, _ := json.Marshal(body["messages"])
		if strings.Contains(string(raw), checkMarker) {
			w.WriteHeader(503)
			_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"` + monologue + `"}}]}`))
	}))
	defer srv.Close()
	oldURL, oldCheck, oldG := endpointURL, DefaultCheckModels, graceAfterFirst
	endpointURL, DefaultCheckModels, graceAfterFirst = srv.URL, []string{"c/one:free", "c/two:free", "c/three:free"}, 5*time.Millisecond
	t.Cleanup(func() { endpointURL, DefaultCheckModels, graceAfterFirst = oldURL, oldCheck, oldG })

	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "dinner later?", At: time.Now().Add(-time.Minute)}}}
	_, err := Generate(context.Background(), "or-key", []string{"w/a:free", "w/b:free"}, in)
	var f *Failure
	if !errors.As(err, &f) {
		t.Fatalf("expected *Failure (not bare error shown as local DB failure), got %T: %v", err, err)
	}
	if !strings.Contains(strings.ToLower(f.Text), "couldn't be used") {
		t.Fatalf("unexpected failure text: %q", f.Text)
	}
}

func TestOmitReasoningRemembered(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var reqs atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reqs.Add(1)
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if _, has := body["reasoning"]; has {
			w.WriteHeader(400)
			_, _ = w.Write([]byte(`{"error":{"message":"unsupported parameter: reasoning"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: answer\nREPLY: sure works"}}]}`))
	}))
	defer srv.Close()
	oldURL, oldCheck := endpointURL, DefaultCheckModels
	endpointURL, DefaultCheckModels = srv.URL, nil
	t.Cleanup(func() { endpointURL, DefaultCheckModels = oldURL, oldCheck })

	in := Input{Conversation: "Sam", Now: time.Now(), CheckModels: nil, Wave: 1, History: []Msg{{FromMe: false, Text: "free at 7?", At: time.Now().Add(-time.Minute)}}}
	d1, err := Generate(context.Background(), "or-key", []string{"omit/remember:free"}, in)
	if err != nil {
		t.Fatalf("first draft failed: %v", err)
	}
	if d1.Requests != 2 {
		t.Fatalf("expected first Draft.Requests=2 (including reasoning retry), got %d (actual HTTP %d)", d1.Requests, reqs.Load())
	}
	before2 := reqs.Load()
	d2, err := Generate(context.Background(), "or-key", []string{"omit/remember:free"}, in)
	if err != nil {
		t.Fatalf("second draft failed: %v", err)
	}
	if got := reqs.Load() - before2; got != 1 {
		t.Fatalf("expected second call to omit reasoning with 1 HTTP call (0 wasted 400s), got %d", got)
	}
	if d2.Requests != 1 {
		t.Fatalf("expected second Draft.Requests=1, got %d", d2.Requests)
	}
}

func TestAllUpstream400ReturnsRetryableBusy(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(400)
		_, _ = w.Write([]byte(`{"error":{"message":"Provider returned error"}}`))
	}))
	defer srv.Close()
	oldURL, oldCheck := endpointURL, DefaultCheckModels
	endpointURL, DefaultCheckModels = srv.URL, nil
	t.Cleanup(func() { endpointURL, DefaultCheckModels = oldURL, oldCheck })

	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "yo", At: time.Now().Add(-time.Minute)}}}
	_, err := Generate(context.Background(), "or-key", []string{"u/a:free", "u/b:free"}, in)
	var f *Failure
	if !errors.As(err, &f) {
		t.Fatalf("expected *Failure, got %T: %v", err, err)
	}
	if f.RetryAt.IsZero() || !strings.Contains(strings.ToLower(f.Text), "busy") {
		t.Fatalf("expected retryable busy failure for all-upstream-400, got text=%q retryAt=%v", f.Text, f.RetryAt)
	}
}

func TestDraftRequestBudgetHardCap(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var reqs atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reqs.Add(1)
		w.WriteHeader(503)
		_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
	}))
	defer srv.Close()
	oldURL, oldCheck, oldG := endpointURL, DefaultCheckModels, graceAfterFirst
	endpointURL, DefaultCheckModels, graceAfterFirst = srv.URL, []string{"c/one:free", "c/two:free", "c/three:free"}, 5*time.Millisecond
	t.Cleanup(func() { endpointURL, DefaultCheckModels, graceAfterFirst = oldURL, oldCheck, oldG })

	models := []string{"w/1:free", "w/2:free", "w/3:free", "w/4:free", "w/5:free", "w/6:free", "w/7:free", "w/8:free", "w/9:free", "w/10:free"}
	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "hey", At: time.Now().Add(-time.Minute)}}}
	_, _ = Generate(context.Background(), "or-key", models, in)
	if got := int(reqs.Load()); got > maxDraftRequests {
		t.Fatalf("flaky pool exceeded maxDraftRequests=%d: made %d HTTP requests", maxDraftRequests, got)
	}
}

func TestMixedFailuresStillFailoverToBackup(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Model string `json:"model"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body.Model == "m/1:free" {
			w.WriteHeader(429)
			_, _ = w.Write([]byte(`{"error":{"message":"rate limit exceeded"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":""}}]}`))
	}))
	defer orSrv.Close()
	bkSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		raw, _ := json.Marshal(body["messages"])
		if strings.Contains(string(raw), checkMarker) {
			_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"ok\",\"verdicts\":[{\"n\":1,\"repeat_move\":false,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"\",\"fits\":true,\"score\":9}],\"best\":1}"}}]}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: reply\nREPLY: sounds good"}}]}`))
	}))
	defer bkSrv.Close()
	oldURL, oldCheck, oldG := endpointURL, DefaultCheckModels, graceAfterFirst
	endpointURL, DefaultCheckModels, graceAfterFirst = orSrv.URL, nil, 5*time.Millisecond
	oldP := *backupProviders["groq"]
	backupProviders["groq"].url = bkSrv.URL
	_ = SetBackupKey("groq", "test-groq-key")
	t.Cleanup(func() {
		endpointURL, DefaultCheckModels, graceAfterFirst = oldURL, oldCheck, oldG
		*backupProviders["groq"] = oldP
		_ = SetBackupKey("groq", "")
	})

	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "dinner?", At: time.Now().Add(-time.Minute)}}}
	d, err := Generate(context.Background(), "or-key", []string{"m/1:free", "m/2:free"}, in)
	if err != nil || d.Text != "sounds good" || d.Backup == "" {
		t.Fatalf("expected backup failover on mixed 429 + empty, got draft=%+v err=%v", d, err)
	}
}

func TestFlakyOpenRouterCheckerFallsBackToBackup(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		raw, _ := json.Marshal(body["messages"])
		if strings.Contains(string(raw), checkMarker) {
			w.WriteHeader(503)
			_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: reply\nREPLY: down for pizza"}}]}`))
	}))
	defer orSrv.Close()
	var backupChecks atomic.Int32
	bkSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		backupChecks.Add(1)
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"ok\",\"verdicts\":[{\"n\":1,\"repeat_move\":false,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"\",\"fits\":true,\"score\":9}],\"best\":1}"}}]}`))
	}))
	defer bkSrv.Close()
	oldURL, oldCheck, oldG := endpointURL, DefaultCheckModels, graceAfterFirst
	endpointURL, DefaultCheckModels, graceAfterFirst = orSrv.URL, []string{"c/one:free"}, 5*time.Millisecond
	oldP := *backupProviders["groq"]
	backupProviders["groq"].url = bkSrv.URL
	_ = SetBackupKey("groq", "test-groq-key")
	t.Cleanup(func() {
		endpointURL, DefaultCheckModels, graceAfterFirst = oldURL, oldCheck, oldG
		*backupProviders["groq"] = oldP
		_ = SetBackupKey("groq", "")
	})

	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "pizza?", At: time.Now().Add(-time.Minute)}}}
	d, err := Generate(context.Background(), "or-key", []string{"w/a:free"}, in)
	if err != nil || d.Check == nil || !d.Check.Ran || !strings.HasPrefix(d.Check.Model, "groq:") {
		t.Fatalf("expected backup checker fallback after OR 503, got draft=%+v err=%v", d, err)
	}
	if backupChecks.Load() == 0 {
		t.Fatalf("expected backup checker to be called")
	}
}

func TestDoubleTrimUsesOriginalHistoryCount(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	base := time.Date(2026, 12, 18, 9, 0, 0, 0, time.UTC)
	var h []Msg
	for i := range 600 {
		h = append(h, Msg{
			FromMe: i%2 == 1,
			Text:   fmt.Sprintf("msg %d %s", i, strings.Repeat("word ", 22)),
			At:     base.Add(time.Duration(i) * 5 * time.Minute),
		})
	}
	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		raw, _ := json.Marshal(body["messages"])
		if strings.Contains(string(raw), checkMarker) {
			w.WriteHeader(503)
			_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: reply\nREPLY: sounds good"}}]}`))
	}))
	defer orSrv.Close()
	var seenPrompt string
	bkSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		raw, _ := json.Marshal(body["messages"])
		seenPrompt = string(raw)
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"ok\",\"verdicts\":[{\"n\":1,\"repeat_move\":false,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"\",\"fits\":true,\"score\":9}],\"best\":1}"}}]}`))
	}))
	defer bkSrv.Close()
	oldURL, oldCheck := endpointURL, DefaultCheckModels
	endpointURL, DefaultCheckModels = orSrv.URL, []string{"c/one:free"}
	oldP := *backupProviders["groq"]
	backupProviders["groq"].url = bkSrv.URL
	_ = SetBackupKey("groq", "test-groq-key")
	t.Cleanup(func() {
		endpointURL, DefaultCheckModels = oldURL, oldCheck
		*backupProviders["groq"] = oldP
		_ = SetBackupKey("groq", "")
	})

	keptBk, wantNote := trimForBackupNote(h, backupCheckHistoryChars, backupCheckStretchChars)
	if len(keptBk) >= len(h) || wantNote == "" {
		t.Fatalf("expected backup checker trim on 600 messages")
	}
	in := Input{Conversation: "Sam", Now: base.Add(600 * 5 * time.Minute), History: h}
	if _, err := Generate(context.Background(), "or-key", []string{"w/a:free"}, in); err != nil {
		t.Fatalf("generate failed: %v", err)
	}
	if !strings.Contains(seenPrompt, fmt.Sprintf("%d older messages are not shown", len(h)-len(keptBk))) {
		t.Fatalf("backup checker got wrong trim count (want %d omitted); prompt snippet=%q", len(h)-len(keptBk), seenPrompt[:min(len(seenPrompt), 400)])
	}
}

func TestUnlabeledDropRetriesAnotherModel(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	monologue := "The user just asked about dinner plans so I should reply casually without repeating anything from earlier in the conversation and make sure I keep the tone friendly, relaxed, natural, and completely aligned with what they just said."
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Model    string `json:"model"`
			Messages []struct {
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		for _, m := range body.Messages {
			if strings.Contains(m.Content, checkMarker) {
				w.WriteHeader(503)
				_, _ = w.Write([]byte(`{"error":{"message":"overloaded"}}`))
				return
			}
		}
		if body.Model == "w/c:free" {
			_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: answer\nREPLY: sure 7 works"}}]}`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"` + monologue + `"}}]}`))
	}))
	defer srv.Close()
	oldURL, oldCheck, oldG := endpointURL, DefaultCheckModels, graceAfterFirst
	endpointURL, DefaultCheckModels, graceAfterFirst = srv.URL, []string{"c/one:free", "c/two:free", "c/three:free"}, 5*time.Millisecond
	t.Cleanup(func() { endpointURL, DefaultCheckModels, graceAfterFirst = oldURL, oldCheck, oldG })

	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "dinner?", At: time.Now().Add(-time.Minute)}}}
	d, err := Generate(context.Background(), "or-key", []string{"w/a:free", "w/b:free", "w/c:free"}, in)
	if err != nil || d.Text != "sure 7 works" {
		t.Fatalf("expected fallback to 3rd model after unlabeled drops, got draft=%+v err=%v", d, err)
	}
}

func TestTranscriptStartsWithMyMessageNoFalseTrimLabel(t *testing.T) {
	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: true, Text: "hey", At: time.Now().Add(-time.Minute)}}}
	turns := transcriptTurns(in)
	if strings.Contains(turns[0]["content"], "earlier messages not shown") {
		t.Fatalf("untrimmed chat starting with my message should not say earlier messages not shown: %q", turns[0]["content"])
	}
}

func TestHistoryTrimmedPreventsFalseConversationStart(t *testing.T) {
	now := time.Now()
	in := Input{
		Conversation:   "Sam",
		Now:            now,
		HistoryTrimmed: true,
		History:        []Msg{{FromMe: true, Text: "sounds good", At: now.Add(-10 * time.Minute)}, {FromMe: false, Text: "cool see u at 7", At: now.Add(-2 * time.Minute)}},
	}
	turns := transcriptTurns(in)
	if strings.Contains(turns[0]["content"], "chat begins with my message") {
		t.Fatalf("trimmed window starting with my message falsely claims chat begins with me: %q", turns[0]["content"])
	}
	if !strings.Contains(turns[0]["content"], "earlier messages not shown") {
		t.Fatalf("trimmed window should note earlier messages not shown: %q", turns[0]["content"])
	}
	facts := timelineFacts(in, now)
	if strings.Contains(facts, "Nothing earlier is shown.") {
		t.Fatalf("trimmed window timelineFacts falsely says nothing earlier is shown: %q", facts)
	}
	if !strings.Contains(facts, "Earlier messages exist") {
		t.Fatalf("trimmed window timelineFacts should mention earlier messages exist: %q", facts)
	}
	// Untrimmed chat starting with my message keeps truthful opener.
	in.HistoryTrimmed = false
	if got := transcriptTurns(in)[0]["content"]; !strings.Contains(got, "chat begins with my message") {
		t.Fatalf("untrimmed chat should say chat begins with my message, got %q", got)
	}
}

func TestStripWrappingQuotesPreservesUnpaired(t *testing.T) {
	in := Input{Conversation: "Sam", History: []Msg{{FromMe: false, Text: "what?"}}}
	cases := map[string]string{
		`"sounds good"`:              "sounds good",
		`“sounds good”`:              "sounds good",
		`you mean "the thing"`:       `you mean "the thing"`,
		`she said "no`:               `she said "no`,
		`already done"`:              `already done"`,
		`""wrapped twice""`:          "wrapped twice",
		`"you mean "the thing""`:     `you mean "the thing"`,
		`Me: you mean "the thing"`:   `you mean "the thing"`,
		`Me: "you mean "the thing""`: `you mean "the thing"`,
	}
	for raw, want := range cases {
		if got := cleanDraft(raw, in); got != want {
			t.Errorf("cleanDraft(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestFinishKeepsEmojiOnlyAndDoesNotBenchModel(t *testing.T) {
	p := &Profile{Samples: 30, MedianWords: 3, MaxWords: 8, EmojiRate: 0.02}
	if got := Finish("😂", p); got != "😂" {
		t.Fatalf("Finish wiped emoji-only draft: got %q, want %q", got, "😂")
	}
	if got := Finish("😂😂 ", p); got != "😂😂" {
		t.Fatalf("Finish wiped multi-emoji draft: got %q, want %q", got, "😂😂")
	}
	if got := Finish("haha 😂", p); got != "haha" {
		t.Fatalf("Finish should still strip emoji when text remains, got %q", got)
	}
	// Even if a local cleanup helper produced empty text, cooldownFor must not bench the model.
	if _, ok := cooldownFor(errLocalEmpty); ok {
		t.Fatalf("errLocalEmpty must never trigger a model cooldown")
	}
}

func TestReasoningOmitGetsTokenHeadroom(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	var seenMax int
	var hasReasoning bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if mt, ok := body["max_tokens"].(float64); ok {
			seenMax = int(mt)
		}
		_, hasReasoning = body["reasoning"]
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: reply\nREPEATS: no\nREPLY: sounds good"}}]}`))
	}))
	defer srv.Close()
	oldURL := endpointURL
	endpointURL = srv.URL
	t.Cleanup(func() { endpointURL = oldURL })

	reasoningMu.Lock()
	omitReasoning["m/omit:free"] = true
	reasoningMu.Unlock()

	out, err := completeWith(context.Background(), "or-key", "m/omit:free", []map[string]string{{"role": "user", "content": "hi"}}, draftCall)
	if err != nil || !strings.Contains(out, "sounds good") {
		t.Fatalf("completeWith failed: out=%q err=%v", out, err)
	}
	if hasReasoning {
		t.Fatalf("reasoningOmit must omit reasoning field")
	}
	wantMin := max(1200, draftCall.maxTokens+750)
	if seenMax < wantMin {
		t.Fatalf("reasoningOmit max_tokens = %d, want >= %d", seenMax, wantMin)
	}
}

func TestSelfRepeatFieldPenalizesWhenUnchecked(t *testing.T) {
	read, reply, selfRep := splitDraftParts("DONE: greeted earlier\nNEED: react to news\nREPEATS: yes\nREPLY: good morning again!")
	if selfRep != true || reply != "good morning again!" || !strings.Contains(read, "greeted earlier") {
		t.Fatalf("splitDraftParts failed: read=%q reply=%q selfRep=%v", read, reply, selfRep)
	}
	if strings.Contains(reply, "REPEATS") || strings.Contains(reply, "DONE") {
		t.Fatalf("state leaked into reply: %q", reply)
	}
	// Single-line form with REPEATS: must strip cleanly too.
	_, reply2, selfRep2 := splitDraftParts("DONE: greeted NEED: react REPEATS: no REPLY: glad it went well")
	if selfRep2 || reply2 != "glad it went well" {
		t.Fatalf("single-line REPEATS failed: reply=%q selfRep=%v", reply2, selfRep2)
	}
	// Unchecked ranking: REPEATS: no beats REPEATS: yes even when the repeat model had higher rank.
	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: "it went great"}}}
	js := []judged{
		{candidate: candidate{model: "a", text: "nice!", rank: 0, selfRepeat: true}},
		{candidate: candidate{model: "b", text: "love that for u", rank: 1, selfRepeat: false}},
	}
	opts := rankJudged(js, in, false)
	if len(opts) != 1 || opts[0].Text != "love that for u" {
		t.Fatalf("unchecked self-repeat should lose to fresh draft, got %+v", opts)
	}
	// Checker override: when a checker explicitly approves fits=true, selfRepeat does not veto it.
	js[0].item = verdictItem{Judged: true, Fits: true, Score: 9}
	js[0].best = true
	js[1].item = verdictItem{Judged: true, Fits: true, Score: 7}
	opts2 := rankJudged(js, in, true)
	if len(opts2) == 0 || opts2[0].Text != "nice!" {
		t.Fatalf("checker-approved draft should beat lower-scored one despite selfRepeat, got %+v", opts2)
	}
}

func TestBackupRewriteCarriesPriorVetoes(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	rejectedLine := "Good morning! How did you sleep last night?"
	var backupCheckCalls atomic.Int32
	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Messages []struct {
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		for _, m := range body.Messages {
			if strings.Contains(m.Content, checkMarker) {
				// Return account per-minute 429 during check so minuteCooling activates before rewrite.
				w.Header().Set("Retry-After", "30")
				w.WriteHeader(429)
				_, _ = w.Write([]byte(`{"error":{"message":"Rate limit exceeded: free-models-per-min"}}`))
				return
			}
		}
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: greeted\nNEED: react\nREPEATS: yes\nREPLY: ` + rejectedLine + `"}}]}`))
	}))
	defer orSrv.Close()
	bkSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Messages []struct {
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		for _, m := range body.Messages {
			if strings.Contains(m.Content, checkMarker) {
				// First check call (during OpenRouter minuteCooldown fallback) rejects round 1.
				// Second check call (during backup rewrite) mistakenly approves the echoed draft,
				// proving our veto carry-over still blocks it.
				if backupCheckCalls.Add(1) == 1 {
					_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"chat\",\"verdicts\":[{\"n\":1,\"opening_act\":\"repeats greeting\",\"repeat_move\":true,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"already greeted\",\"fits\":false,\"score\":2}],\"best\":0}"}}]}`))
					return
				}
				_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"{\"moment\":\"chat\",\"verdicts\":[{\"n\":1,\"opening_act\":\"replies\",\"repeat_move\":false,\"misses_point\":false,\"timing_issue\":false,\"reason\":\"\",\"fits\":true,\"score\":8}],\"best\":1}"}}]}`))
				return
			}
		}
		// Backup writer echoes the exact rejected draft from round 1.
		_, _ = w.Write([]byte(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: greeted\nNEED: react\nREPEATS: no\nREPLY: ` + rejectedLine + `"}}]}`))
	}))
	defer bkSrv.Close()

	oldURL, oldCheck, oldG := endpointURL, DefaultCheckModels, graceAfterFirst
	endpointURL, DefaultCheckModels, graceAfterFirst = orSrv.URL, []string{"c/one:free"}, 5*time.Millisecond
	oldP := *backupProviders["groq"]
	backupProviders["groq"].url = bkSrv.URL
	_ = SetBackupKey("groq", "test-groq-key")
	t.Cleanup(func() {
		endpointURL, DefaultCheckModels, graceAfterFirst = oldURL, oldCheck, oldG
		*backupProviders["groq"] = oldP
		_ = SetBackupKey("groq", "")
	})

	now := time.Now()
	in := Input{Conversation: "Sam", Now: now, History: []Msg{
		{FromMe: false, Text: "morning!", At: now.Add(-2 * time.Hour)},
		{FromMe: true, Text: "morning! sleep well?", At: now.Add(-2*time.Hour + time.Minute)},
		{FromMe: false, Text: "just spilled coffee on my shirt", At: now.Add(-time.Minute)},
	}}
	_, err := Generate(context.Background(), "or-key", []string{"w/a:free"}, in)
	if !errors.Is(err, errNoFit) {
		t.Fatalf("expected backup rewrite echoing rejected draft to return errNoFit, got %v", err)
	}
}

func TestApplyPriorVetoesInsideGenerateWith(t *testing.T) {
	js := []judged{{candidate: candidate{model: "b/1", text: "Rise and shine sleepyhead"}}}
	prior := []Rejection{{Text: "rise and shine, sleepyhead!", Why: "already greeted"}}
	applyPriorVetoes(js, prior)
	if !js[0].item.Judged || js[0].item.Fits || js[0].item.Problem != "already greeted" {
		t.Fatalf("applyPriorVetoes did not veto near-copy: %+v", js[0])
	}
}

func TestSimilarAtLeastPreFiltersLongStrings(t *testing.T) {
	if !similarAtLeast("same text", "same text", 0.9) {
		t.Fatal("identical strings should match")
	}
	if similarAtLeast("short", "this is a much much longer message that cannot match", 0.6) {
		t.Fatal("length-mismatched strings should fail fast")
	}
	longA := strings.Repeat("alpha beta gamma delta ", 12)
	longB := strings.Repeat("omega theta sigma kappa ", 12)
	if similarAtLeast(longA, longB, 0.6) {
		t.Fatal("disjoint long strings should return false")
	}
	if !similarAtLeast(longA, longA+"x", 0.9) {
		t.Fatal("near-identical long strings should match")
	}
}

func TestIsDoubledReplyAndGatherRejectsIt(t *testing.T) {
	doubled := []string{
		"Sounds good, Dana! I'll be there at 6.Sounds good, Dana! I'll be there at 6.",
		"good morning ☀️ hope you slept well!good morning ☀️ hope you slept well!",
		"I'll grab coffee on the way. I'll grab coffee on the way.",
		"let's do tacos tonight\nlet's do tacos tonight",
	}
	for _, s := range doubled {
		if !isDoubledReply(s) {
			t.Errorf("isDoubledReply(%q) = false, want true", s)
		}
		if scoreShape(s, Input{}) > -20 {
			t.Errorf("scoreShape should heavily penalize doubled reply %q", s)
		}
	}
	normal := []string{
		"ha ha ha ha",
		"bye bye!",
		"sounds good see u at 6",
		"I went to the gym and then I went to get lunch with Sam",
		"wait really? really?",
	}
	for _, s := range normal {
		if isDoubledReply(s) {
			t.Errorf("isDoubledReply(%q) = true, want false", s)
		}
	}
	// gather must reject a doubled candidate structurally even with no checker running.
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Model string `json:"model"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		reply := "Sounds good, Dana! I'll be there at 6.Sounds good, Dana! I'll be there at 6."
		if body.Model == "w/good:free" {
			reply = "Sounds good, see you at 6."
		}
		resp := fmt.Sprintf(`{"choices":[{"finish_reason":"stop","message":{"content":"DONE: none\nNEED: confirm\nREPEATS: no\nREPLY: %s"}}]}`, reply)
		_, _ = w.Write([]byte(resp))
	}))
	defer srv.Close()
	oldURL, oldG := endpointURL, graceAfterFirst
	endpointURL, graceAfterFirst = srv.URL, 20*time.Millisecond
	t.Cleanup(func() { endpointURL, graceAfterFirst = oldURL, oldG })

	in := Input{Conversation: "Dana", SaveRequests: true, Now: time.Now(), History: []Msg{{FromMe: false, Text: "run is still on at 6"}}}
	d, err := Generate(context.Background(), "k", []string{"w/double:free", "w/good:free"}, in)
	if err != nil {
		t.Fatalf("expected good model to win over doubled reply, got err=%v", err)
	}
	if d.Text != "Sounds good, see you at 6." {
		t.Fatalf("got %q, want clean non-doubled reply", d.Text)
	}
}

func TestSystemPromptHasNoPetNameList(t *testing.T) {
	sys := strings.ToLower(SystemPrompt("", false, false))
	for _, w := range []string{"babe", "baby", "hun", "sweetie", "bun bun"} {
		if strings.Contains(sys, w) {
			t.Errorf("SystemPrompt still lists pet name %q:\n%s", w, sys)
		}
	}
}

func TestFindEchoIgnoresCommonChattyThreeWordRun(t *testing.T) {
	now := time.Now()
	in := Input{
		Conversation: "Sam",
		Now:          now,
		History: []Msg{
			{FromMe: false, Text: "going to grab lunch soon", At: now.Add(-40 * time.Minute)},
			{FromMe: true, Text: "nice I am going to check out the market", At: now.Add(-38 * time.Minute)},
			{FromMe: false, Text: "cool are you going to bike there?", At: now.Add(-30 * time.Minute)},
			{FromMe: true, Text: "maybe later going to finish work first", At: now.Add(-25 * time.Minute)},
			{FromMe: false, Text: "want dinner tonight?", At: now.Add(-1 * time.Minute)},
		},
	}
	// "going to finish" shares a non-common word ("finish"), so it IS an echo;
	// "going to check" shares only words appearing in 2+ messages if "check" appeared twice;
	// "going to grab" has "going" and "to" common, "grab" unique to them.
	if got := FindEcho("yeah I am going to grab tacos after", in); got != "" {
		// Note: "going to" is only 2 words; test a 3-word all-common run specifically:
		t.Fatalf("unexpected echo on normal reply: %q", got)
	}
	in.History = append(in.History,
		Msg{FromMe: false, Text: "yeah I want to eat right now", At: now.Add(-10 * time.Minute)},
		Msg{FromMe: true, Text: "yeah going to eat right after", At: now.Add(-5 * time.Minute)},
		Msg{FromMe: false, Text: "what about later?", At: now.Add(-2 * time.Minute)},
	)
	// "going" (3 msgs), "to" (5 msgs), and "eat" (2 msgs) are all in common; the draft has extra words.
	if got := FindEcho("going to eat pasta at 7", in); got != "" {
		t.Fatalf("expected all-common 3-word run to be ignored, got %q", got)
	}
	// Distinct 3-word run with a unique word ("finish") MUST still be caught as an echo.
	if got := FindEcho("yeah probably finish work first tonight", in); got == "" {
		t.Fatal("expected distinctive 3-word run 'finish work first' to be caught by FindEcho")
	}
}

func TestBackupCheckGetsLargerHistoryCapThanWriter(t *testing.T) {
	if backupCheckHistoryChars <= backupHistoryChars || backupCheckStretchChars <= backupStretchChars {
		t.Fatalf("expected backup checker caps (%d/%d) > writer caps (%d/%d)", backupCheckHistoryChars, backupCheckStretchChars, backupHistoryChars, backupStretchChars)
	}
	if googleBackupHistoryChars <= backupCheckHistoryChars {
		t.Fatalf("expected google caps (%d) > groq check caps (%d)", googleBackupHistoryChars, backupCheckHistoryChars)
	}
}

func TestSameChat400RefreshesStrikeWindow(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	const m = "m/window:free"
	errA := &providerErr{status: 400, msg: "HTTP 400: Provider returned error", chatSig: "chat-a"}
	noteFailure(m, errA)
	// Simulate 14 minutes passing (still inside the 15-minute window).
	healthMu.Lock()
	oldTime := time.Now().Add(-14 * time.Minute)
	modelHealth.last400At[m] = oldTime
	healthMu.Unlock()
	// A repeat 400 on the same chat must refresh last400At without benching globally yet.
	noteFailure(m, errA)
	healthMu.Lock()
	refreshed := modelHealth.last400At[m]
	_, benched := modelHealth.cooldownUntil[m]
	healthMu.Unlock()
	if !refreshed.After(oldTime) {
		t.Fatalf("same-chat 400 did not refresh last400At: old=%v got=%v", oldTime, refreshed)
	}
	if benched {
		t.Fatal("same-chat 400 must not bench globally")
	}
}

func TestAllUpstream400DetailNeverLeaksProviderMessage(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	const secret = "SECRET_PRIVATE_CHAT_LINE_XYZ"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(400)
		_, _ = fmt.Fprintf(w, `{"error":{"message":"Provider returned error echoing %s"}}`, secret)
	}))
	defer srv.Close()
	oldURL := endpointURL
	endpointURL = srv.URL
	t.Cleanup(func() { endpointURL = oldURL })

	in := Input{Conversation: "Sam", Now: time.Now(), History: []Msg{{FromMe: false, Text: secret}}}
	_, err := Generate(context.Background(), "or-key", []string{"m/one:free"}, in)
	var f *Failure
	if !errors.As(err, &f) {
		t.Fatalf("expected *Failure, got %T (%v)", err, err)
	}
	if strings.Contains(f.Detail, secret) || strings.Contains(f.LogText(), secret) || strings.Contains(LogSafe(f), secret) {
		t.Fatalf("provider error message leaked private chat text into Failure detail/log: detail=%q log=%q", f.Detail, f.LogText())
	}
}
