// Package ratelimit schedules outgoing actions so no sliding window is ever exceeded.
//
// It never rejects: Reserve returns the earliest time the action may happen and records it,
// so the UI can show the message as sent (with a small clock) and the outbox sends it then.
package ratelimit

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"sync"
	"time"
)

type Request struct {
	AccountID int64
	Network   string
	ChatID    int64
	IsGroup   bool
	Actions   []Action // e.g. {Message, NewContact}
}

// PendingEvent is a rate-limit timestamp recorded in memory that must be persisted to SQLite
// (either by Reserve or atomically inside the caller's outgoing-message transaction).
type PendingEvent struct {
	AccountID int64
	Bucket    string
	TS        int64
}

type Limiter struct {
	mu         sync.Mutex
	db         *sql.DB // may be nil in tests
	configs    map[string]NetworkConfig
	events     map[string][]int64 // bucket key -> sorted unix ms
	paused     map[int64]int64    // account -> paused until (adaptive backoff)
	peakEvents int
	ops        uint64
	now        func() time.Time
}

func New(db *sql.DB) *Limiter {
	return &Limiter{
		db:      db,
		configs: map[string]NetworkConfig{},
		events:  map[string][]int64{},
		paused:  map[int64]int64{},
		now:     time.Now,
	}
}

// Load restores configs and recent history from the database.
func (l *Limiter) Load(ctx context.Context) error {
	if l.db == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	var raw string
	err := l.db.QueryRowContext(ctx, `SELECT value FROM settings WHERE key = 'ratelimit.configs'`).Scan(&raw)
	if err == nil {
		_ = json.Unmarshal([]byte(raw), &l.configs)
	}
	cutoff := l.now().Add(-MaxWindow).UnixMilli()
	if _, err := l.db.ExecContext(ctx, `DELETE FROM ratelimit_events WHERE ts < ?`, cutoff); err != nil {
		return err
	}
	rows, err := l.db.QueryContext(ctx, `SELECT bucket, ts FROM ratelimit_events ORDER BY ts`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var b string
		var ts int64
		if err := rows.Scan(&b, &ts); err != nil {
			return err
		}
		l.events[b] = append(l.events[b], ts)
	}
	if len(l.events) > l.peakEvents {
		l.peakEvents = len(l.events)
	}
	return rows.Err()
}

func (l *Limiter) Config(network string) NetworkConfig {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.configLocked(network)
}

func (l *Limiter) configLocked(network string) NetworkConfig {
	if c, ok := l.configs[network]; ok {
		return c
	}
	return DefaultConfig(network)
}

func (l *Limiter) SetConfig(ctx context.Context, network string, c NetworkConfig) error {
	l.mu.Lock()
	l.configs[network] = c
	raw, _ := json.Marshal(l.configs)
	l.mu.Unlock()
	if l.db == nil {
		return nil
	}
	_, err := l.db.ExecContext(ctx, `INSERT INTO settings (key, value) VALUES ('ratelimit.configs', ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value`, string(raw))
	return err
}

// EffectiveRules returns the rules for a network after the preset is applied.
func (l *Limiter) EffectiveRules(network string) []Rule {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.effectiveLocked(network)
}

func (l *Limiter) effectiveLocked(network string) []Rule {
	cfg := l.configLocked(network)
	if !cfg.Enabled {
		return nil
	}
	f := cfg.windowFactor()
	base := DefaultRules[network]
	out := make([]Rule, len(base))
	for i, r := range base {
		r.Window = time.Duration(float64(r.Window) * f)
		out[i] = r
	}
	return out
}

func bucketKey(r Rule, req Request) (string, bool) {
	switch r.Scope {
	case "chat":
		return fmt.Sprintf("%d/%s/chat/%d", req.AccountID, r.Action, req.ChatID), true
	case "group":
		if !req.IsGroup {
			return "", false
		}
		return fmt.Sprintf("%d/%s/group/%d", req.AccountID, r.Action, req.ChatID), true
	default:
		return fmt.Sprintf("%d/%s/acct", req.AccountID, r.Action), true
	}
}

type applied struct {
	key  string
	rule Rule
}

