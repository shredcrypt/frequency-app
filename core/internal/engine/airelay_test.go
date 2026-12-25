package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ai"
)

// The local AI relay lets checks on this Mac use the OpenRouter key Frequency already has, without
// the key ever leaving the app: callers get a one-run password from a private file, only free
// models pass, and only this Mac can connect.
func TestAIRelay(t *testing.T) {
	e, st := newAIEngine(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var gotAuth, gotModel string
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		gotModel, _ = body["model"].(string)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(200)
		_, _ = io.WriteString(w, `{"choices":[{"message":{"content":"hi from upstream"}}]}`)
	}))
	defer upstream.Close()
	old := aiRelayUpstream
	aiRelayUpstream = upstream.URL
	t.Cleanup(func() { aiRelayUpstream = old })

	if err := e.StartAIRelay(ctx); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(e.dataDir, "agent", "ai-relay.json")
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("relay file mode %v, want 0600", info.Mode().Perm())
	}
	var rf struct {
		URL   string `json:"url"`
		Token string `json:"token"`
	}
	raw, _ := os.ReadFile(file)
	if err := json.Unmarshal(raw, &rf); err != nil || rf.URL == "" || len(rf.Token) < 32 {
		t.Fatalf("relay file = %s", raw)
	}
	if !strings.HasPrefix(rf.URL, "http://127.0.0.1:") {
		t.Fatalf("relay listens on %s, want this Mac only", rf.URL)
	}
	post := func(url, token, model string) (int, string) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodPost, url, strings.NewReader(`{"model":"`+model+`","messages":[{"role":"user","content":"hi"}]}`))
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b)
	}

	// No key saved yet: a plain refusal, nothing forwarded.
	if code, body := post(rf.URL, rf.Token, "google/gemma-4-31b-it:free"); code != 503 || !strings.Contains(body, "OpenRouter key") {
		t.Fatalf("without a key: %d %s", code, body)
	}
	if err := st.SetSecret(ctx, 0, "openrouter_key", "sk-or-real"); err != nil {
		t.Fatal(err)
	}
	if code, _ := post(rf.URL, "", "google/gemma-4-31b-it:free"); code != 401 {
		t.Fatalf("no password: %d", code)
	}
	if code, _ := post(rf.URL, strings.Repeat("0", len(rf.Token)), "google/gemma-4-31b-it:free"); code != 401 {
		t.Fatalf("wrong password: %d", code)
	}
	if code, _ := post(strings.Replace(rf.URL, "/chat/completions", "/key", 1), rf.Token, "x:free"); code != 404 {
		t.Fatalf("other path: %d", code)
	}
	for _, paid := range []string{"anthropic/claude-opus-4", "openai/gpt-5", "google/gemma-4-31b-it", ""} {
		if code, _ := post(rf.URL, rf.Token, paid); code != 403 {
			t.Fatalf("paid model %q: %d", paid, code)
		}
	}
	// A free model named up front with a paid fallback list, a paid plugin or provider routing.
	for _, extra := range []string{`"Model":"x:free"`, `"MODEL":"x:free"`, `"models":["openai/gpt-5"]`, `"plugins":[{"id":"web"}]`, `"tools":[{"type":"openrouter:web_search"}]`, `"provider":{"order":["openai"]}`} {
		model := "google/gemma-4-31b-it:free"
		if strings.Contains(strings.ToLower(extra), `"model"`) {
			model = "openai/gpt-5" // a paid model, with a free one under another spelling of the key
		}
		req, _ := http.NewRequest(http.MethodPost, rf.URL, strings.NewReader(`{"model":"`+model+`",`+extra+`,"messages":[]}`))
		req.Header.Set("Authorization", "Bearer "+rf.Token)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != 403 {
			t.Fatalf("free model with %s: %d, want refused", extra, resp.StatusCode)
		}
	}
	if gotAuth != "" {
		t.Fatal("a refused request reached OpenRouter")
	}
	for _, free := range []string{"google/gemma-4-31b-it:free", "openrouter/free"} {
		code, body := post(rf.URL, rf.Token, free)
		if code != 200 || !strings.Contains(body, "hi from upstream") {
			t.Fatalf("free model %q: %d %s", free, code, body)
		}
		if gotAuth != "Bearer sk-or-real" || gotModel != free {
			t.Fatalf("forwarded auth=%q model=%q", gotAuth, gotModel)
		}
	}

	// Closing the engine takes the file away, so nobody uses a dead address.
	cancel()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(file); os.IsNotExist(err) {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("relay file left behind after shutdown")
}

