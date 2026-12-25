package ai

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"
)

var testZone = time.FixedZone("TEST", 8*3600)

func at(h, m int) time.Time { return time.Date(2026, 12, 21, h, m, 0, 0, testZone) }

// What the person reads, for every way a draft can fail, word for word. The pop-up pictures
// (App/AI/AICardCheck.swift) must show these same words.
func TestFailureWords(t *testing.T) {
	groqOut := errors.New("HTTP 429: Rate limit reached on requests per day (RPD): Limit 100, Used 100 [retry after 600s]")
	googleOut := errors.New("HTTP 429: You exceeded your current quota (limit per day) [retry after 43201s]")
	busy := errors.New("HTTP 503: This model is currently experiencing high demand.")
	refused := errors.New("HTTP 401: Invalid API Key")
	cases := []struct {
		name  string
		now   time.Time
		out   bool
		tries gatherError
		text  string
		retry time.Time
		key   bool
		shown bool
	}{
		{"backups busy", at(3, 10), true, gatherError{{model: "groq:openai/gpt-oss-120b", err: groqOut}, {model: "google:gemma-4-31b-it", err: busy}},
			"OpenRouter's free AI requests for today are used up, and the backups are busy. They should answer again at 3:12 AM.", at(3, 12), false, true},
		{"everything used up", at(3, 0), true, gatherError{{model: "groq:openai/gpt-oss-120b", err: groqOut}, {model: "google:gemma-4-31b-it", err: googleOut}},
			"All the free AI requests are used up for now. The next one can be used at 3:10 AM.", at(3, 10), false, true},
		{"OpenRouter back before the backups", at(7, 58), true, gatherError{{model: "groq:openai/gpt-oss-120b", err: groqOut}, {model: "google:gemma-4-31b-it", err: googleOut}},
			"All the free AI requests for today are used up. They come back at 8:00 AM.", at(8, 0), false, false},
		{"used up in the evening", at(21, 0), true, gatherError{{model: "google:gemma-4-31b-it", err: errors.New("HTTP 429: quota (limit per day) [retry after 68400s]")}},
			"All the free AI requests for today are used up. They come back at 8:00 AM on Tuesday.", at(32, 0), false, false},
		{"backup key refused", at(3, 0), true, gatherError{{model: "groq:openai/gpt-oss-120b", err: refused}},
			"OpenRouter's free AI requests for today are used up until 8:00 AM, and Groq refused its key. Check it in Settings → AI.", at(8, 0), true, false},
		{"one key refused, the other used up", at(3, 0), true, gatherError{{model: "groq:openai/gpt-oss-120b", err: refused}, {model: "google:gemma-4-31b-it", err: googleOut}},
			"All the free AI requests for today are used up. They come back at 8:00 AM. Groq refused its key: replace it in Settings → AI.", at(8, 0), true, false},
		{"OpenRouter busy", at(3, 8), false, gatherError{{model: "a/b:free", err: errors.New("HTTP 429: rate-limited upstream")}},
			"The free AI models are busy. They should answer again at 3:11 AM.", at(3, 11), false, true},
		{"offline", at(10, 0), false, gatherError{{model: "a/b:free", err: errors.New("dial tcp: lookup openrouter.ai: no such host")}},
			"The AI couldn't be reached. Check your internet connection.", at(10, 2), false, false},
		{"connection dropped mid-answer", at(10, 0), false, gatherError{{model: "a/b:free", err: fmt.Errorf("read body: %w", io.ErrUnexpectedEOF)}},
			"The AI couldn't be reached. Check your internet connection.", at(10, 2), false, false},
		{"connection reset", at(10, 0), false, gatherError{{model: "a/b:free", err: errors.New("Post \"https://openrouter.ai/api/v1/chat/completions\": read tcp 10.0.0.2:5512->1.2.3.4:443: read: connection reset by peer")}},
			"The AI couldn't be reached. Check your internet connection.", at(10, 2), false, false},
		{"403 from a blocked network", at(10, 0), false, gatherError{{model: "groq:openai/gpt-oss-120b", err: errors.New("HTTP 403: Access denied. Please check your network settings.")}},
			"No AI model could write this draft: it refuses requests from this network or account (a VPN can cause this).", time.Time{}, false, false},
		{"chat too long", at(10, 0), false, gatherError{{model: "a/b:free", err: errors.New("HTTP 413: Request too large for model")}},
			"No AI model could write this draft: this chat is too long for it.", time.Time{}, false, false},
		{"models gone", at(10, 0), false, gatherError{{model: "a/b:free", err: errors.New("HTTP 404: The model `a/b` does not exist or you do not have access to it")}},
			"No AI model could write this draft: the chosen models aren't offered any more. Choose others in Settings → AI.", time.Time{}, true, false},
		{"one limit for the day, others resting a moment", at(3, 41), true, gatherError{{model: "groq:qwen/qwen3.8-27b", err: errors.New("HTTP 429: requests per day (RPD): Limit 100 [retry after 80000s]")},
			{model: "groq:openai/gpt-oss-120b", err: errors.New("HTTP 429: tokens per minute (TPM)"), until: at(3, 41).Add(20 * time.Second)}},
			"OpenRouter's free AI requests for today are used up, and the backups are busy. They should answer again at 3:42 AM.", at(3, 42), false, false},
		{"useless answers", at(10, 0), false, gatherError{{model: "a/b:free", err: errors.New("copied a message already in the chat")}},
			"The AI's answers couldn't be used: they only repeated a message already in the chat. Ask for a new draft to try again.", time.Time{}, false, false},
	}
	pictures, err := os.ReadFile("../../../App/AI/AICardCheck.swift")
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range cases {
		err := plainFailure(c.tries, c.out, c.now)
		var f *Failure
		if !errors.As(err, &f) {
			t.Fatalf("%s: %v", c.name, err)
		}
		if f.Text != c.text || !f.RetryAt.Equal(c.retry) || f.NeedsKey != c.key {
			t.Errorf("%s:\n got %q retry %v key %v\nwant %q retry %v key %v", c.name, f.Text, f.RetryAt, f.NeedsKey, c.text, c.retry, c.key)
		}
		if f.Reason == "" || strings.Contains(f.Reason, "again at") || strings.Contains(f.Reason, "come back at") || strings.Contains(f.Reason, "is free at") {
			t.Errorf("%s: the reason still has a time in it: %q", c.name, f.Reason)
		}
		if f.Detail == "" {
			t.Errorf("%s: nothing for the log", c.name)
		}
		// The app turns "They should answer again at X." into "Frequency tries again at X." when the
		// engine retries (AIDrafts.failed): the pictures show it that way.
		shown := regexp.MustCompile(`They should answer again at ([^.]+)\.`).ReplaceAllString(c.text, "Frequency tries again at $1.")
		if c.shown && !strings.Contains(string(pictures), shown) {
			t.Errorf("%s: the pop-up pictures don't show %q", c.name, shown)
		}
	}
	if f := plainFailure(fmt.Errorf("%w: it ignores their question", errNoFit), true, at(3, 0)); f.Error() != "No draft fits this moment: it ignores their question. Ask for a new draft to try again." {
		t.Errorf("no fit: %q", f)
	}
	// The check's words describe the chat: on the card, never in a log.
	var nf *Failure
	if errors.As(plainFailure(fmt.Errorf("%w: it ignores that Maya's flight was cancelled", errNoFit), true, at(3, 0)), &nf); nf == nil || !nf.Private || strings.Contains(nf.LogText(), "Maya") {
		t.Errorf("the check's words reach the log: %+v", nf)
	}
	if s := LogSafe(fmt.Errorf("%w: it ignores that Maya's flight was cancelled", errNoFit)); strings.Contains(s, "Maya") {
		t.Errorf("LogSafe lets the check's words through: %q", s)
	}
	var slow *Failure
	if errors.As(tookTooLong(fmt.Errorf("%w: it ignores that Maya's flight was cancelled", errNoFit)), &slow); slow == nil || strings.Contains(slow.Detail+slow.LogText(), "Maya") {
		t.Errorf("the check's words reach the log through a slow draft: %+v", slow)
	}
	var plain *Failure
	if errors.As(plainFailure(gatherError{{model: "a/b:free", err: errors.New("429 rate limited")}}, false, at(3, 0)), &plain); plain == nil || plain.Private || plain.LogText() != plain.Text {
		t.Errorf("an ordinary failure is hidden from the log: %+v", plain)
	}
	noKeys := openRouterOutMessage(at(3, 0)) + ". Add a free Groq or Google key to keep getting drafts."
	if !strings.Contains(string(pictures), noKeys) {
		t.Errorf("the pop-up pictures don't show %q", noKeys)
	}
}

