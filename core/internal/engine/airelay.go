package engine

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"frequency/core/internal/ai"
)

// The local AI relay: checks and evaluations on this Mac (never other machines) can ask the free
// OpenRouter models through Frequency, using the key saved in Settings → AI, and the free backup
// models (named "groq:…" or "google:…") with the backup keys. The key never leaves
// the app. Callers read a password from agent/ai-relay.json (owner-only, new each start); only
// free models pass, so nothing can cost money. Nothing here sends a message to anyone.

var aiRelayUpstream = "https://openrouter.ai/api/v1/chat/completions"

const aiRelayPath = "/api/v1/chat/completions"

func (e *Engine) aiRelayFile() string { return filepath.Join(e.dataDir, "agent", "ai-relay.json") }

// StartAIRelay listens on 127.0.0.1 until ctx ends, then removes its file.
func (e *Engine) StartAIRelay(ctx context.Context) error {
	tok := make([]byte, 32)
	if _, err := rand.Read(tok); err != nil {
		return err
	}
	token := hex.EncodeToString(tok)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		slog.Warn("ai relay listen", "err", err)
		return err
	}
	url := "http://" + ln.Addr().String() + aiRelayPath
	file := e.aiRelayFile()
	if err := os.MkdirAll(filepath.Dir(file), 0o700); err != nil {
		ln.Close()
		slog.Warn("ai relay folder", "err", err)
		return err
	}
	b, _ := json.Marshal(map[string]any{"url": url, "token": token, "pid": os.Getpid()})
	tmp := file + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		ln.Close()
		slog.Warn("ai relay file", "err", err)
		return err
	}
	if err := os.Rename(tmp, file); err != nil {
		ln.Close()
		slog.Warn("ai relay file", "err", err)
		return err
	}
	srv := &http.Server{Handler: e.aiRelayHandler(token), ReadHeaderTimeout: 10 * time.Second}
	go func() {
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Warn("ai relay stopped", "err", err)
		}
	}()
	go func() {
		<-ctx.Done()
		_ = srv.Close()
		// Only our own file: a newer copy of the app may have written its own since.
		if cur, err := os.ReadFile(file); err == nil && bytes.Contains(cur, []byte(token)) {
			_ = os.Remove(file)
		}
	}()
	slog.Info("ai relay ready", "addr", ln.Addr().String())
	return nil
}

var aiRelayClient = &http.Client{Timeout: 3 * time.Minute}