// A helper on this Mac with the relay password can hand Frequency a backup key: it is tested,
// stored encrypted, loaded into the drafting engine, and never echoed back or logged.
func TestAIRelayBackupKey(t *testing.T) {
	e, st := newAIEngine(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	old := checkBackupKey
	checkBackupKey = func(_ context.Context, provider, key string) error {
		if key == "gsk_good" {
			return nil
		}
		return errors.New("Groq refused the key (HTTP 401: Invalid API Key " + key + ")")
	}
	t.Cleanup(func() {
		checkBackupKey = old
		_ = ai.SetBackupKey("groq", "")
	})
	if err := e.StartAIRelay(ctx); err != nil {
		t.Fatal(err)
	}
	var rf struct{ URL, Token string }
	raw, _ := os.ReadFile(filepath.Join(e.dataDir, "agent", "ai-relay.json"))
	if err := json.Unmarshal(raw, &rf); err != nil {
		t.Fatal(err)
	}
	url := strings.Replace(rf.URL, aiRelayPath, aiBackupKeyPath, 1)
	send := func(token, body string) (int, string) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodPost, url, strings.NewReader(body))
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b)
	}
	if code, _ := send("", `{"provider":"groq","key":"gsk_good"}`); code != 401 {
		t.Fatalf("no password: %d", code)
	}
	if code, body := send(rf.Token, `{"provider":"groq","key":"gsk_bad_secret"}`); code != 400 || strings.Contains(body, "gsk_bad_secret") {
		t.Fatalf("bad key: %d %s", code, body)
	}
	if code, _ := send(rf.Token, `{"provider":"cerebras","key":"x"}`); code != 400 {
		t.Fatalf("unknown provider: %d", code)
	}
	if ai.HasBackup("groq") {
		t.Fatal("a refused key was kept")
	}
	code, body := send(rf.Token, `{"provider":"groq","key":" gsk_good \n"}`)
	if code != 200 || strings.Contains(body, "gsk_good") || !strings.Contains(body, `"groq":true`) {
		t.Fatalf("good key: %d %s", code, body)
	}
	if k, _ := st.Secret(ctx, 0, "groq_key"); k != "gsk_good" {
		t.Fatalf("stored %q", k)
	}
	if !ai.HasBackup("groq") {
		t.Fatal("key not loaded into the drafting engine")
	}
	// Loaded again at start from the encrypted store.
	_ = ai.SetBackupKey("groq", "")
	e.aiBackupsLoad(ctx)
	if !ai.HasBackup("groq") {
		t.Fatal("key not loaded at start")
	}
	// Removing it.
	if code, _ := send(rf.Token, `{"provider":"groq","key":""}`); code != 200 || ai.HasBackup("groq") {
		t.Fatalf("remove: %d", code)
	}
}

// The relay never spends the backups' small allowance while OpenRouter still has free requests.
func TestAIRelayBackupOnlyWhenOpenRouterIsOut(t *testing.T) {
	e, st := newAIEngine(t)
	ctx := context.Background()
	if err := st.SetSecret(ctx, 0, "openrouter_key", "sk-or-relay-gate"); err != nil {
		t.Fatal(err)
	}
	old := freeAllowance
	t.Cleanup(func() { freeAllowance = old })
	left := 400
	freeAllowance = func(context.Context, string) (int, int, bool) { return left, 1000, true }
	ask := func() int {
		req := httptest.NewRequest(http.MethodPost, aiRelayPath, strings.NewReader(`{"model":"groq:openai/gpt-oss-120b","messages":[{"role":"user","content":"hi"}]}`))
		req.Header.Set("Authorization", "Bearer pw")
		w := httptest.NewRecorder()
		e.aiRelayHandler("pw").ServeHTTP(w, req)
		return w.Code
	}
	if code := ask(); code != http.StatusConflict {
		t.Fatalf("OpenRouter has %d free requests left, yet a backup was asked: %d", left, code)
	}
	left = 0
	if code := ask(); code != http.StatusBadGateway { // let through; there is no Groq key in this test
		t.Fatalf("OpenRouter is out: %d", code)
	}
}

// Every offered answer carries the draft's "checked" mark, so once a check ran only judged ones are offered.
func TestAlternativesAreCheckedToo(t *testing.T) {
	d := ai.Draft{Text: "a", Check: &ai.Check{Ran: true, Fits: true}, Options: []ai.Option{
		{Text: "a", Score: 9, Fits: true}, {Text: "not judged", Score: 9}, {Text: "judged", Score: 7, Fits: true}, {Text: "bad", Score: 9, Unfit: true}}}
	if got := aiAlternatives(d); len(got) != 1 || got[0] != "judged" {
		t.Fatalf("offered %q", got)
	}
	d.Check = nil
	if got := aiAlternatives(d); len(got) != 2 || got[0] != "not judged" {
		t.Fatalf("without a check: %q", got)
	}
}