// OpenRouter is asked again the moment its free requests are back, not up to 15 minutes later.
func TestOpenRouterRestEndsAtTheReset(t *testing.T) {
	if d := openRouterRest(at(7, 50)); d != 10*time.Minute {
		t.Fatalf("at 7:50 it rests %s, past the 8:00 reset", d)
	}
	if d := openRouterRest(at(8, 0)); d != keyCooldown {
		t.Fatalf("at 8:00 it rests %s", d)
	}
}

// Google names the daily limit only in the error's details (the documented google.rpc shapes).
func TestGoogleDailyLimitIsReadFromTheDetails(t *testing.T) {
	body := `[{"error":{"code":429,"message":"You exceeded your current quota, please check your plan and billing details.","status":"RESOURCE_EXHAUSTED","details":[
	 {"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaMetric":"generativelanguage.googleapis.com/generate_content_free_tier_requests","quotaId":"%QUOTA%","quotaValue":"100"}]},
	 {"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"36.5s"}]}}]`
	quota := "GenerateRequestsPerDayPerProjectPerModel-FreeTier"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(429)
		_, _ = w.Write([]byte(strings.Replace(body, "%QUOTA%", quota, 1)))
	}))
	defer srv.Close()
	old := *backupProviders["google"]
	backupProviders["google"].url = srv.URL
	_ = SetBackupKey("google", "k")
	t.Cleanup(func() { *backupProviders["google"] = old; _ = SetBackupKey("google", "") })
	ask := func() error {
		_, err := CompleteBackup(context.Background(), "google:gemma-4-31b-it", []map[string]string{{"role": "user", "content": "hi"}}, 50)
		return err
	}
	err := ask()
	d, _ := cooldownFor(err)
	if !isDailyCap(err) || d < time.Minute || d > 25*time.Hour {
		t.Fatalf("daily limit read as %v, rests %s", err, d)
	}
	if la, e := time.LoadLocation("America/Los_Angeles"); e != nil || time.Now().Add(d+time.Second).In(la).Hour() != 0 {
		t.Fatalf("rests until %s, not midnight Pacific", time.Now().Add(d))
	}
	quota = "GenerateRequestsPerMinutePerProjectPerModel-FreeTier"
	err = ask()
	if d, _ := cooldownFor(err); isDailyCap(err) || d != 36*time.Second {
		t.Fatalf("minute limit read as %v, rests %s", err, d)
	}
}