func (e *Engine) aiRelayHandler(token string) http.Handler {
	want := []byte("Bearer " + token)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fail := func(code int, msg string) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(code)
			b, _ := json.Marshal(map[string]any{"error": map[string]any{"message": msg}})
			_, _ = w.Write(b)
		}
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), want) != 1 {
			slog.Warn("ai relay refused a request without the right password")
			fail(http.StatusUnauthorized, "wrong or missing relay password")
			return
		}
		if r.Method == http.MethodPost && r.URL.Path == aiBackupKeyPath {
			e.aiRelayBackupKey(w, r, fail)
			return
		}
		if r.Method != http.MethodPost || r.URL.Path != aiRelayPath {
			fail(http.StatusNotFound, "only chat completions go through this relay")
			return
		}
		body, err := io.ReadAll(io.LimitReader(r.Body, 4<<20))
		if err != nil {
			fail(http.StatusBadRequest, "couldn't read the request")
			return
		}
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(body, &fields); err != nil {
			fail(http.StatusBadRequest, "the request isn't JSON")
			return
		}
		// Exact keys only (Go's struct decoding would also take "Model" or "MODEL"), and any
		// other spelling of the key is refused, so what is checked is what OpenRouter reads.
		var p struct{ Model string }
		_ = json.Unmarshal(fields["model"], &p.Model)
		for k := range fields {
			if k != "model" && strings.EqualFold(k, "model") {
				p.Model = ""
			}
		}
		if ai.IsBackupModel(p.Model) {
			// The same rule as for drafts: the backups' small allowance is never touched while
			// OpenRouter still has free requests.
			if !e.aiOpenRouterOut(r.Context()) {
				slog.Warn("ai relay refused a backup model: OpenRouter still has free requests", "model", p.Model)
				fail(http.StatusConflict, "the backups are only used once OpenRouter's free requests for today are used up")
				return
			}
			e.aiRelayBackup(w, p.Model, fields, fail)
			return
		}
		if !(strings.HasSuffix(p.Model, ":free") || p.Model == "openrouter/free") {
			slog.Warn("ai relay refused a model that isn't free", "model", p.Model)
			fail(http.StatusForbidden, "only free models go through this relay")
			return
		}
		// Fallback model lists, plugins and tools (web search costs money) and provider routing
		// could reach something paid, so none of them pass.
		for _, k := range []string{"models", "plugins", "provider", "route", "web_search_options", "tools", "tool_choice"} {
			if _, ok := fields[k]; ok {
				slog.Warn("ai relay refused a field that could cost money", "field", k)
				fail(http.StatusForbidden, "only a plain request to one free model goes through this relay ("+k+" isn't allowed)")
				return
			}
		}
		key, _ := e.store.Secret(r.Context(), 0, "openrouter_key")
		if key == "" {
			slog.Warn("ai relay has no OpenRouter key")
			fail(http.StatusServiceUnavailable, "no OpenRouter key in Frequency → Settings → AI")
			return
		}
		req, err := http.NewRequestWithContext(r.Context(), http.MethodPost, aiRelayUpstream, bytes.NewReader(body))
		if err != nil {
			fail(http.StatusInternalServerError, err.Error())
			return
		}
		req.Header.Set("Authorization", "Bearer "+key)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Title", "Frequency checks")
		t0 := time.Now()
		resp, err := aiRelayClient.Do(req)
		if err != nil {
			slog.Warn("ai relay upstream", "model", p.Model, "err", err)
			fail(http.StatusBadGateway, "couldn't reach OpenRouter: "+err.Error())
			return
		}
		defer resp.Body.Close()
		w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
		w.WriteHeader(resp.StatusCode)
		n, _ := io.Copy(w, io.LimitReader(resp.Body, 4<<20))
		slog.Info("ai relay request", "model", p.Model, "status", resp.StatusCode, "bytes", n, "ms", time.Since(t0).Milliseconds())
	})
}

// aiOpenRouterOut says whether OpenRouter's free requests for today are used up: a draft was just
// told so, or OpenRouter's own count says none are left.
func (e *Engine) aiOpenRouterOut(ctx context.Context) bool {
	key, _ := e.store.Secret(ctx, 0, "openrouter_key")
	if key == "" {
		return false
	}
	if ai.OpenRouterOut(key) {
		return true
	}
	left, _, ok := freeAllowance(ctx, key)
	return ok && left <= 0
}

// aiRelayBackup answers a chat completion from a backup model (only the ones drafts use).
func (e *Engine) aiRelayBackup(w http.ResponseWriter, model string, fields map[string]json.RawMessage, fail func(int, string)) {
	for k := range fields {
		if k != "model" && k != "messages" && k != "max_tokens" && k != "temperature" {
			fail(http.StatusForbidden, "only model, messages and max_tokens go to a backup ("+k+" isn't allowed)")
			return
		}
	}
	var msgs []map[string]any
	if err := json.Unmarshal(fields["messages"], &msgs); err != nil || len(msgs) == 0 {
		fail(http.StatusBadRequest, "messages is missing")
		return
	}
	var maxTokens int
	_ = json.Unmarshal(fields["max_tokens"], &maxTokens)
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	t0 := time.Now()
	text, err := ai.CompleteBackup(ctx, model, msgs, maxTokens)
	if err != nil {
		slog.Warn("ai relay backup", "model", model, "err", err)
		fail(http.StatusBadGateway, err.Error())
		return
	}
	slog.Info("ai relay backup request", "model", model, "chars", len([]rune(text)), "ms", time.Since(t0).Milliseconds())
	w.Header().Set("Content-Type", "application/json")
	b, _ := json.Marshal(map[string]any{"model": model, "choices": []map[string]any{{"message": map[string]any{"role": "assistant", "content": text}, "finish_reason": "stop"}}})
	_, _ = w.Write(b)
}
