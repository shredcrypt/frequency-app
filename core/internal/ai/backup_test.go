package ai

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// threeRouters stands in for OpenRouter (/or), Groq (/groq) and Google AI Studio (/google). Each
// handler gets the model asked for and the system prompt; calls are counted per provider.
type threeRouters struct {
	mu     sync.Mutex
	calls  map[string][]string // provider -> models asked, in order
	auth   map[string][]string // provider -> Authorization headers seen
	bodies map[string][]map[string]any
	or     func(model string, check bool) (int, string)
	groq   func(model string, check bool) (int, string)
	google func(model string, check bool) (int, string)
}

func (r *threeRouters) serve(t *testing.T) *httptest.Server {
	t.Helper()
	r.calls, r.auth, r.bodies = map[string][]string{}, map[string][]string{}, map[string][]map[string]any{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		provider := strings.Trim(req.URL.Path, "/")
		provider, _, _ = strings.Cut(provider, "/")
		if req.Method == http.MethodGet { // key test
			if req.Header.Get("Authorization") == "Bearer good-"+provider {
				_, _ = io.WriteString(w, `{"data":[]}`)
				return
			}
			w.WriteHeader(401)
			_, _ = io.WriteString(w, `{"error":{"message":"Invalid API Key"}}`)
			return
		}
		body := readBody(t, req)
		model, _ := body["model"].(string)
		raw, _ := json.Marshal(body["messages"])
		check := strings.Contains(string(raw), checkMarker)
		r.mu.Lock()
		r.calls[provider] = append(r.calls[provider], model)
		r.auth[provider] = append(r.auth[provider], req.Header.Get("Authorization"))
		r.bodies[provider] = append(r.bodies[provider], body)
		r.mu.Unlock()
		var h func(string, bool) (int, string)
		switch provider {
		case "or":
			h = r.or
		case "groq":
			h = r.groq
		case "google":
			h = r.google
		}
		code, text := 500, `{"error":{"message":"no handler"}}`
		if h != nil {
			code, text = h(model, check)
		}
		reply(w, code, text)
	}))
	t.Cleanup(srv.Close)
	return srv
}

func (r *threeRouters) n(provider string) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.calls[provider])
}

// useBackupEndpoints points OpenRouter and both backups at srv, with keys for the given backups.
func useBackupEndpoints(t *testing.T, srv *httptest.Server, keys ...string) {
	t.Helper()
	useFitEndpoint(t, srv.URL+"/or", 2*time.Second)
	old := map[string]backupProvider{}
	for name, p := range backupProviders {
		old[name] = *p
		p.url = srv.URL + "/" + name + "/chat/completions"
		p.modelsURL = srv.URL + "/" + name + "/models"
	}
	for _, k := range keys {
		_ = SetBackupKey(k, "good-"+k)
	}
	t.Cleanup(func() {
		for name, p := range old {
			*backupProviders[name] = p
			_ = SetBackupKey(name, "")
		}
	})
}

const orDailyLimit = `{"error":{"message":"Rate limit exceeded: free-models-per-day. Add 10 credits to unlock 1000 free model requests per day"}}`

func okDraft(text string) func(string, bool) (int, string) {
	return func(_ string, check bool) (int, string) {
		if check {
			return 200, verdictJSON(1, []bool{true, true, true}, nil)
		}
		return 200, "READ: x\nREPLY: " + text
	}
}

// While OpenRouter still has free requests, nothing goes to the backups, even with their keys set.
func TestBackupsUnusedWhileOpenRouterWorks(t *testing.T) {
	r := &threeRouters{or: okDraft("glad he lived lol"), groq: okDraft("from groq"), google: okDraft("from google")}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq", "google")
	for i := 0; i < 3; i++ {
		d, err := Generate(context.Background(), "or-key", []string{"w/a", "w/b"}, longMorning(20))
		if err != nil || d.Text != "glad he lived lol" || d.Backup != "" {
			t.Fatalf("draft = %+v err = %v", d, err)
		}
	}
	// One model failing while OpenRouter still has a working model must not touch backups.
	r.or = func(model string, check bool) (int, string) {
		if check {
			return 200, verdictJSON(1, []bool{true, true, true}, nil)
		}
		if model == "w/a" {
			return 429, `{"error":{"message":"rate-limited upstream"}}`
		}
		return 200, "READ: x\nREPLY: still from openrouter"
	}
	d, err := Generate(context.Background(), "or-key", []string{"w/a", "w/b"}, longMorning(20))
	if err != nil || d.Text != "still from openrouter" || d.Backup != "" {
		t.Fatalf("draft = %+v err = %v", d, err)
	}
	if r.n("groq") != 0 || r.n("google") != 0 {
		t.Fatalf("backups were asked while OpenRouter still answered: groq=%v google=%v", r.calls["groq"], r.calls["google"])
	}
}

