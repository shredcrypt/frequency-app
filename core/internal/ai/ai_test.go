package ai

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestEnforce(t *testing.T) {
	got := Enforce("haha okay.\nsee you at 2.30... x.com", true, true)
	if got != "haha okay see you at 2.30... x.com" {
		t.Fatalf("got %q", got)
	}
}

func allText(m []map[string]string) string {
	var b strings.Builder
	for _, x := range m {
		b.WriteString(x["role"] + ": " + x["content"] + "\n")
	}
	return b.String()
}

func TestPrompt(t *testing.T) {
	m := buildMessages(Input{Conversation: "Sam", History: []Msg{{FromMe: true, Text: "hey 😊"}, {Text: "wyd"}, {Text: "bored"}}, Style: "lowercase only"})
	// system, then a filler user turn (chats must start with them), my turn, their two lines merged.
	if len(m) != 4 || m[1]["role"] != "user" || m[2]["role"] != "assistant" || m[2]["content"] != "hey 😊" ||
		m[3]["role"] != "user" || m[3]["content"] != "wyd\nbored" || !strings.Contains(m[0]["content"], "lowercase only") {
		t.Fatalf("prompt:\n%s", allText(m))
	}
}

func TestPromptTimes(t *testing.T) {
	now := time.Date(2026, 11, 24, 18, 15, 0, 0, time.Local)
	first := now.Add(-26 * time.Hour)
	last := now.Add(-10 * time.Minute)
	m := buildMessages(Input{
		Conversation: "Sam", Now: now,
		History: []Msg{{FromMe: true, Text: "hey", At: first}, {Text: "you around?", At: last}},
	})
	sys := m[0]["content"]
	for _, want := range []string{"It is now " + now.Format("Mon 2 Jan, 15:04"), "Their last message was sent 10 minutes ago"} {
		if !strings.Contains(sys, want) {
			t.Fatalf("system missing %q:\n%s", want, sys)
		}
	}
	if got := m[len(m)-1]["content"]; got != "(a day later) you around?" {
		t.Fatalf("gap mark: %q", got)
	}
	// No turn carries a time stamp or a name label the model could copy.
	for _, x := range m[1:] {
		if strings.Contains(x["content"], "Me:") || strings.Contains(x["content"], "[") {
			t.Fatalf("turn has a label or stamp: %q", x["content"])
		}
	}
}

func TestPromptEndsWithTheirTurn(t *testing.T) {
	m := buildMessages(Input{Conversation: "Sam", History: []Msg{{Text: "hi"}, {FromMe: true, Text: "hey"}}})
	if m[len(m)-1]["role"] != "user" || m[len(m)-2]["content"] != "hey" {
		t.Fatalf("turns:\n%s", allText(m))
	}
	g := buildMessages(Input{Conversation: "Crew", IsGroup: true, History: []Msg{{Sender: "Ana", Text: "who's in"}, {Sender: "Bo", Text: "me"}}})
	if g[len(g)-1]["content"] != "Ana: who's in\nBo: me" {
		t.Fatalf("group turn: %q", g[len(g)-1]["content"])
	}
}