// A model resting for seconds counts for "when can a draft be written", although nobody asked it.
func TestRestingModelsCountForTheRetryTime(t *testing.T) {
	r := &threeRouters{
		or: func(string, bool) (int, string) { return 429, orDailyLimit },
		groq: func(string, bool) (int, string) {
			return 429, `{"error":{"message":"Rate limit reached on requests per day (RPD): Limit 100, Used 100"}}`
		},
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq")
	for _, m := range []string{"groq:openai/gpt-oss-120b", "groq:openai/gpt-oss-20b"} {
		noteFailure(m, errors.New("HTTP 429: tokens per minute (TPM) [retry after 20s]"))
	}
	_, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	var f *Failure
	if !errors.As(err, &f) || time.Until(f.RetryAt) > 2*time.Minute || strings.Contains(f.Text, "All the free") {
		t.Fatalf("two models rest for 20 seconds, yet: %+v", f)
	}
}

// Words for the note beside a draft: no model names, no provider errors.
func TestSkippedWords(t *testing.T) {
	busy := modelFail{model: "z-ai/glm-5.3:free", err: errors.New("HTTP 503: overloaded")}
	junk := modelFail{model: "z-ai/glm-5.3:free", err: errors.New("verdict judged no draft")}
	for want, err := range map[string]error{
		"the AI that checks drafts was busy":               gatherError{busy, junk},
		"the AI that checks drafts gave no usable answer":  gatherError{junk},
		"OpenRouter's free requests for today are used up": errCheckLimit,
	} {
		if got := skippedWords(err); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}
}

// Only models that cost nothing are ever sent to OpenRouter, whatever Settings or an old config says.
func TestNothingThatCostsMoney(t *testing.T) {
	real := "https://openrouter.ai/api/v1/chat/completions"
	for m, free := range map[string]bool{"z-ai/glm-5.3:free": true, "openrouter/free": true, "openai/gpt-5": false, "openrouter/auto": false, ":free": false, "": false, "groq:openai/gpt-oss-120b": false, "x:free ": true} {
		if IsFreeModel(m) != free || chargeable(real, m) == free {
			t.Errorf("%q free = %v", m, IsFreeModel(m))
		}
	}
	for _, l := range [][]string{DefaultConfig().Models, DefaultCheckModels, VisionModels} {
		if err := CheckModelIDs(l); err != nil {
			t.Error(err)
		}
	}
	if err := CheckModelIDs([]string{"z-ai/glm-5.3:free", "", "openai/gpt-5"}); err == nil || !strings.Contains(err.Error(), "openai/gpt-5") {
		t.Errorf("a paid model was accepted: %v", err)
	}
	old := endpointURL
	defer func() { endpointURL = old }()
	endpointURL = real
	if got := freeOnly([]string{"openai/gpt-5", "groq:openai/gpt-oss-120b", "a/b:free"}, nil); len(got) != 1 || got[0] != "a/b:free" {
		t.Errorf("kept %q", got)
	}
	if got := freeOnly([]string{"openai/gpt-5"}, []string{"d:free"}); len(got) != 1 || got[0] != "d:free" {
		t.Errorf("nothing free chosen: %q", got)
	}
	// The iPhone asks OpenRouter itself: it is only ever given free models.
	if got := FreeModels([]string{"openai/gpt-5", " a/b:free", "groq:openai/gpt-oss-120b", "openrouter/auto"}); len(got) != 1 || got[0] != "a/b:free" {
		t.Errorf("the phone gets %q", got)
	}
	if got := FreeModels([]string{"openai/gpt-5"}); CheckModelIDs(got) != nil || len(got) == 0 {
		t.Errorf("nothing free for the phone: %q", got)
	}
	if _, _, err := completeOnce(context.Background(), "k", "openai/gpt-5", nil, reasoningNone, draftCall); !errors.Is(err, errNotFree) {
		t.Errorf("a paid model reached OpenRouter: %v", err)
	}
}

// Only OpenRouter's own word for "used up for the day", or its own count, starts the backups.
func TestOnlyARealDayLimitStartsTheBackups(t *testing.T) {
	old := allowance
	defer func() { allowance = old }()
	asked, left, known := 0, 900, true
	allowance = func(context.Context, string) (int, int, bool) { asked++; return left, 1000, known }
	ctx := context.Background()
	if !keyIsOut(ctx, "k", errors.New("HTTP 429: Rate limit exceeded: free-models-per-day.")) || asked != 0 {
		t.Fatal("OpenRouter's own words weren't enough")
	}
	loose := errors.New("HTTP 429: the provider's quota is used up, add credits")
	if keyIsOut(ctx, "k", loose) || asked != 1 {
		t.Fatal("a provider's quota counted as the day's limit with 900 requests left")
	}
	if left = 0; !keyIsOut(ctx, "k", loose) {
		t.Fatal("0 left by OpenRouter's count isn't out")
	}
	if known = false; keyIsOut(ctx, "k", loose) {
		t.Fatal("an unknown count was taken for 0")
	}
	if keyIsOut(ctx, "k", errors.New("HTTP 429: rate-limited upstream")) || asked != 3 {
		t.Fatal("an ordinary busy answer was looked into")
	}
}

// A refused key is remembered for Settings until it works or is replaced, also when the other backup
// writes the draft.
func TestRefusedBackupKeyIsKnown(t *testing.T) {
	r := &threeRouters{
		or:     func(string, bool) (int, string) { return 429, orDailyLimit },
		groq:   func(string, bool) (int, string) { return 401, `{"error":{"message":"Invalid API Key"}}` },
		google: okDraft("from google"),
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq", "google")
	d, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Backup != "Google AI Studio" {
		t.Fatalf("draft = %+v err = %v", d, err)
	}
	if p := BackupProblems(); !strings.Contains(p["groq"], "refuses this key") || p["google"] != "" {
		t.Fatalf("problems = %v", p)
	}
	n := r.n("groq")
	if _, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20)); err != nil || r.n("groq") > n+1 {
		t.Fatalf("a refused key is tried over and over: %d more, err %v", r.n("groq")-n, err)
	}
	_ = SetBackupKey("groq", "good-groq")
	if p := BackupProblems(); len(p) != 0 {
		t.Fatalf("a new key still counts as refused: %v", p)
	}
}