// OpenRouter says its free requests are used up: the same draft comes from Groq, says so, and
// each provider only ever sees its own key. Later drafts go straight to the backups without
// asking OpenRouter again until its rest is over.
func TestOpenRouterOutGroqWrites(t *testing.T) {
	r := &threeRouters{
		or:     func(string, bool) (int, string) { return 429, orDailyLimit },
		groq:   okDraft("glad he survived lol"),
		google: okDraft("from google"),
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq", "google")
	d, err := Generate(context.Background(), "or-key", []string{"w/a", "w/b"}, longMorning(20))
	if err != nil || d.Text != "glad he survived lol" {
		t.Fatalf("draft = %q err = %v", d.Text, err)
	}
	if d.Backup != "Groq" || !strings.HasPrefix(d.Model, "groq:") {
		t.Fatalf("backup = %q model = %q", d.Backup, d.Model)
	}
	for p, heads := range r.auth {
		for _, h := range heads {
			want := "Bearer good-" + p
			if p == "or" {
				want = "Bearer or-key"
			}
			if h != want {
				t.Fatalf("%s got Authorization %q", p, h)
			}
		}
	}
	for _, b := range r.bodies["groq"] {
		m, _ := b["model"].(string)
		if strings.Contains(m, "groq:") || b["reasoning"] != nil {
			t.Fatalf("groq got model %q / OpenRouter-only fields %v", m, b)
		}
		if strings.Contains(m, "gpt-oss") && b["include_reasoning"] != false {
			t.Fatalf("gpt-oss asked to return its thinking: %v", b)
		}
	}
	orBefore := r.n("or")
	d, err = Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Backup == "" || r.n("or") != orBefore {
		t.Fatalf("second draft: %+v err=%v; OpenRouter asked again %d times during its rest", d, err, r.n("or")-orBefore)
	}
	// The check ran on a backup too, on its best judge, which isn't the model that wrote it.
	if d.Check == nil || !d.Check.Ran || d.Check.Model != DefaultBackupCheckModels[0] || d.Check.Model == d.Model {
		t.Fatalf("check = %+v", d.Check)
	}

	// Rest over: OpenRouter is asked first again, and answers.
	healthMu.Lock()
	modelHealth.keyCooldownUntil = time.Now().Add(-time.Second)
	healthMu.Unlock()
	r.or = okDraft("back on openrouter")
	d, err = Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Text != "back on openrouter" || d.Backup != "" {
		t.Fatalf("after the rest: %+v err=%v", d, err)
	}
}

// Groq's own daily allowance is used up too: Google writes it, and Groq rests for a long while
// instead of being asked again on every draft.
func TestGroqOutGoogleWrites(t *testing.T) {
	r := &threeRouters{
		or: func(string, bool) (int, string) { return 429, orDailyLimit },
		groq: func(model string, _ bool) (int, string) {
			return 429, fmt.Sprintf(`{"error":{"message":"Rate limit reached for model %s on requests per day (RPD): Limit 100, Used 100, Requested 1."}}`, model)
		},
		google: okDraft("glad he survived lol"),
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq", "google")
	d, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Backup != "Google AI Studio" || !strings.HasPrefix(d.Model, "google:") {
		t.Fatalf("draft = %+v err = %v", d, err)
	}
	groqBefore := r.n("groq")
	if _, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20)); err != nil {
		t.Fatal(err)
	}
	if r.n("groq") != groqBefore {
		t.Fatalf("Groq asked again right after saying its day was used up (%d more)", r.n("groq")-groqBefore)
	}
}