func TestCleanDraftStripsTranscriptFormat(t *testing.T) {
	in := Input{Conversation: "Andrea", History: []Msg{{Text: "hi"}}}
	for raw, want := range map[string]string{
		"[Sat 19 Dec, 08:16] Me: oh no not again": "oh no not again",
		"Me: haha same":                 "haha same",
		"[08:16] haha same":             "haha same",
		"(2 hours later) lol yes":       "lol yes",
		"(Sat 19 Dec, 08:16) Me: ok":    "ok",
		"\"oh no not again\"":           "oh no not again",
		"Reply: sounds good":            "sounds good",
		"haha true\nAndrea: right??":    "haha true",
		"Me: first one\nMe: second one": "first one",
		"[Sat 19 Dec, 08:16] Me: oh no\n[Sat 19 Dec, 08:17] Andrea: what": "oh no",
		"(today was wild) lol": "(today was wild) lol",
		"<3 love that":         "<3 love that",
		"10:30 works for me":   "10:30 works for me",
		"You: got this":        "You: got this",
	} {
		if got := cleanDraft(raw, in); got != want {
			t.Errorf("cleanDraft(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestScorePrefersMyLengthAndVoice(t *testing.T) {
	in := Input{Conversation: "Sam", History: []Msg{
		{FromMe: true, Text: "lol same"}, {FromMe: true, Text: "nah im good"}, {FromMe: true, Text: "wait really"},
		{FromMe: true, Text: "haha yeah"}, {Text: "my sister is driving me insane"},
	}}
	short := "oh no what did she do now"
	long := "Oh no, that sounds really tough! I'm here for you if you ever want to talk about it, sisters can be a lot sometimes 😊"
	echo := "nah im good"
	if scoreDraft(short, in) <= scoreDraft(long, in) || scoreDraft(short, in) <= scoreDraft(echo, in) {
		t.Fatalf("scores short=%v long=%v echo=%v", scoreDraft(short, in), scoreDraft(long, in), scoreDraft(echo, in))
	}
	// scoreWording uses zero hard-coded phrase or pet-name lists (dynamic checker owns those).
	if s := scoreWording("aw babe what happened", in); s != 0 {
		t.Fatalf("expected no hard-coded pet-name penalty, got %v", s)
	}
	if s := scoreWording("i'm here for you", in); s != 0 {
		t.Fatalf("expected no hard-coded phrase penalty, got %v", s)
	}
	opts := rankOptions([]candidate{{model: "a", text: long, rank: 0}, {model: "b", text: short, rank: 1}, {model: "c", text: short + "!", rank: 2}}, in)
	if len(opts) != 2 || opts[0].Text != short || opts[0].Model != "b" {
		t.Fatalf("options = %+v", opts)
	}
}

func TestDefaultModelsAndMigration(t *testing.T) {
	want := []string{
		"z-ai/glm-5.3:free",
		"google/gemma-4-31b-it:free",
		"nvidia/nemotron-3.5-super-vl:free",
		"nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
		"recursive/flint-v1.1:free",
		"google/gemma-4-26b-a4b-it:free",
	}
	def := DefaultConfig().Models
	if strings.Join(def, ",") != strings.Join(want, ",") || DefaultConfig().Context != 50 {
		t.Fatalf("defaults = %v", def)
	}
	for _, old := range [][]string{
		{"particle-ai/particle-1:free", "baidu/ernie-5.5-flash-preview:free", "nvidia/nemotron-3-ultra-550b-a55b:free"},
		{"nvidia/nemotron-3.5-lightning:free", "google/gemma-4-31b-it:free", "nvidia/nemotron-3.5-super-vl:free"},
		{"nvidia/nemotron-3.5-super-vl:free", "google/gemma-4-26b-a4b-it:free", "nvidia/nemotron-3.5-lightning:free"},
		{"nvidia/nemotron-3.5-lightning:free"},
		{"nvidia/nemotron-3.5-super-vl:free", "google/gemma-4-26b-a4b-it:free", "nvidia/nemotron-3-ultra-550b-a55b:free", "google/gemma-4-31b-it:free"},
		{"z-ai/glm-5.3:free", "google/gemma-4-31b-it:free", "nvidia/nemotron-3-ultra-550b-a55b:free", "nvidia/nemotron-3.5-super-vl:free", "google/gemma-4-26b-a4b-it:free"},
		nil,
	} {
		got, changed := MigrateRetiredModels(old)
		if !changed || strings.Join(got, ",") != strings.Join(want, ",") {
			t.Fatalf("migrate %v: changed=%v got=%v", old, changed, got)
		}
	}
	// The current list and custom picks are kept as they are.
	for _, keep := range [][]string{want, {"google/gemma-4-26b-a4b-it:free", "recursive/flint-v1.1:free"}} {
		if got, changed := MigrateRetiredModels(keep); changed || strings.Join(got, ",") != strings.Join(keep, ",") {
			t.Fatalf("kept %v: changed=%v got=%v", keep, changed, got)
		}
	}
}

func TestPromptVoiceFeedbackAndTone(t *testing.T) {
	sys := SystemPrompt("lowercase only", false, false)
	if strings.Contains(sys, "Vary openers, pet names") {
		t.Fatal("system prompt still tells the model to invent pet names")
	}
	for _, want := range []string{
		`No pet names or nicknames unless "Me" already uses that exact word with this person.`,
		`Mirror "Me"'s exact word count, casing, punctuation, slang, and emoji frequency`,
		"when each message was sent",
	} {
		if !strings.Contains(sys, want) {
			t.Fatalf("system prompt missing %q", want)
		}
	}
	var fb []FeedbackPair
	for i := 0; i < 5; i++ {
		fb = append(fb, FeedbackPair{Drafted: strings.Repeat("d", i+1), Sent: strings.Repeat("s", i+1)})
	}
	m := buildMessages(Input{
		Conversation: "Sam",
		MySamples:    []string{"ok", "Hey there", "yo 😊"},
		Feedback:     fb,
		Tone:         "shorter",
		CurrentDraft: "this is way too long",
		History:      []Msg{{FromMe: true, Text: "ok"}, {Text: "wyd"}},
	})
	u := m[0]["content"]
	if !strings.Contains(u, "My voice with this person (observed stats: word count p25–p75 1–2, median 2, lowercase 92%, emoji in 33% of my messages).") {
		t.Fatalf("voice stats missing:\n%s", u)
	}
	// Older voice samples must never be quoted verbatim into the writer prompt (numeric stats only).
	for _, sample := range []string{"- \"ok\"", "- \"Hey there\"", "- \"yo 😊\""} {
		if strings.Contains(u, sample) {
			t.Fatalf("voice sample %s leaked verbatim into writer prompt:\n%s", sample, u)
		}
	}
	// Unrelated feedback pairs must never be echoed verbatim into the writer prompt.
	if strings.Contains(u, "How I changed earlier drafts") || strings.Contains(u, "Rejected:") {
		t.Fatalf("feedback pairs leaked into writer prompt:\n%s", u)
	}
	var many []string
	for i := 0; i < 13; i++ {
		many = append(many, strings.Repeat("m", i+1))
	}
	capped := buildMessages(Input{Conversation: "Sam", MySamples: many, History: []Msg{{Text: "hi"}}})[0]["content"]
	if strings.Contains(capped, "- "+strconvQuote(strings.Repeat("m", 3))) {
		t.Fatalf("short-chat writer prompt must not quote MySamples verbatim:\n%s", capped)
	}
	if !strings.Contains(u, "Rewrite the current draft shorter:") || !strings.Contains(u, `Current draft to rewrite: "this is way too long"`) {
		t.Fatalf("tone guidance missing:\n%s", u)
	}
}

func TestCleanStripsThinkBlocks(t *testing.T) {
	if got := clean("<think>secret plan</think>hey"); got != "hey" {
		t.Fatalf("got %q", got)
	}
	if got := clean("before</think>after"); got != "after" {
		t.Fatalf("got %q", got)
	}
	if got := clean("<think>cut off mid thought without closing tag"); got != "" {
		t.Fatalf("unclosed think leaked: %q", got)
	}
	if got := clean("hey there <think>cut off"); got != "hey there" {
		t.Fatalf("trailing unclosed think: %q", got)
	}
	if got := clean("<THINK>upper</THINK>ok"); got != "ok" {
		t.Fatalf("uppercase think: %q", got)
	}
}

func TestCooldownRankAndEMA(t *testing.T) {
	resetAIRuntime()
	t.Cleanup(resetAIRuntime)
	noteFailure("slow", errors.New("HTTP 429: rate limit"))
	noteFailure("down", errors.New("HTTP 503: unavailable"))
	noteFailure("blank", errors.New("empty reply"))
	noteFailure("dead", errors.New("HTTP 404: no endpoints found"))
	noteFailure("auth", errors.New("HTTP 401: bad key"))
	noteFailure("genword", errors.New("HTTP 400: model failed to generate"))
	healthMu.Lock()
	_, authCooled := modelHealth.cooldownUntil["auth"]
	_, genWordCooled := modelHealth.cooldownUntil["genword"]
	slowLeft := time.Until(modelHealth.cooldownUntil["slow"])
	downLeft := time.Until(modelHealth.cooldownUntil["down"])
	blankLeft := time.Until(modelHealth.cooldownUntil["blank"])
	deadLeft := time.Until(modelHealth.cooldownUntil["dead"])
	healthMu.Unlock()
	if authCooled {
		t.Fatal("a key error should not cool the model")
	}
	if genWordCooled {
		t.Fatal(`"generate" must not match "rate" cooldown`)
	}
	if sr := shortReason("model failed to generate"); sr == "busy" {
		t.Fatalf(`shortReason("failed to generate") = %q, must not be busy`, sr)
	}
	if deadLeft < 29*time.Minute || deadLeft > 30*time.Minute+time.Second {
		t.Fatalf("404/no endpoints cooldown = %v, want about 30m", deadLeft)
	}
	if slowLeft < 150*time.Second || slowLeft > 3*time.Minute+time.Second {
		t.Fatalf("429 cooldown = %v, want about 3m", slowLeft)
	}
	if downLeft < 90*time.Second || downLeft > 2*time.Minute+time.Second {
		t.Fatalf("5xx cooldown = %v, want about 2m", downLeft)
	}
	if blankLeft < 90*time.Second || blankLeft > 2*time.Minute+time.Second {
		t.Fatalf("empty reply cooldown = %v, want about 2m", blankLeft)
	}
	noteSuccess("down", 100)
	noteSuccess("down", 200)
	healthMu.Lock()
	_, still := modelHealth.cooldownUntil["down"]
	ema := modelHealth.emaMs["down"]
	healthMu.Unlock()
	if still {
		t.Fatal("success should clear the cooldown")
	}
	if ema < 129 || ema > 131 {
		t.Fatalf("ema = %v, want 130", ema)
	}
	now := time.Now()
	healthMu.Lock()
	modelHealth.cooldownUntil["a"] = now.Add(time.Minute)
	healthMu.Unlock()
	got := rankModels([]string{"a", "b", "c"}, now)
	want := []string{"b", "c", safetyNet}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("rank skipping cooled = %v, want %v", got, want)
	}
	// After cooldown expires, "a" returns to its original position.
	expired := rankModels([]string{"a", "b", "c"}, now.Add(2*time.Minute))
	wantExpired := []string{"a", "b", "c", safetyNet}
	if strings.Join(expired, ",") != strings.Join(wantExpired, ",") {
		t.Fatalf("rank after expiry = %v, want %v", expired, wantExpired)
	}
	// When every model including safetyNet is cooling, fall back to cooled list.
	healthMu.Lock()
	modelHealth.cooldownUntil[safetyNet] = now.Add(time.Minute)
	healthMu.Unlock()
	allCooled := rankModels([]string{"a"}, now)
	if strings.Join(allCooled, ",") != "a,"+safetyNet {
		t.Fatalf("rank all cooled = %v", allCooled)
	}
}

func useTestEndpoint(t *testing.T, url string, d1, d2, attempt time.Duration) {
	t.Helper()
	_ = d2
	oldURL, oldGrace, oldA, oldCheck := endpointURL, graceAfterFirst, attemptTimeout, DefaultCheckModels
	oldReserve, oldBudget := finishReserve, checkBudget
	finishReserve = 20 * time.Millisecond
	endpointURL = url
	graceAfterFirst = d1
	attemptTimeout = attempt
	// These tests are about the writers; the checker has its own tests (fit_test.go) and is off
	// here, which is the same path as a checker that is down.
	DefaultCheckModels = nil
	resetAIRuntime()
	t.Cleanup(func() {
		endpointURL, graceAfterFirst, attemptTimeout, DefaultCheckModels = oldURL, oldGrace, oldA, oldCheck
		finishReserve, checkBudget = oldReserve, oldBudget
		resetAIRuntime()
	})
}

func TestHedgeLaunchesNextOnEarlyFailure(t *testing.T) {
	var calls []string
	var mu sync.Mutex
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		mu.Lock()
		calls = append(calls, body["model"].(string))
		mu.Unlock()
		if body["model"] == "bad/model" {
			w.WriteHeader(500)
			_, _ = io.WriteString(w, `{"error":{"message":"down"}}`)
			return
		}
		raw, _ := json.Marshal(body["reasoning"])
		if !strings.Contains(string(raw), `"effort":"none"`) || body["max_tokens"].(float64) != float64(draftCall.maxTokens) || body["temperature"].(float64) != 0.72 {
			t.Errorf("request = %v", body)
		}
		writeReply(w, "hello there")
	}))
	defer srv.Close()
	useTestEndpoint(t, srv.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	start := time.Now()
	d, err := Generate(context.Background(), "key", []string{"bad/model", "good/model"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err != nil {
		t.Fatal(err)
	}
	if d.Text != "hello there" || d.Model != "good/model" {
		t.Fatalf("draft = %+v", d)
	}
	if time.Since(start) > time.Second {
		t.Fatalf("early failure waited %v", time.Since(start))
	}
	mu.Lock()
	defer mu.Unlock()
	sort.Strings(calls)
	if strings.Join(calls, ",") != "bad/model,good/model,"+safetyNet && strings.Join(calls, ",") != "bad/model,good/model" {
		t.Fatalf("calls = %v", calls)
	}
	healthMu.Lock()
	_, cooled := modelHealth.cooldownUntil["bad/model"]
	healthMu.Unlock()
	if !cooled {
		t.Fatal("failed model should be cooling down")
	}
}

func TestHedgeParallelAndCancel(t *testing.T) {
	var slowStarted atomic.Bool
	slowDone := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		if body["model"] == "slow/model" {
			slowStarted.Store(true)
			<-r.Context().Done()
			close(slowDone)
			return
		}
		writeReply(w, "from fast")
	}))
	defer srv.Close()
	useTestEndpoint(t, srv.URL, 40*time.Millisecond, 5*time.Second, 2*time.Second)
	start := time.Now()
	d, err := Generate(context.Background(), "key", []string{"slow/model", "fast/model"}, Input{
		Conversation: "Sam", History: []Msg{{Text: "hi"}}, Tone: "direct", Feedback: []FeedbackPair{{Drafted: "hey there how are you doing today", Sent: "hey"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if d.Text != "from fast" || d.Model != "fast/model" || d.Tone != "direct" || d.FeedbackCount != 1 {
		t.Fatalf("draft = %+v", d)
	}
	if time.Since(start) > time.Second {
		t.Fatalf("race took %v", time.Since(start))
	}
	select {
	case <-slowDone:
	case <-time.After(2 * time.Second):
		t.Fatal("slow request was not cancelled")
	}
	if !slowStarted.Load() {
		t.Fatal("slow model was never started")
	}
}

func TestRaceCapsAtFour(t *testing.T) {
	var seen []string
	var mu sync.Mutex
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		mu.Lock()
		seen = append(seen, body["model"].(string))
		mu.Unlock()
		w.WriteHeader(500)
		_, _ = io.WriteString(w, `{"error":{"message":"down"}}`)
	}))
	defer srv.Close()
	useTestEndpoint(t, srv.URL, 5*time.Second, 5*time.Second, time.Second)
	_, err := Generate(context.Background(), "key", []string{"m1", "m2", "m3", "m4", "m5", "m6", "m7"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err == nil {
		t.Fatal("expected every model to fail")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(seen) != maxRaceCandidates {
		t.Fatalf("started %d models (%v), want %d", len(seen), seen, maxRaceCandidates)
	}
	// The last two are started together after failures, so they may arrive in either order.
	if !slices.Contains(seen[len(seen)-2:], safetyNet) || slices.Contains(seen, "m6") {
		t.Fatalf("expected safetyNet %q kept within the cap in place of m6, got %v", safetyNet, seen)
	}
}

func TestKeyCooldownShortCircuits(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Header.Get("Authorization") == "Bearer other-key" {
			writeReply(w, "fresh key works")
			return
		}
		if true {
			w.WriteHeader(429)
			_, _ = io.WriteString(w, `{"error":{"message":"Rate limit exceeded: free-models-per-day."}}`)
			return
		}
		writeReply(w, "should not run")
	}))
	defer srv.Close()
	useTestEndpoint(t, srv.URL, 5*time.Second, 5*time.Second, 2*time.Second)

	_, err := Generate(context.Background(), "daily-key", []string{"m1", "m2", "m3"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err == nil || !strings.Contains(err.Error(), "used up") {
		t.Fatalf("got err = %v", err)
	}
	time.Sleep(200 * time.Millisecond) // the first wave's other requests may still be landing
	first := calls.Load()
	if first > 3 {
		t.Fatalf("calls = %d, expected only the first wave before the key limit stops it", first)
	}
	// Repeat with the same key must short-circuit with zero network calls.
	_, err = Generate(context.Background(), "daily-key", []string{"m1"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err == nil || calls.Load() != first {
		t.Fatalf("expected short circuit without HTTP call; calls=%d err=%v", calls.Load(), err)
	}
	// A different key is not cooled down.
	d, err := Generate(context.Background(), "other-key", []string{"m1"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err != nil || d.Text != "fresh key works" {
		t.Fatalf("other key failed: d=%+v err=%v", d, err)
	}
}

func TestReasoningAndParentCancelEdgeCases(t *testing.T) {
	// 1. Decode edge cases: reasoning typed part skipped, object decoded, null empty.
	if got := decodeContent([]byte(`[{"type":"reasoning","text":"secret"},{"type":"text","text":"hi"}]`)); got != "hi" {
		t.Fatalf("parts decode = %q", got)
	}
	if got := decodeContent([]byte(`{"type":"text","text":"obj"}`)); got != "obj" {
		t.Fatalf("object decode = %q", got)
	}
	if got := decodeContent([]byte(`null`)); got != "" {
		t.Fatalf("null decode = %q", got)
	}

	// 2. Unrelated 400 ("unsupported parameter: temperature") must NOT mark mandatoryReasoning.
	srvTemp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		w.WriteHeader(400)
		_, _ = io.WriteString(w, `{"error":{"message":"unsupported parameter: temperature"}}`)
	}))
	defer srvTemp.Close()
	useTestEndpoint(t, srvTemp.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	_, err := Generate(context.Background(), "key", []string{"temp/bad"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err == nil {
		t.Fatal("expected 400 error")
	}
	reasoningMu.Lock()
	marked := mandatoryReasoning["temp/bad"]
	reasoningMu.Unlock()
	if marked {
		t.Fatal("unrelated temperature 400 must not set mandatoryReasoning")
	}

	// 2b. Reasoning unsupported 400 omits reasoning field on retry and does not mark mandatory.
	var omitCalls atomic.Int32
	srvOmit := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		c := omitCalls.Add(1)
		if c == 1 {
			w.WriteHeader(400)
			_, _ = io.WriteString(w, `{"error":{"message":"unsupported parameter: reasoning"}}`)
			return
		}
		if _, hasReasoning := body["reasoning"]; hasReasoning {
			t.Errorf("expected omitted reasoning key on retry, got %v", body["reasoning"])
		}
		writeReply(w, "without reasoning")
	}))
	defer srvOmit.Close()
	useTestEndpoint(t, srvOmit.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	dOmit, err := Generate(context.Background(), "key", []string{"omit/model"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err != nil || dOmit.Text != "without reasoning" || omitCalls.Load() != 2 {
		t.Fatalf("omit retry = %+v calls=%d err=%v", dOmit, omitCalls.Load(), err)
	}
	reasoningMu.Lock()
	markedOmit := mandatoryReasoning["omit/model"]
	reasoningMu.Unlock()
	if markedOmit {
		t.Fatal("unsupported reasoning 400 must not set mandatoryReasoning")
	}

	// 3. HTTP 200 empty content with finish_reason="length" retries with minimal reasoning & 1200 tokens.
	var lenCalls atomic.Int32
	srvLen := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		c := lenCalls.Add(1)
		effort := body["reasoning"].(map[string]any)["effort"].(string)
		if c == 1 {
			if effort != "none" {
				t.Errorf("first effort = %s", effort)
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"choices":[{"finish_reason":"length","message":{"content":"<think>exhausted"}}]}`)
			return
		}
		if effort != "minimal" || body["max_tokens"].(float64) != float64(max(1200, draftCall.maxTokens+750)) {
			t.Errorf("retry body = %v", body)
		}
		writeReply(w, "recovered answer")
	}))
	defer srvLen.Close()
	useTestEndpoint(t, srvLen.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"cut/model"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err != nil || d.Text != "recovered answer" || lenCalls.Load() != 2 {
		t.Fatalf("length retry = %+v calls=%d err=%v", d, lenCalls.Load(), err)
	}

	// 4. Parent context cancellation returns ctx.Err() without setting model cooldown.
	started := make(chan struct{})
	srvCancel := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		close(started)
		<-r.Context().Done()
	}))
	defer srvCancel.Close()
	useTestEndpoint(t, srvCancel.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		<-started
		cancel()
	}()
	_, err = Generate(ctx, "key", []string{"slow/cancel"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
	healthMu.Lock()
	_, cooled := modelHealth.cooldownUntil["slow/cancel"]
	healthMu.Unlock()
	if cooled {
		t.Fatal("parent cancellation must not cool the model down")
	}
}

func TestReasoningRetryAndContentParts(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		call := n.Add(1)
		effort := body["reasoning"].(map[string]any)["effort"].(string)
		switch {
		case call == 1:
			if effort != "none" || body["max_tokens"].(float64) != float64(draftCall.maxTokens) {
				t.Errorf("first request = %v", body)
			}
			w.WriteHeader(400)
			_, _ = io.WriteString(w, `{"error":{"message":"reasoning effort cannot be none; mandatory"}}`)
		case call == 2:
			if effort != "minimal" || body["max_tokens"].(float64) != float64(max(1200, draftCall.maxTokens+750)) {
				t.Errorf("retry = %v", body)
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"choices":[{"message":{"content":[{"type":"text","text":"<think>hidden</think>READ: x\nREPLY: hey there"}]}}]}`)
		default:
			if effort != "minimal" {
				t.Errorf("cached request effort = %s", effort)
			}
			writeReply(w, "again")
		}
	}))
	defer srv.Close()
	useTestEndpoint(t, srv.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"needs/reasoning"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err != nil {
		t.Fatal(err)
	}
	if d.Text != "hey there" {
		t.Fatalf("text = %q", d.Text)
	}
	reasoningMu.Lock()
	known := mandatoryReasoning["needs/reasoning"]
	reasoningMu.Unlock()
	if !known {
		t.Fatal("model should be remembered as requiring reasoning")
	}
	d, err = Generate(context.Background(), "key", []string{"needs/reasoning"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	if err != nil {
		t.Fatal(err)
	}
	if d.Text != "again" || n.Load() != 3 {
		t.Fatalf("cached call text=%q calls=%d", d.Text, n.Load())
	}
}

func readBody(t *testing.T, r *http.Request) map[string]any {
	t.Helper()
	var body map[string]any
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil && !errors.Is(err, io.ErrUnexpectedEOF) && r.Context().Err() == nil {
		t.Errorf("body: %v", err) // (cut off: the draft stopped asking this model, which is allowed)
	}
	return body
}

// writeReply answers like a writer model: in the READ/REPLY shape, unless the text already has it
// (checker verdicts are JSON and are sent as they are).
func writeReply(w http.ResponseWriter, text string) {
	if !strings.Contains(strings.ToUpper(text), "REPLY:") && !strings.HasPrefix(strings.TrimSpace(text), "{") && text != "" {
		text = "READ: test\nREPLY: " + text
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"choices": []map[string]any{{"message": map[string]any{"content": text}}},
	})
}

func TestEchoGuard(t *testing.T) {
	in := Input{
		Conversation: "Sam",
		History: []Msg{
			{Text: "what are you up to"},
			{FromMe: true, Text: "just got back from the farmers market, bought way too many peaches"},
			{Text: "lol nice"},
		},
		Feedback: []FeedbackPair{{Drafted: "hey", Sent: "just got back from the farmers market, bought way too many peaches"}},
	}
	u := buildMessages(in)[0]["content"]
	if strings.Contains(u, "How I changed earlier drafts") {
		t.Fatalf("an edit already in the chat must not be shown again:\n%s", u)
	}
	if strings.Contains(u, "Already said by me") {
		t.Fatalf("already-said verbatim list must not poison the writer prompt:\n%s", u)
	}
	for draft, copied := range map[string]bool{
		"haha yeah the farmers market was packed":   true, // 3-word run
		"so many peaches, the market was wild":      true, // 2 unusual words of mine
		"just got back from the farmers market lol": true, // nearly the same message
		"right?? what are you doing later":          false,
		"lol":                                       false,
		"you'd love it there honestly":              false,
	} {
		if got := FindEcho(draft, in) != ""; got != copied {
			t.Errorf("FindEcho(%q) copied=%v, want %v (%q)", draft, got, copied, FindEcho(draft, in))
		}
	}
	// Their own words are fair game: replying about what they said isn't a copy.
	in2 := Input{History: []Msg{{FromMe: true, Text: "peaches market"}, {Text: "the peaches market was closed"}}}
	if e := FindEcho("closed?? the peaches market", in2); e != "" {
		t.Errorf("their words flagged as my echo: %q", e)
	}
}

func TestGenerateRetriesAnEcho(t *testing.T) {
	var mu sync.Mutex
	var prompts []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		msgs := body["messages"].([]any)
		user := msgs[0].(map[string]any)["content"].(string)
		mu.Lock()
		prompts = append(prompts, user)
		n := len(prompts)
		mu.Unlock()
		if n == 1 {
			writeReply(w, "bought way too many peaches lol")
			return
		}
		writeReply(w, "wait what are you doing tonight")
	}))
	defer srv.Close()
	useTestEndpoint(t, srv.URL, 5*time.Second, 5*time.Second, 2*time.Second)
	in := Input{Conversation: "Sam", History: []Msg{
		{FromMe: true, Text: "bought way too many peaches at the market"},
		{Text: "lol nice"},
	}}
	d, err := Generate(context.Background(), "key", []string{"good/model"}, in)
	if err != nil {
		t.Fatal(err)
	}
	if d.Text != "wait what are you doing tonight" || !d.EchoRetried || d.EchoKept || d.Echo == "" {
		t.Fatalf("draft = %+v", d)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(prompts) != 2 || !strings.Contains(prompts[1], "the previous try repeated something I already said") || strings.Contains(prompts[1], "bought way too many peaches lol") {
		t.Fatalf("retry prompt wrong: %d prompts\n%s", len(prompts), prompts[len(prompts)-1])
	}
}