func (l *Limiter) applicable(req Request) []applied {
	var out []applied
	for _, r := range l.effectiveLocked(req.Network) {
		if !slices.Contains(req.Actions, r.Action) {
			continue
		}
		if k, ok := bucketKey(r, req); ok {
			out = append(out, applied{k, r})
		}
	}
	return out
}

// Reserve picks the earliest time ≥ now at which every applicable window has room,
// records the action at that time, persists it to SQLite, and returns it.
func (l *Limiter) Reserve(ctx context.Context, req Request) time.Time {
	at, pending := l.ReserveDeferred(req)
	l.persistPending(ctx, pending)
	return at
}

// ReserveDeferred records the action in memory and returns the timestamps to persist,
// so callers can commit them atomically inside their own SQLite transaction. If the caller's
// transaction rolls back, the in-memory timestamps remain until pruned (safe over-conservative).
func (l *Limiter) ReserveDeferred(req Request) (time.Time, []PendingEvent) {
	l.mu.Lock()
	now := l.now().UnixMilli()
	t := now
	if p := l.paused[req.AccountID]; p > t {
		t = p
	}
	rules := l.applicable(req)
	t = earliest(t, rules, l.events)
	pending := make([]PendingEvent, 0, len(rules))
	for _, a := range rules {
		l.events[a.key] = insertSorted(l.events[a.key], t)
		pending = append(pending, PendingEvent{AccountID: req.AccountID, Bucket: a.key, TS: t})
	}
	if len(l.events) > l.peakEvents {
		l.peakEvents = len(l.events)
	}
	l.ops++
	if l.ops%64 == 0 {
		l.pruneLocked(now)
	} else {
		l.pruneKeysLocked(now, rules)
	}
	l.mu.Unlock()
	return time.UnixMilli(t), pending
}

// Usage reports how many actions are counted in each rule's current window, for the Settings screen.
type Usage struct {
	Rule  Rule `json:"rule"`
	Count int  `json:"count"`
}

func (l *Limiter) Usage(accountID int64, network string) []Usage {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now().UnixMilli()
	var out []Usage
	for _, r := range l.effectiveLocked(network) {
		if r.Scope != "account" {
			continue
		}
		k, _ := bucketKey(r, Request{AccountID: accountID})
		n := 0
		for _, ts := range l.events[k] {
			if ts > now-r.Window.Milliseconds() && ts <= now {
				n++
			}
		}
		out = append(out, Usage{Rule: r, Count: n})
	}
	return out
}

// Penalize is called when a platform pushes back (FLOOD_WAIT, 429, captcha).
// The account pauses for twice the wait the server asked for.
func (l *Limiter) Penalize(accountID int64, serverWait time.Duration) time.Time {
	if serverWait < time.Second {
		serverWait = 30 * time.Second
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	until := l.now().Add(2 * serverWait).UnixMilli()
	if until > l.paused[accountID] {
		l.paused[accountID] = until
	}
	return time.UnixMilli(l.paused[accountID])
}

func (l *Limiter) PausedUntil(accountID int64) time.Time {
	l.mu.Lock()
	defer l.mu.Unlock()
	return time.UnixMilli(l.paused[accountID])
}

func (l *Limiter) pruneKeysLocked(now int64, rules []applied) {
	cutoff := now - MaxWindow.Milliseconds()
	for _, a := range rules {
		ev := l.events[a.key]
		if len(ev) == 0 || ev[0] >= cutoff {
			continue
		}
		i := sort.Search(len(ev), func(i int) bool { return ev[i] >= cutoff })
		if i == len(ev) {
			delete(l.events, a.key)
		} else if i > 0 {
			l.events[a.key] = append(ev[:0:0], ev[i:]...)
		}
	}
}

func (l *Limiter) pruneLocked(now int64) {
	cutoff := now - MaxWindow.Milliseconds()
	for k, ev := range l.events {
		i := sort.Search(len(ev), func(i int) bool { return ev[i] >= cutoff })
		if i == len(ev) {
			delete(l.events, k)
		} else if i > 0 {
			l.events[k] = append(ev[:0:0], ev[i:]...)
		}
	}
	l.compactLocked()
}

// Compact prunes expired buckets and recreates the map when it has shrunk far below peak so Go releases old bucket arrays.
func (l *Limiter) Compact() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pruneLocked(l.now().UnixMilli())
}