// Without backup keys, or with every backup failing, the reason says when drafts come back and
// what to do, never a bare "limit reached".
func TestOpenRouterOutReasons(t *testing.T) {
	r := &threeRouters{
		or:     func(string, bool) (int, string) { return 429, orDailyLimit },
		groq:   func(string, bool) (int, string) { return 503, `{"error":{"message":"over capacity"}}` },
		google: func(string, bool) (int, string) { return 503, `{"error":{"message":"overloaded"}}` },
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv)
	_, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	back := openRouterBack(time.Now()).Format("3:04 PM")
	var f *Failure
	if !errors.As(err, &f) || !strings.Contains(f.Text, "used up until") || !strings.Contains(f.Text, back) || !f.NeedsKey || !f.RetryAt.Equal(openRouterBack(time.Now())) {
		t.Fatalf("no backup keys: err = %+v", err)
	}
	if r.n("groq")+r.n("google") != 0 {
		t.Fatal("a backup without a key was asked")
	}
	_ = SetBackupKey("groq", "good-groq")
	_ = SetBackupKey("google", "good-google")
	_, err = Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if !errors.As(err, &f) || !strings.Contains(f.Text, "backups are busy") || f.NeedsKey { // (one time only: when the backups answer again)
		t.Fatalf("backups failing: err = %+v", err)
	}
	if wait := time.Until(f.RetryAt); wait < time.Minute || wait > 4*time.Minute || !strings.Contains(f.Text, f.RetryAt.Format("3:04 PM")) {
		t.Fatalf("busy backups answer again in %s: %q", wait, f.Text)
	}
	// No model names in the words for the person; the log gets them.
	if strings.Contains(f.Text, "gpt") || strings.Contains(f.Text, "gemma") || !strings.Contains(f.Detail, "gpt-oss-120b on Groq") || strings.Contains(f.Detail, "good-") {
		t.Fatalf("text %q detail %q", f.Text, f.Detail)
	}
}

// OpenRouter runs out between the writing and the check: a backup checks the OpenRouter drafts.
func TestOpenRouterOutDuringCheckUsesBackupChecker(t *testing.T) {
	r := &threeRouters{
		or: func(_ string, check bool) (int, string) {
			if check {
				return 429, orDailyLimit
			}
			return 200, "READ: x\nREPLY: glad he lived lol"
		},
		google: okDraft("unused"),
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "google")
	d, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Text != "glad he lived lol" || d.Backup != "" {
		t.Fatalf("draft = %+v err = %v", d, err)
	}
	if d.Check == nil || !d.Check.Ran || !strings.HasPrefix(d.Check.Model, "google:") {
		t.Fatalf("check = %+v (google calls %v)", d.Check, r.calls["google"])
	}
	// A long chat: the backup checker gets it cut to the backups' size, like their drafts.
	long := longMorning(20)
	for i := 0; i < 300; i++ {
		long.History = append([]Msg{{FromMe: i%2 == 0, Text: strings.Repeat("old talk ", 20), At: long.History[0].At.Add(-time.Duration(300-i) * time.Minute)}}, long.History...)
	}
	r.mu.Lock()
	r.bodies["google"] = nil
	r.mu.Unlock()
	if _, err := Generate(context.Background(), "or-key", []string{"w/a"}, long); err != nil {
		t.Fatal(err)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.bodies["google"]) == 0 {
		t.Fatal("no backup check was asked")
	}
	b, _ := json.Marshal(r.bodies["google"][0])
	if len(b) > googleBackupHistoryChars+googleBackupStretchChars {
		t.Fatalf("the backup checker got the whole long chat: %d bytes", len(b))
	}
	if !strings.Contains(string(b), "Earlier history trimmed:") {
		t.Fatalf("expected trimmed note in backup checker prompt")
	}
	// With Groq in the mix, keep the tighter Groq cap.
	if got := trimForBackup(long.History); len(got) >= len(long.History) {
		t.Fatalf("expected Groq backup trim to drop messages, kept %d/%d", len(got), len(long.History))
	}
}

func TestCheckBackupKey(t *testing.T) {
	r := &threeRouters{}
	srv := r.serve(t)
	useBackupEndpoints(t, srv)
	if err := CheckBackupKey(context.Background(), "groq", "good-groq"); err != nil {
		t.Fatal(err)
	}
	err := CheckBackupKey(context.Background(), "google", "bad-key-123")
	if err == nil || !strings.Contains(err.Error(), "refused") || strings.Contains(err.Error(), "bad-key-123") {
		t.Fatalf("bad key: %v", err)
	}
	if err := CheckBackupKey(context.Background(), "cerebras", "x"); err == nil {
		t.Fatal("an unknown backup was accepted")
	}
}