// Google turns a bad key down with HTTP 400 and API_KEY_INVALID (its documented reply), not 401.
func TestGoogleBadKeyIsARefusedKey(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(400)
		_, _ = w.Write([]byte(`[{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}]`))
	}))
	defer srv.Close()
	old := *backupProviders["google"]
	backupProviders["google"].url = srv.URL
	_ = SetBackupKey("google", "k")
	t.Cleanup(func() { *backupProviders["google"] = old; _ = SetBackupKey("google", "") })
	_, err := CompleteBackup(context.Background(), "google:gemma-4-31b-it", []map[string]string{{"role": "user", "content": "hi"}}, 50)
	if kindOf(err) != failKey || !strings.Contains(BackupProblems()["google"], "refuses this key") {
		t.Fatalf("err %v read as %v, problems %v", err, kindOf(err), BackupProblems())
	}
	if f := plainFailure(gatherError{{model: "google:gemma-4-31b-it", err: err}}, true, at(3, 0)).(*Failure); !f.NeedsKey || !strings.Contains(f.Text, "Google AI Studio refused its key") {
		t.Fatalf("card says %q", f.Text)
	}
}

// The whole draft ran out of time: plain words, never "context deadline exceeded".
func TestTooLongIsPlain(t *testing.T) {
	stop := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
		case <-stop:
		}
	}))
	defer srv.Close()
	defer close(stop)
	useTestEndpoint(t, srv.URL, time.Second, time.Second, 5*time.Second)
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	_, err := Generate(ctx, "k", []string{"m1"}, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}})
	var f *Failure
	if !errors.As(err, &f) || !strings.Contains(f.Text, "took too long") {
		t.Fatalf("err = %v", err)
	}
}

// A message without labels is never thrown out for its wording: "did you get my reply?" is a real
// text. Whether a bare answer is a message or the model thinking out loud is the check's call, and
// unchecked a bare answer comes after every labeled one.
func TestRealMessagesAreNotMetaTalk(t *testing.T) {
	for _, m := range []string{"I will write you later", "I'll answer when I'm home", "sorry for the late reply", "did you get my reply?", "I need to answer this call, brb"} {
		if read, reply := splitReadReply(m); reply != m || read != "" {
			t.Errorf("%q read as the writer's notes", m)
		}
	}
	notes := "The user is saying hi, so I need to reply warmly. hey!"
	js := []judged{
		{candidate: candidate{model: "a:free", text: notes, unlabeled: true}},
		{candidate: candidate{model: "b:free", text: "hey you", rank: 3}},
	}
	if opts := rankJudged(js, Input{Conversation: "Sam", History: []Msg{{Text: "hi"}}}, false); len(opts) == 0 || opts[0].Text != "hey you" || opts[0].Unfit {
		t.Errorf("unchecked, a bare answer came before a labeled one: %+v", opts)
	}
	if !labeled("READ: x\nREPLY: y") || labeled("hey you") {
		t.Error("labels misread")
	}
}