func (l *Limiter) compactLocked() {
	n := len(l.events)
	rebuildMap := (n == 0 && l.peakEvents >= 32) || (l.peakEvents >= 128 && n <= l.peakEvents/4)
	if rebuildMap {
		fresh := make(map[string][]int64, n)
		for k, v := range l.events {
			if cap(v) >= 64 && len(v) <= cap(v)/4 {
				v = slices.Clone(v)
			}
			fresh[k] = v
		}
		l.events = fresh
		l.peakEvents = n
		return
	}
	for k, v := range l.events {
		if cap(v) >= 64 && len(v) <= cap(v)/4 {
			l.events[k] = slices.Clone(v)
		}
	}
}

func (l *Limiter) persistPending(ctx context.Context, pending []PendingEvent) {
	if l.db == nil || len(pending) == 0 {
		return
	}
	if len(pending) == 1 {
		ev := pending[0]
		_, _ = l.db.ExecContext(ctx, `INSERT INTO ratelimit_events (account_id, bucket, ts) VALUES (?, ?, ?)`, ev.AccountID, ev.Bucket, ev.TS)
		return
	}
	tx, err := l.db.BeginTx(ctx, nil)
	if err != nil {
		for _, ev := range pending {
			_, _ = l.db.ExecContext(ctx, `INSERT INTO ratelimit_events (account_id, bucket, ts) VALUES (?, ?, ?)`, ev.AccountID, ev.Bucket, ev.TS)
		}
		return
	}
	for _, ev := range pending {
		_, _ = tx.ExecContext(ctx, `INSERT INTO ratelimit_events (account_id, bucket, ts) VALUES (?, ?, ?)`, ev.AccountID, ev.Bucket, ev.TS)
	}
	_ = tx.Commit()
}

// earliest returns the smallest t' ≥ t such that inserting an event at t' keeps every rule's
// "at most Limit events in any Window" invariant.
func earliest(t int64, rules []applied, events map[string][]int64) int64 {
	if len(rules) == 0 {
		return t
	}
	c := t
	for {
		advanced := false
		for _, a := range rules {
			if next, ok := nextFit(events[a.key], c, a.rule.Limit, a.rule.Window.Milliseconds()); !ok {
				c = next
				advanced = true
			}
		}
		if !advanced {
			return c
		}
	}
}

// nextFit reports whether adding an event at t keeps ≤ limit events in every half-open window [x, x+w).
// If false, it returns the smallest guaranteed-lower-bound timestamp > t where it could fit.
func nextFit(ev []int64, t int64, limit int, w int64) (int64, bool) {
	if limit <= 0 {
		return t + w, false
	}
	// Events that can share a window with t lie in (t-w, t+w).
	lo := sort.Search(len(ev), func(i int) bool { return ev[i] > t-w })
	hi := sort.Search(len(ev), func(i int) bool { return ev[i] >= t+w })
	sub := ev[lo:hi]
	m := len(sub)
	n := m + 1
	if n <= limit {
		return t, true
	}
	ins := sort.Search(m, func(i int) bool { return sub[i] > t })
	at := func(k int) int64 {
		if k < ins {
			return sub[k]
		}
		if k == ins {
			return t
		}
		return sub[k-1]
	}
	start := max(0, ins-limit)
	end := min(ins, n-1-limit)
	for i := start; i <= end; i++ {
		if at(i+limit)-at(i) < w {
			if i < ins {
				return sub[i] + w, false
			}
			return sub[ins] + w, false
		}
	}
	return t, true
}

func insertSorted(ev []int64, t int64) []int64 {
	i := sort.Search(len(ev), func(i int) bool { return ev[i] > t })
	ev = append(ev, 0)
	copy(ev[i+1:], ev[i:])
	ev[i] = t
	return ev
}

// FormatWait renders a short human wait like "4s" or "2m".
func FormatWait(d time.Duration) string {
	if d < time.Minute {
		return strconv.Itoa(int(d.Round(time.Second).Seconds())) + "s"
	}
	if d < time.Hour {
		return strconv.Itoa(int(d.Round(time.Minute).Minutes())) + "m"
	}
	return strconv.Itoa(int(d.Round(time.Hour).Hours())) + "h"
}