// Only a reply that says the key is bad blames the key: busy, down or a network block doesn't.
func TestKeyCheckBlamesTheKeyOnlyWhenItSaysSo(t *testing.T) {
	for _, c := range []struct {
		why string
		bad bool
	}{{"HTTP 401: Invalid API Key", true}, {"HTTP 400: API key not valid. Please pass a valid API key. API_KEY_INVALID", true},
		{"HTTP 403: Access denied. Please check your network settings.", false}, {"HTTP 503: over capacity", false}, {"HTTP 429: rate limited", false}} {
		if got := keyRefused(errors.New(c.why)); got != c.bad {
			t.Errorf("%q: refused = %v", c.why, got)
		}
	}
}

// A long chat is cut for the backups' small per-minute allowance, never dropping their messages
// since my last reply.
func TestTrimForBackup(t *testing.T) {
	var h []Msg
	for i := 0; i < 300; i++ {
		h = append(h, Msg{FromMe: i%2 == 0, Text: strings.Repeat("word ", 20)})
	}
	got := trimForBackup(h)
	chars := 0
	for _, m := range got {
		chars += len([]rune(m.Text)) + 30
	}
	if len(got) == 0 || len(got) >= len(h) || chars > backupHistoryChars || got[len(got)-1] != h[len(h)-1] {
		t.Fatalf("kept %d of %d (%d chars)", len(got), len(h), chars)
	}
	// Their long run of messages since my last reply stays whole past the normal cap, but not for
	// ever: a backup refuses a request that is too long, and then there is no draft at all.
	run := func(n int) []Msg {
		l := []Msg{{FromMe: true, Text: "me"}}
		for i := 0; i < n; i++ {
			l = append(l, Msg{Text: strings.Repeat("x", 400)})
		}
		return l
	}
	if got := trimForBackup(run(200)); len(got) < 25 || len(got) > 35 {
		t.Fatalf("a huge run: kept %d of 200", len(got))
	}
	essay := []Msg{{Text: "start " + strings.Repeat("y", 50000) + " end"}}
	if got := trimForBackup(essay); len(got) != 1 || len([]rune(got[0].Text)) > 3100 || !strings.HasPrefix(got[0].Text, "start ") || !strings.HasSuffix(got[0].Text, " end") || len(essay[0].Text) < 50000 {
		t.Fatalf("one huge message: %d chars", len([]rune(got[0].Text)))
	}
	if got := trimForBackup(run(30)); len(got) != 30 {
		t.Fatalf("their stretch cut: kept %d of 30", len(got))
	}
	short := []Msg{{Text: "hi"}, {FromMe: true, Text: "hey"}, {Text: "sup"}}
	if got := trimForBackup(short); len(got) != 3 {
		t.Fatalf("short chat cut: %d", len(got))
	}
}

// A backup's own daily cap reads as used up for today (with when it's back, if the provider
// said), not as "busy".
func TestBackupDailyCapReason(t *testing.T) {
	m := "HTTP 429: Rate limit reached for model openai/gpt-oss-120b on requests per day (RPD): Limit 1000, Used 1000 [retry after 3600s]"
	r := shortReason(m)
	if !strings.Contains(r, "used up") || !strings.Contains(r, "back at ") {
		t.Fatalf("reason = %q", r)
	}
	if r := shortReason("HTTP 429: Rate limit reached for model x on tokens per minute (TPM)"); r != "busy" {
		t.Fatalf("minute limit = %q", r)
	}
	// Word for word what Google answered on 21 Dec 2026.
	if r := shortReason("HTTP 503: This model is currently experiencing high demand. Spikes in demand are usually temporary. Please try again later."); r != "overloaded" {
		t.Fatalf("503 = %q", r)
	}
	if n := shortName("groq:openai/gpt-oss-120b") + ", " + shortName("google:gemma-4-31b-it"); n != "gpt-oss-120b on Groq, gemma-4-31b-it on Google AI Studio" {
		t.Fatalf("names = %q", n)
	}
}

