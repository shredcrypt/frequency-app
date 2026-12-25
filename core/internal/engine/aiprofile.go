package engine

import (
	"context"
	"encoding/json"
	"log/slog"
	"sort"
	"strings"
	"time"
	"unicode"

	"frequency/core/internal/ai"
)

// Per-person reply profiles. Rebuilt from the messages you sent in that chat and the drafts you
// threw away (ai_events); stored in ai_profiles so the numbers survive restarts and can be read.

const aiProfileMaxAge = 6 * time.Hour

func (e *Engine) aiProfileInit(ctx context.Context) {
	if _, err := e.store.DB.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS ai_profiles (
		chat_id INTEGER PRIMARY KEY, profile_json TEXT NOT NULL DEFAULT '',
		n_events INTEGER NOT NULL DEFAULT 0, built_at INTEGER NOT NULL DEFAULT 0)`); err != nil {
		slog.Warn("ai profile table", "err", err)
	}
}

// aiProfileFor returns the profile for a chat (rebuilding it when new ai_events arrived since it
// was built, or when it is old) with the time and place facts filled in for right now.
func (e *Engine) aiProfileFor(ctx context.Context, chatID int64, title string, now time.Time) *ai.Profile {
	var nEvents int
	_ = e.store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM ai_events WHERE chat_id = ?`, chatID).Scan(&nEvents)
	var raw string
	var had, built int64
	err := e.store.DB.QueryRowContext(ctx, `SELECT profile_json, n_events, built_at FROM ai_profiles WHERE chat_id = ?`, chatID).Scan(&raw, &had, &built)
	var p ai.Profile
	if err != nil || int(had) != nEvents || now.Sub(time.UnixMilli(built)) > aiProfileMaxAge || json.Unmarshal([]byte(raw), &p) != nil {
		p = e.aiBuildProfile(ctx, chatID)
		b, _ := json.Marshal(p)
		if _, werr := e.store.DB.ExecContext(ctx, `INSERT INTO ai_profiles (chat_id, profile_json, n_events, built_at) VALUES (?, ?, ?, ?)
			ON CONFLICT (chat_id) DO UPDATE SET profile_json = excluded.profile_json, n_events = excluded.n_events, built_at = excluded.built_at`,
			chatID, string(b), nEvents, now.UnixMilli()); werr != nil {
			slog.Warn("ai profile save", "err", werr)
		} else {
			slog.Info("ai profile built", "chat", chatID, "samples", p.Samples, "median_words", p.MedianWords, "max_words", p.MaxWords, "rejected", len(p.Rejected))
		}
	}
	// Facts that change with the clock or the contact card are never cached.
	p.Place, p.TheirNow, p.PersonaNow, p.Notes, p.Rejected = "", "", "", "", nil
	if rejected, rerr := e.queryBodies(ctx, `SELECT draft_text FROM ai_events WHERE chat_id = ? AND kind = 'draft' AND TRIM(draft_text) != ''
		AND created_at >= ?
		AND (status = 'dismissed' OR ui_json LIKE '%"cleared_draft"%'
		  OR (status = 'replaced' AND edit_similarity < 0.2 AND ui_json LIKE '%"dismissed"%'))
		ORDER BY created_at DESC LIMIT 4`, chatID, now.Add(-3*time.Hour).UnixMilli()); rerr == nil {
		for i := len(rejected) - 1; i >= 0; i-- {
			p.Rejected = append(p.Rejected, rejected[i])
		}
	} else {
		slog.Warn("ai profile rejected", "chat", chatID, "err", rerr)
	}
	if c, ok := e.aiContactFor(ctx, title); ok {
		p.Place, p.Notes = c.place(), c.Notes
		p.TheirNow = clockIn(now, c.tz())
		p.PersonaNow = clockIn(now, e.aiPersona(ctx).TZ)
	}
	return &p
}

func clockIn(at time.Time, tz string) string {
	if tz == "" {
		return ""
	}
	loc, err := time.LoadLocation(tz)
	if err != nil {
		return ""
	}
	return at.In(loc).Format("Mon 15:04")
}

// aiBuildProfile measures how you write in this chat and which drafts you rejected.
func (e *Engine) aiBuildProfile(ctx context.Context, chatID int64) ai.Profile {
	var p ai.Profile
	mine, err := e.queryBodies(ctx, `SELECT body FROM messages WHERE chat_id = ? AND is_from_me != 0 AND deleted = 0
		AND kind = 'text' AND TRIM(body) != '' ORDER BY ts DESC, id DESC LIMIT 200`, chatID)
	if err != nil {
		slog.Warn("ai profile messages", "chat", chatID, "err", err)
	}
	p.Samples = len(mine)
	if len(mine) > 0 {
		counts := make([]int, len(mine))
		withEmoji := 0
		for i, m := range mine {
			counts[i] = len(strings.Fields(m))
			for _, r := range m {
				if r > 0x238C && (unicode.Is(unicode.So, r) || (r >= 0x1F000 && r <= 0x1FAFF)) {
					withEmoji++
					break
				}
			}
		}
		sort.Ints(counts)
		p.MedianWords = counts[len(counts)/2]
		p.MaxWords = counts[min(len(counts)-1, len(counts)*9/10)]
		p.EmojiRate = float64(withEmoji) / float64(len(mine))
	}
	return p
}

// aiRankModels puts the models whose drafts you actually used (sent as-is or lightly edited)
// first. A model needs aiRankMinDrafts live drafts to be judged. One too new to judge is given
// the benefit of the doubt: it ranks level with the best judged one and keeps its configured
// place among those, so a newly added model is actually tried instead of waiting behind
// models that have a record.
const aiRankMinDrafts = 15

func (e *Engine) aiRankModels(ctx context.Context, models []string) []string {
	rows, err := e.store.DB.QueryContext(ctx, `SELECT model, COUNT(*), SUM(status IN ('sent_as_is','edited')) FROM ai_events
		WHERE kind = 'draft' AND source = 'live' AND model != '' AND status NOT IN ('ready','superseded','failed') GROUP BY model`)
	if err != nil {
		return models
	}
	defer rows.Close()
	score := map[string]float64{}
	best := 0.0
	for rows.Next() {
		var m string
		var n, used int
		if rows.Scan(&m, &n, &used) == nil && n >= aiRankMinDrafts {
			score[m] = float64(used) / float64(n)
			best = max(best, score[m])
		}
	}
	of := func(m string) float64 {
		if s, ok := score[m]; ok {
			return s
		}
		return best
	}
	out := append([]string(nil), models...)
	sort.SliceStable(out, func(i, j int) bool { return of(out[i]) > of(out[j]) })
	return out
}
