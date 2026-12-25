package ai

import (
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
)

// Nothing the app asks may cost money. OpenRouter charges for every model except the ones whose id
// ends in ":free" and its own free router, so no other id is ever sent there: not from Settings, not
// from a config saved earlier, not by mistake.

// IsFreeModel says an OpenRouter model costs nothing.
func IsFreeModel(m string) bool {
	m = strings.TrimSpace(m)
	return !IsBackupModel(m) && (strings.HasSuffix(m, ":free") && m != ":free" || m == safetyNet)
}

var errNotFree = errors.New("this model isn't free, so it was not asked")

// chargeable: this request could cost money (only the real OpenRouter charges; tests and the
// evaluation's relay, which has the same rule, have other addresses).
func chargeable(url, model string) bool {
	return strings.Contains(strings.ToLower(url), "openrouter.ai") && !IsFreeModel(model)
}

// freeOnly keeps the models that may be asked, or the defaults when none is left.
func freeOnly(models, defaults []string) []string {
	var out []string
	for _, m := range models {
		m = strings.TrimSpace(m)
		if m == "" {
			continue
		}
		if chargeable(endpointURL, m) || IsBackupModel(m) {
			slog.Warn("ai model skipped: only free OpenRouter models are used here", "model", m)
			continue
		}
		out = append(out, m)
	}
	if len(out) == 0 {
		return slices.Clone(defaults)
	}
	return out
}

// FreeModels is the list of models that may be asked, for a device that asks OpenRouter itself (the
// iPhone): a paid model saved before this guard existed never leaves the Mac.
// It always talks to the real OpenRouter, so this goes by the model id alone.
func FreeModels(models []string) []string {
	var out []string
	for _, m := range models {
		if m = strings.TrimSpace(m); IsFreeModel(m) {
			out = append(out, m)
		} else if m != "" {
			slog.Warn("ai model kept off the iPhone: only free OpenRouter models are used", "model", m)
		}
	}
	if len(out) == 0 {
		return slices.Clone(DefaultConfig().Models)
	}
	return out
}

// CheckModelIDs refuses a list typed in Settings that holds anything but free models.
func CheckModelIDs(models []string) error {
	for _, m := range models {
		if m = strings.TrimSpace(m); m != "" && !IsFreeModel(m) {
			return fmt.Errorf("%q isn't a free model, so it's not saved. Free ones end in :free", trimRunes(m, 60))
		}
	}
	return nil
}