func TestCompleteBackupOnlyDraftModels(t *testing.T) {
	r := &threeRouters{groq: okDraft("hi there")}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq")
	if _, err := CompleteBackup(context.Background(), "groq:llama-some-paid-model", []map[string]string{{"role": "user", "content": "hi"}}, 50); err == nil {
		t.Fatal("a model drafts don't use went through")
	}
	got, err := CompleteBackup(context.Background(), "groq:openai/gpt-oss-120b", []map[string]string{{"role": "user", "content": "hi"}}, 50)
	if err != nil || !strings.Contains(got, "hi there") {
		t.Fatalf("got %q err %v", got, err)
	}
}

// Google's Gemma is told not to think; a version that refuses that setting is asked without it
// (and not told again), and thinking that comes back anyway never reaches the draft.
func TestGoogleThinking(t *testing.T) {
	refuse := true
	var efforts []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p struct {
			Effort    string `json:"reasoning_effort"`
			MaxTokens int    `json:"max_tokens"`
		}
		_ = json.NewDecoder(r.Body).Decode(&p)
		efforts = append(efforts, p.Effort)
		if p.MaxTokens < 2000 {
			t.Errorf("max_tokens = %d leaves no room for thinking", p.MaxTokens)
		}
		if refuse && p.Effort != "" {
			w.WriteHeader(400)
			_, _ = w.Write([]byte(`[{"error":{"code":400,"message":"Thinking level is not supported for this model."}}]`))
			return
		}
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"<thought>they said hi\nso</thought>hey you"}}]}`))
	}))
	defer srv.Close()
	old := *backupProviders["google"]
	backupProviders["google"].url = srv.URL
	_ = SetBackupKey("google", "k")
	noEffort.Clear()
	t.Cleanup(func() { *backupProviders["google"] = old; _ = SetBackupKey("google", ""); noEffort.Clear() })
	ask := func() string {
		t.Helper()
		got, err := CompleteBackup(context.Background(), "google:gemma-4-31b-it", []map[string]string{{"role": "user", "content": "hi"}}, 50)
		if err != nil {
			t.Fatal(err)
		}
		return got
	}
	if got := ask(); got != "hey you" {
		t.Fatalf("got %q", got)
	}
	ask()
	if want := []string{"minimal", "", ""}; !slices.Equal(efforts, want) {
		t.Fatalf("asked with %q, want %q", efforts, want)
	}
	noEffort.Clear()
	refuse, efforts = false, nil
	ask()
	if !slices.Equal(efforts, []string{"minimal"}) {
		t.Fatalf("asked with %q", efforts)
	}
}

// The backups answered but the check threw every draft out: the reason is the check's, not the
// daily limit, so the pop-up doesn't send the person waiting for 8:00 AM.
func TestBackupNoFitSaysTheRealReason(t *testing.T) {
	r := &threeRouters{
		or: func(string, bool) (int, string) { return 429, orDailyLimit },
		groq: func(_ string, check bool) (int, string) {
			if check {
				return 200, verdictJSON(0, []bool{false, false, false}, nil)
			}
			return 200, "READ: x\nREPLY: something off topic entirely"
		},
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq")
	_, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if !errors.Is(err, errNoFit) || strings.Contains(err.Error(), "used up") {
		t.Fatalf("err = %v", err)
	}
}

// The best judge is out: the next one checks, after a short wait at most, and the draft still comes
// out checked.
func TestBackupCheckFallsThrough(t *testing.T) {
	r := &threeRouters{
		or: func(string, bool) (int, string) { return 429, orDailyLimit },
		groq: func(_ string, check bool) (int, string) {
			if check {
				return 429, `{"error":{"message":"Rate limit reached on requests per day (RPD): Limit 100, Used 100"}}`
			}
			return 200, "READ: x\nREPLY: glad he survived lol"
		},
		google: okDraft("from google"),
	}
	srv := r.serve(t)
	useBackupEndpoints(t, srv, "groq", "google")
	d, err := Generate(context.Background(), "or-key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Check == nil || !d.Check.Ran || !strings.HasPrefix(d.Check.Model, "google:") {
		t.Fatalf("draft = %+v check = %+v err = %v", d, d.Check, err)
	}
	if backupCheckWait > 8*time.Second {
		t.Fatalf("a stuck checker may hold a draft up for %s", backupCheckWait)
	}
}
