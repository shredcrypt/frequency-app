package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"

	"frequency/core/internal/ai"
)

// Backup keys for when OpenRouter's free daily requests are used up (see ai/backup.go). They are
// kept only in the encrypted store and in memory, and never logged.

// checkBackupKey tests a key with the provider; tests swap it.
var checkBackupKey = ai.CheckBackupKey

var aiBackupSecret = map[string]string{"groq": "groq_key", "google": "google_ai_key"}

// aiBackupsLoad puts the saved backup keys into the AI package (at start).
func (e *Engine) aiBackupsLoad(ctx context.Context) {
	for provider, name := range aiBackupSecret {
		k, err := e.store.Secret(ctx, 0, name)
		if err != nil {
			slog.Warn("ai backup key read", "provider", provider, "err", err)
			continue
		}
		if err := ai.SetBackupKey(provider, k); err != nil {
			slog.Warn("ai backup key", "provider", provider, "err", err)
		}
	}
}

// aiSetBackupKey tests a backup key with one call that uses no tokens, then saves it ("" removes it).
func (e *Engine) aiSetBackupKey(ctx context.Context, provider, key string) (string, error) {
	name, ok := aiBackupSecret[provider]
	if !ok {
		return "", errUnknownBackup(provider)
	}
	key = strings.TrimSpace(key)
	unchecked := ""
	if key != "" {
		if err := checkBackupKey(ctx, provider, key); err != nil {
			safe := strings.ReplaceAll(err.Error(), key, "…") // a provider may quote the key back
			if !errors.Is(err, ai.ErrKeyUnchecked) {
				slog.Warn("ai backup key refused", "provider", provider, "err", safe)
				return "", errors.New(safe)
			}
			slog.Warn("ai backup key saved unchecked", "provider", provider, "err", safe)
			unchecked = strings.TrimPrefix(safe, ai.ErrKeyUnchecked.Error()+": ")
		}
	}
	if err := e.store.SetSecret(ctx, 0, name, key); err != nil {
		slog.Warn("ai backup key save", "provider", provider, "err", err)
		return "", err
	}
	if err := ai.SetBackupKey(provider, key); err != nil {
		return "", err
	}
	if key == "" {
		slog.Info("ai backup key removed", "provider", provider)
		return "Removed", nil
	}
	slog.Info("ai backup key saved", "provider", provider)
	if unchecked != "" {
		return "Saved, but " + unchecked + ". Drafts say so if it doesn't work", nil
	}
	return "Works; used only after OpenRouter's free requests run out", nil
}

// aiBackupStatus says which backups have a key.
func aiBackupStatus() map[string]bool {
	out := map[string]bool{}
	for _, p := range ai.BackupProviders {
		out[p] = ai.HasBackup(p)
	}
	return out
}

// aiBackupKeyPath lets a helper on this Mac that holds the relay password hand Frequency a new
// backup key (from the provider's site) without anyone pasting it. The key is tested, stored
// encrypted and never echoed back.
const aiBackupKeyPath = "/frequency/backup-key"

func (e *Engine) aiRelayBackupKey(w http.ResponseWriter, r *http.Request, fail func(int, string)) {
	var p struct {
		Provider string `json:"provider"`
		Key      string `json:"key"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 16<<10)).Decode(&p); err != nil {
		fail(http.StatusBadRequest, "the request isn't JSON")
		return
	}
	msg, err := e.aiSetBackupKey(r.Context(), p.Provider, p.Key)
	if err != nil {
		text := err.Error()
		if k := strings.TrimSpace(p.Key); k != "" {
			text = strings.ReplaceAll(text, k, "…")
		}
		fail(http.StatusBadRequest, text)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	b, _ := json.Marshal(map[string]any{"ok": true, "message": msg, "backups": aiBackupStatus()})
	_, _ = w.Write(b)
}

type errUnknownBackup string

func (e errUnknownBackup) Error() string { return "unknown backup " + string(e) + " (groq or google)" }
