package ai

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Reading the room. Two things make a draft fit the moment instead of only the last line:
//  1. Every writer dynamically identifies what conversational moves are already completed (DONE:)
//     and what their latest unanswered message(s) actually need (NEED:) before writing REPLY:.
//     The state lines are stripped and never shown.
//  2. A second call (preferring a different model) reads the whole conversation with its times
//     and checks every draft against explicit boolean fit fields (repeat_move, misses_point,
//     timing_issue; legacy already_done/timing_off still accepted) before deciding fits/score/best.
//     If nothing fits, it rewrites once using fixed non-quoting category guidance.
// No phrase is special-cased anywhere: what fits is decided dynamically from this conversation.

// Check is what the second look decided about a draft.
type Check struct {
	Ran           bool     `json:"ran"`               // a checker answered
	Model         string   `json:"model,omitempty"`   // which one
	Fits          bool     `json:"fits"`              // the chosen draft was judged to fit
	Problem       string   `json:"problem,omitempty"` // why it doesn't, when it doesn't
	Moment        string   `json:"moment,omitempty"`  // the checker's one-line reading of the conversation
	Retried       bool     `json:"retried,omitempty"` // every first draft was thrown out and rewritten once
	Rejected      []string `json:"rejected,omitempty"`
	RewriteFailed string   `json:"rewrite_failed,omitempty"` // why the rewrite asked for couldn't be written
	Skipped       string   `json:"skipped,omitempty"`        // why a check didn't answer
	Requests      int      `json:"requests,omitempty"`
	Ms            int64    `json:"ms,omitempty"`
}

// Rejection is a draft the checker threw out, with structured category flags for the writer retry
// prompt and free-text Why strictly for the UI card (never fed back verbatim to the writer).
type Rejection struct {
	Text  string
	Why   string
	Flags []string
}

// DefaultCheckModels judge drafts, strongest fast JSON readers first (verified live on 21 Dec 2026).
// Slow mandatory-reasoning models sit last so checks never stall 18–20s behind a timeout.
// Cross-model checking in checkOrder still prefers a model that didn't write the draft.
var DefaultCheckModels = []string{
	"google/gemma-4-31b-it:free",
	"nvidia/nemotron-3.5-super-vl:free",
	"z-ai/glm-5.3:free",
	"nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
	"recursive/flint-v1.1:free",
}

// checkMarker heads the list of drafts in a check request.
const checkMarker = "DRAFTS TO CHECK"

var checkCall = callOpts{maxTokens: 900, temperature: 0.1, timeout: 9 * time.Second}

// checkCooldown tracks models that recently timed out or returned non-JSON prose during checking,
// separately from writer health so a fast writer isn't benched just for failing JSON checks.
var checkCooldown = map[string]time.Time{}

func noteCheckCooldown(model string, d time.Duration) {
	healthMu.Lock()
	checkCooldown[model] = time.Now().Add(d).Round(0)
	healthMu.Unlock()
}

func checkCooling(model string, now time.Time) bool {
	until, ok := checkCooldown[model]
	return ok && now.Before(until)
}

// checkTries is how many live models are asked, one after the other, before the check gives up.
const checkTries = 3

var (
	reReplyLabel      = regexp.MustCompile(`(?im)^[ \t*_#>]*reply[ \t*_]*:[ \t*_]*`)
	reReadLabel       = regexp.MustCompile(`(?im)^[ \t*_#>]*read[ \t*_]*:[ \t*_]*`)
	reDoneLabel       = regexp.MustCompile(`(?im)^[ \t*_#>]*done[ \t*_]*:[ \t*_]*`)
	reNeedLabel       = regexp.MustCompile(`(?im)^[ \t*_#>]*need[ \t*_]*:[ \t*_]*`)
	reRepeatsLabel    = regexp.MustCompile(`(?im)(?:^|\s)[ \t*_#>]*repeats[ \t*_]*:[ \t*_]*([^\n]*)`)
	reStateLabel      = regexp.MustCompile(`(?im)^[ \t*_#>]*(?:done|need|repeats|read)[ \t*_]*:[ \t*_]*`)
	reUpperStateLabel = regexp.MustCompile(`(?m)^[ \t*_#>]*(?:DONE|NEED|REPEATS|READ)[ \t*_]*:[ \t*_]*`)
	reTrailingMeta    = regexp.MustCompile(`(?im)^[ \t*_#>]*(?:note|explanation|reasoning|rationale|why|commentary)[ \t*_]*:[ \t*_]*`)
	reInlineReply     = regexp.MustCompile(`\s+REPLY[ \t*_]*:[ \t*_]*`)
)

// trimTrailingReplyMeta cuts trailing state blocks (DONE:/NEED:/READ:), meta commentary headers
// (Note:/Explanation:/Reasoning:), and long standalone parenthetical notes on lines after REPLY:.
func trimTrailingReplyMeta(reply string) (trimmed, stateTail string) {
	nl := strings.IndexByte(reply, '\n')
	if nl < 0 {
		return reply, ""
	}
	lines := strings.Split(reply[nl+1:], "\n")
	keep := len(lines)
	for i, line := range lines {
		t := strings.TrimSpace(line)
		if reUpperStateLabel.MatchString(t) {
			stateTail = strings.Join(lines[i:], "\n")
			keep = i
			break
		}
		if reTrailingMeta.MatchString(t) {
			keep = i
			break
		}
		if strings.HasPrefix(t, "(") && strings.HasSuffix(t, ")") && len(strings.Fields(t)) >= 5 {
			keep = i
			break
		}
	}
	if keep == len(lines) {
		return reply, ""
	}
	if keep == 0 {
		return reply[:nl], stateTail
	}
	return reply[:nl+1] + strings.Join(lines[:keep], "\n"), stateTail
}

// labeled: the writer used the DONE/NEED/REPLY (or older READ/REPLY) form it was asked for.
func labeled(raw string) bool {
	return reReplyLabel.MatchString(raw) || reStateLabel.MatchString(raw)
}

// splitReadReply separates the writer's internal state lines (DONE/NEED/REPEATS or READ) from the
// message. Any state lines without a REPLY yield an empty message so internal notes can never reach a draft.
// Unlabeled text is left to the checker (and ranks after labeled drafts when unchecked).
func splitReadReply(raw string) (read, reply string) {
	read, reply, _ = splitDraftParts(raw)
	return read, reply
}

// splitDraftParts parses DONE/NEED/REPEATS/REPLY (or READ/REPLY) and also reports whether the
// writer self-flagged REPEATS: yes.
func splitDraftParts(raw string) (read, reply string, selfRepeat bool) {
	replies := reReplyLabel.FindAllStringIndex(raw, -1)
	states := reStateLabel.FindAllStringIndex(raw, -1)
	if len(replies) == 0 {
		if len(states) > 0 && states[0][0] == 0 {
			if inline := reInlineReply.FindAllStringIndex(raw, -1); len(inline) > 0 {
				last := inline[len(inline)-1]
				block := raw[states[0][0]:last[0]]
				selfRepeat = parseSelfRepeat(block)
				read = compactStateLines(block)
				reply = raw[last[1]:]
				reply, _ = trimTrailingReplyMeta(reply)
				return read, strings.TrimSpace(strings.TrimLeft(reply, " \t\r\n")), selfRepeat
			}
		}
		if len(states) > 0 {
			return compactStateLines(raw), "", parseSelfRepeat(raw)
		}
		return "", strings.TrimSpace(raw), false
	}
	last := replies[len(replies)-1]
	if len(states) > 0 && states[0][1] <= last[0] {
		block := raw[states[0][0]:last[0]]
		selfRepeat = parseSelfRepeat(block)
		read = compactStateLines(block)
	}
	reply = raw[last[1]:]
	// REPLY first and uppercase state lines or trailing Note:/Explanation:/commentary blocks on
	// later lines: strip them. Real multi-line texts and short parentheticals are preserved.
	var tail string
	reply, tail = trimTrailingReplyMeta(reply)
	if tail != "" {
		if !selfRepeat {
			selfRepeat = parseSelfRepeat(tail)
		}
		if read == "" {
			read = compactStateLines(tail)
		}
	}
	return read, strings.TrimSpace(strings.TrimLeft(reply, " \t\r\n")), selfRepeat
}

func parseSelfRepeat(block string) bool {
	m := reRepeatsLabel.FindStringSubmatch(block)
	if len(m) < 2 {
		return false
	}
	val := strings.ToLower(strings.TrimSpace(m[1]))
	if fields := strings.Fields(val); len(fields) > 0 {
		val = strings.Trim(fields[0], ".,!;:*_")
	}
	return val == "yes" || val == "true"
}

// compactStateLines extracts clean single-line notes from DONE:/NEED:/READ: blocks.
func compactStateLines(block string) string {
	block = strings.TrimSpace(block)
	hasDone := reDoneLabel.MatchString(block)
	hasNeed := reNeedLabel.MatchString(block)
	if !hasDone && !hasNeed {
		// Legacy single READ: line.
		if idx := reReadLabel.FindStringIndex(block); idx != nil {
			return strings.TrimSpace(strings.Join(strings.Fields(block[idx[1]:]), " "))
		}
		return strings.TrimSpace(strings.Join(strings.Fields(block), " "))
	}
	type part struct {
		label string
		text  string
	}
	var parts []part
	for _, line := range strings.Split(block, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		switch {
		case reDoneLabel.MatchString(line):
			parts = append(parts, part{"DONE", strings.TrimSpace(reDoneLabel.ReplaceAllString(line, ""))})
		case reNeedLabel.MatchString(line):
			parts = append(parts, part{"NEED", strings.TrimSpace(reNeedLabel.ReplaceAllString(line, ""))})
		case reReadLabel.MatchString(line):
			parts = append(parts, part{"READ", strings.TrimSpace(reReadLabel.ReplaceAllString(line, ""))})
		case reRepeatsLabel.MatchString(line):
			continue // keep internal repeat flag out of compact state summary
		case len(parts) > 0:
			parts[len(parts)-1].text = strings.TrimSpace(parts[len(parts)-1].text + " " + line)
		}
	}
	if len(parts) == 1 {
		return parts[0].text
	}
	var out []string
	for _, p := range parts {
		if p.text != "" {
			out = append(out, p.label+": "+p.text)
		}
	}
	return strings.Join(out, " | ")
}

type verdictItem struct {
	Judged  bool
	Fits    bool
	Score   float64
	Problem string
	Flags   []string // canonical category keys: repeat_move, misses_point, timing_issue
}

type verdict struct {
	Moment string
	Items  []verdictItem
	Best   int // 1-based; 0 = none fits
}

// repairVerdictJSON fixes two minor punctuation glitches free models emit inside JSON verdicts
// (trailing commas before } or ], and a doubled closing brace } when the enclosing container is an
// array), without ever touching characters inside quoted strings.
func repairVerdictJSON(s string) string {
	var out strings.Builder
	out.Grow(len(s))
	var stack []byte
	inStr, esc := false, false
	for idx := 0; idx < len(s); idx++ {
		c := s[idx]
		if inStr {
			out.WriteByte(c)
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				inStr = false
			}
			continue
		}
		switch c {
		case '"':
			inStr = true
			out.WriteByte(c)
		case '{', '[':
			stack = append(stack, c)
			out.WriteByte(c)
		case '}':
			if len(stack) > 0 && stack[len(stack)-1] == '{' {
				stack = stack[:len(stack)-1]
				out.WriteByte(c)
			} else if len(stack) > 0 && stack[len(stack)-1] == '[' {
				// Stray extra '}' inside an array element (e.g. `{"n":1,...}},{"n":2,...}`).
				continue
			} else {
				out.WriteByte(c)
			}
		case ']':
			if len(stack) > 0 && stack[len(stack)-1] == '[' {
				stack = stack[:len(stack)-1]
			}
			out.WriteByte(c)
		case ',':
			// Drop trailing comma when next non-space byte closes an object or array.
			next := idx + 1
			for next < len(s) && (s[next] == ' ' || s[next] == '\t' || s[next] == '\r' || s[next] == '\n') {
				next++
			}
			if next < len(s) && (s[next] == '}' || s[next] == ']') {
				continue
			}
			out.WriteByte(c)
		default:
			out.WriteByte(c)
		}
	}
	return out.String()
}

// cleanFlag returns a concrete issue string, or "" when a structured checker field is empty or a
// whole-value non-fault ("none", "no issues", "not applicable", etc.). Anchored at both ends so
// real negative-worded faults like "not answering her question" or "no answer" are never erased.
var reNoFault = regexp.MustCompile(`(?i)^(?:no|none|nothing|no issues?|no problems?|no faults?|no repetition|no repeats?|no repeats? found|none found|nothing repeated|nothing wrong|not applicable|not an issue|not a problem|not repeated|clear|false|ok|okay|n/a|na|-+)$`)

func cleanFlag(x any) string {
	s, ok := x.(string)
	if !ok {
		return ""
	}
	s = strings.TrimSpace(s)
	if s == "" || reNoFault.MatchString(strings.Trim(s, ".! ")) {
		return ""
	}
	return s
}

// parseVerdict reads the checker's JSON for n drafts, supporting both explicit boolean fit fields
// (repeat_move, misses_point, timing_issue + reason) and legacy string fields (already_done,
// misses_point, timing_off). Any true boolean flag or non-negative fault string forces Fits=false
// even if a confused model wrote fits=true.
func parseVerdict(raw string, n int) (verdict, error) {
	v := verdict{Items: make([]verdictItem, n)}
	i, j := strings.Index(raw, "{"), strings.LastIndex(raw, "}")
	if i < 0 || j <= i {
		return v, errors.New("no verdict in the answer")
	}
	var m map[string]any
	snippet := raw[i : j+1]
	if err := json.Unmarshal([]byte(snippet), &m); err != nil {
		if repaired := repairVerdictJSON(snippet); repaired != snippet {
			if err2 := json.Unmarshal([]byte(repaired), &m); err2 == nil {
				err = nil
			}
		}
		if err != nil {
			// Never include json's raw syntax error (it quotes offending bytes from model output).
			return v, errVerdictUnreadable
		}
	}
	v.Moment, _ = m["moment"].(string)
	list, _ := m["verdicts"].([]any)
	judged := 0
	for _, x := range list {
		e, ok := x.(map[string]any)
		if !ok {
			continue
		}
		k := int(anyNum(e["n"]))
		if k < 1 || k > n || v.Items[k-1].Judged {
			continue
		}
		p := cleanFlag(e["reason"])
		if p == "" {
			p = cleanFlag(e["problem"])
		}
		fits, hasFits := readBool(e["fits"])
		faulted := false
		var flags []string
		var flagKeys []string
		seenKey := map[string]bool{}
		for _, field := range []struct {
			key   string
			canon string
			label string
		}{
			{"repeat_move", "repeat_move", "repeats an earlier move"},
			{"already_done", "repeat_move", "repeats an earlier move"},
			{"misses_point", "misses_point", "misses what they just said"},
			{"timing_issue", "timing_issue", "timing is off"},
			{"timing_off", "timing_issue", "timing is off"},
		} {
			val, exists := e[field.key]
			if !exists {
				continue
			}
			if b, isBool := readBool(val); isBool {
				if b {
					faulted = true
					flags = append(flags, field.label)
					if !seenKey[field.canon] {
						seenKey[field.canon] = true
						flagKeys = append(flagKeys, field.canon)
					}
				}
				continue
			}
			if f := cleanFlag(val); f != "" {
				faulted = true
				flags = append(flags, f)
				if !seenKey[field.canon] {
					seenKey[field.canon] = true
					flagKeys = append(flagKeys, field.canon)
				}
			}
		}
		if faulted {
			// A model that explicitly flagged a repeated move, missed point, or timing issue
			// must not sneak that draft through with a stray fits:true.
			fits = false
			hasFits = true
			if p == "" {
				p = strings.Join(flags, "; ")
			}
		}
		if !hasFits { // no clear yes or no: this draft was not judged
			continue
		}
		v.Items[k-1] = verdictItem{Judged: true, Fits: fits, Score: anyNum(e["score"]), Problem: p, Flags: flagKeys}
		judged++
	}
	if judged == 0 {
		return v, errors.New("verdict judged no draft")
	}
	if b := int(anyNum(m["best"])); b >= 1 && b <= n && v.Items[b-1].Fits {
		v.Best = b
	} else {
		top := -1.0
		for k, it := range v.Items {
			if it.Fits && it.Score > top {
				top, v.Best = it.Score, k+1
			}
		}
	}
	return v, nil
}

func anyNum(x any) float64 {
	switch t := x.(type) {
	case float64:
		return t
	case string:
		f, _ := strconv.ParseFloat(strings.TrimSpace(t), 64)
		return f
	case bool:
		if t {
			return 1
		}
	}
	return 0
}

// readBool reads a yes or no; ok is false when there is none (missing, null, "maybe").
func readBool(x any) (v, ok bool) {
	switch t := x.(type) {
	case bool:
		return t, true
	case string:
		switch strings.ToLower(strings.TrimSpace(t)) {
		case "true", "yes":
			return true, true
		case "false", "no":
			return false, true
		}
	case float64:
		if t == 0 || t == 1 {
			return t == 1, true
		}
	}
	return false, false
}

// stretch is the current run of chatting: messages with no pause longer than gapMarkAfter.
type stretch struct {
	start, count int // index of its first message in History, and how many
	before       *Msg
}

func currentStretch(h []Msg) stretch {
	s := stretch{start: len(h)}
	var later time.Time
	for i := len(h) - 1; i >= 0; i-- {
		if strings.TrimSpace(h[i].Text) == "" {
			continue
		}
		if !later.IsZero() && !h[i].At.IsZero() && later.Sub(h[i].At) > gapMarkAfter {
			m := h[i]
			s.before = &m
			break
		}
		s.start = i
		if !h[i].At.IsZero() {
			later = h[i].At
		}
	}
	for _, m := range h[s.start:] {
		if strings.TrimSpace(m.Text) != "" {
			s.count++
		}
	}
	return s
}

// timelineFacts says where the conversation stands in time: when this stretch of chatting began,
// how many messages have passed since, and what came before it. It never quotes opening lines
// verbatim, so it cannot re-prime the writer or checker to repeat them.
func timelineFacts(in Input, now time.Time) string {
	h := in.History
	if len(h) == 0 {
		return ""
	}
	s := currentStretch(h)
	if s.start >= len(h) || h[s.start].At.IsZero() {
		return ""
	}
	first := h[s.start]
	var b strings.Builder
	day := func(t time.Time) string {
		if t.YearDay() == now.YearDay() && t.Year() == now.Year() {
			return "today"
		}
		if y := now.AddDate(0, 0, -1); t.YearDay() == y.YearDay() && t.Year() == y.Year() {
			return "yesterday"
		}
		return t.Format("Mon 2 Jan")
	}
	plural := "messages"
	if s.count == 1 {
		plural = "message"
	}
	shown := " (all shown)"
	if s.before == nil {
		shown = "" // the history may have been cut short: it may have begun earlier
	}
	fmt.Fprintf(&b, "Where the conversation stands: this stretch of chatting began at %s %s and has gone on with no pause over %d hours, %d %s so far%s.",
		first.At.Format("15:04"), day(first.At), int(gapMarkAfter.Hours()), s.count, plural, shown)
	if s.before != nil && !s.before.At.IsZero() {
		fmt.Fprintf(&b, " Before it, the last message was at %s %s, %s earlier.", s.before.At.Format("15:04"), day(s.before.At), gapWords(first.At.Sub(s.before.At)))
	} else if s.start == 0 {
		if in.HistoryTrimmed || strings.TrimSpace(in.TrimmedNote) != "" {
			b.WriteString(" Earlier messages exist before this window.")
		} else {
			b.WriteString(" Nothing earlier is shown.")
		}
	}
	return b.String()
}

// checkMessages builds the checker's request: the whole chat with times, then the drafts.
func checkMessages(in Input, now time.Time, cands []candidate) []map[string]string {
	who := in.Conversation
	if who == "" {
		who = "them"
	}
	sys := fmt.Sprintf(`You review draft text messages before I send them. You get my whole chat with %s (every message with its time) and several drafts for my next message. For each draft decide one thing: would a real person who has been in this exact conversation send it right now?

Read the whole chat from the very first line to the last, and pay attention to the times. For EVERY draft, first state in "opening_act" (3-6 words) what the draft's opening words DO (e.g. "answers their question", "restarts with an opener", "wishes them well"), then check these three boolean flags explicitly:
1. "repeat_move" (true/false): does ANY part of the draft — even just its opening words while the rest replies to their latest line — repeat or reword a conversational move already completed in this stretch (an opener or check-in that already happened, a question already asked or answered, a point I already made, a plan already settled, or echoing back a message already in the chat), unless they are asking again right now?
2. "misses_point" (true/false): read every unanswered message they sent since my last reply one by one. Does the draft ignore what they just said, skip an unanswered question in their latest burst (even one buried before a later line or photo), give a nonsensical reply that doesn't connect to their message, or — when I asked for a rewrite — keep the current draft unchanged or ignore the requested rewrite direction (shorter, playful, direct, etc.)?
3. "timing_issue" (true/false): does the draft get the timing wrong (treating an ongoing chat as brand new, restarting after hours of chatting, using an opener that doesn't fit the time of day for me vs them, or missing a long break or day change), invent facts/plans/pet names not supported by the chat or my notes, sound like an assistant/therapist, or read like internal notes/thinking out loud instead of a text message?

Set "fits": true ONLY when all three booleans are false. Judge every draft independently against the chat — never pass a flawed draft just because another draft looks worse. Write the concrete reason in "reason" (under 12 words) ONLY when "fits" is false; leave "reason": "" when "fits" is true.
A small style quirk (slightly shorter/longer, punctuation, casing, one emoji) never makes a draft unfit by itself: just adjust "score" (0-10).
My style rules, when given, win over everything above. Flirting or explicit talk between adults is fine when the chat is like that.
Do NOT invent problems when a draft genuinely answers the moment like a real person.

Answer with JSON only:
{"moment": "<one sentence: where the conversation is right now and what my reply has to do>", "verdicts": [{"n": 1, "opening_act": "<3-6 words: what the opening words do>", "repeat_move": false, "misses_point": false, "timing_issue": false, "reason": "", "fits": true, "score": 0-10}], "best": <n of the best draft that fits, or 0 if none fits>}`, who)

	var b strings.Builder
	b.WriteString("The chat, oldest first:\n")
	for _, m := range in.History {
		text := strings.TrimSpace(m.Text)
		if text == "" {
			continue
		}
		name := who
		if m.FromMe {
			name = "Me"
		} else if in.IsGroup && m.Sender != "" {
			name = m.Sender
		}
		stamp := "?"
		if !m.At.IsZero() {
			stamp = m.At.Format("Mon 2 Jan 15:04")
		}
		fmt.Fprintf(&b, "[%s] %s: %s\n", stamp, name, strings.ReplaceAll(text, "\n", " / "))
	}
	fmt.Fprintf(&b, "\nIt is now %s for me.", now.Format("Mon 2 Jan 15:04"))
	if t := timelineFacts(in, now); t != "" {
		b.WriteString("\n" + t)
	}
	if tn := strings.TrimSpace(in.TrimmedNote); tn != "" {
		b.WriteString("\n" + tn)
	}
	if blk := in.Profile.promptBlock(); blk != "" {
		b.WriteString("\n\n" + strings.TrimSpace(blk))
	}
	if samples := collectVoiceSamples(in); len(samples) > 0 {
		stats := strings.TrimSpace(voiceStatsLine(samples))
		if i := strings.Index(stats, ")."); i > 0 {
			stats = stats[:i+2] // just the numbers; my messages are in the chat above
		}
		b.WriteString("\n\n" + stats)
	}
	if st := strings.TrimSpace(in.Style); st != "" {
		b.WriteString("\n\nMy own style rules (they win over your criteria):\n" + st)
	}
	if note := toneNote(in.Tone, in.CurrentDraft); note != "" {
		b.WriteString("\nI asked for a rewrite: " + note + " A draft that keeps the current draft unchanged or ignores that request must get misses_point: true and fits: false.")
	}
	b.WriteString("\n\n" + checkMarker + " (my possible next message):\n")
	for i, c := range cands {
		fmt.Fprintf(&b, "%d. %s\n", i+1, strings.ReplaceAll(c.text, "\n", " / "))
	}
	return []map[string]string{{"role": "system", "content": sys}, {"role": "user", "content": strings.TrimSpace(b.String())}}
}

// checkOrder lists who to ask: the non-cooling checker models first, then non-cooling writers,
// then slow checkers. Cooling models are skipped whenever any non-cooling checker is available;
// if every model is cooling, only the earliest-recovering one is returned. Within each group, a
// model that wrote none of the drafts goes first so drafts are checked independently.
func checkOrder(checkModels, writers []string, authors map[string]bool, now time.Time) []string {
	return checkOrderFor(checkModels, writers, authors, "", now)
}

func checkOrderFor(checkModels, writers []string, authors map[string]bool, chatSig string, now time.Time) []string {
	seen := map[string]bool{safetyNet: true}
	var out, slowCheck, cooling []string
	untilOf := map[string]time.Time{}
	healthMu.Lock()
	defer healthMu.Unlock()
	for _, list := range [][]string{checkModels, writers} {
		var fresh, wrote []string
		for _, m := range list {
			m = strings.TrimSpace(m)
			if m == "" || seen[m] {
				continue
			}
			seen[m] = true
			switch until, ok := effectiveCooldown(m, chatSig, now); {
			case ok:
				untilOf[m] = until
				cooling = append(cooling, m)
			case checkCooling(m, now):
				slowCheck = append(slowCheck, m)
			case authors[m]:
				wrote = append(wrote, m)
			default:
				fresh = append(fresh, m)
			}
		}
		out = append(append(out, fresh...), wrote...)
	}
	res := append(out, slowCheck...)
	if len(res) > 0 {
		// Never hammer cooling (e.g. 429) models when at least one non-cooling checker is available.
		return res
	}
	if len(cooling) > 1 {
		slices.SortFunc(cooling, func(a, b string) int {
			return untilOf[a].Compare(untilOf[b])
		})
		return cooling[:1]
	}
	return cooling
}

// checkDrafts asks models in checkOrder (at most checkTries) until one gives a usable verdict.
func checkDrafts(ctx context.Context, key string, models, writers []string, in Input, now time.Time, cands []candidate) (verdict, string, int, error) {
	if len(models) == 0 { // no checker set up: the check is off
		return verdict{}, "", 0, errNoChecker
	}
	if chatSigFrom(ctx) == "" {
		ctx = withChatSig(ctx, chatSignature(in))
	}
	msgs := checkMessages(in, now, cands)
	var fails gatherError
	calls := 0
	authors := map[string]bool{}
	for _, c := range cands {
		authors[c.model] = true
	}
	for _, m := range checkOrderFor(models, writers, authors, chatSigFrom(ctx), time.Now()) {
		if calls >= checkTries {
			break
		}
		if ctx.Err() != nil {
			return verdict{}, "", calls, ctx.Err()
		}
		if !tryConsumeBudget(ctx) {
			break
		}
		calls++
		t0 := time.Now()
		call := checkCall
		if IsBackupModel(m) {
			call.timeout = backupCheckWait
		}
		raw, err := completeWith(ctx, key, m, msgs, call)
		if err != nil {
			if ctx.Err() != nil {
				return verdict{}, "", calls, ctx.Err()
			}
			if !IsBackupModel(m) && keyIsOut(ctx, key, err) {
				noteKeyCooldown(key, openRouterRest(time.Now()))
				return verdict{}, "", calls, errCheckLimit
			}
			if !IsBackupModel(m) {
				if wait, acctLimit := isAccountPerMinLimit(err); acctLimit {
					noteMinuteCooldown(key, wait)
					fails = append(fails, modelFail{model: m, err: err})
					return verdict{}, "", calls, fails
				}
			}
			if IsBackupModel(m) || !errors.Is(err, context.DeadlineExceeded) {
				noteFailure(m, err)
			} else {
				noteCheckCooldown(m, 2*time.Minute)
			}
			slog.Warn("ai check: asking the next model", "model", m, "ms", time.Since(t0).Milliseconds(), "err", errLogSummary(err))
			fails = append(fails, modelFail{model: m, err: err})
			continue
		}
		v, perr := parseVerdict(raw, len(cands))
		if perr != nil {
			noteCheckCooldown(m, 10*time.Minute)
			slog.Warn("ai check: unusable answer, asking the next model", "model", m, "ms", time.Since(t0).Milliseconds(), "chars", len([]rune(raw)), "err", errLogSummary(perr))
			fails = append(fails, modelFail{model: m, err: perr})
			continue
		}
		noteSuccessFor(m, chatSigFrom(ctx), float64(time.Since(t0).Milliseconds()))
		return v, m, calls, nil
	}
	if len(fails) == 0 {
		return verdict{}, "", calls, errNoChecker
	}
	return verdict{}, "", calls, fails
}

var (
	errCheckLimit        = errors.New("OpenRouter's free requests for today are used up")
	errCheckTime         = errors.New("the check ran out of time")
	errNoChecker         = errors.New("no AI is set up to check drafts")
	errVerdictUnreadable = errors.New("verdict unreadable: malformed JSON")
)

// parrot returns the message a draft merely says again ("" when it says something of its own):
// one of my own messages from the current stretch of chatting, or a long message of theirs handed
// straight back; for a rewrite, also the draft it was asked to change.
func parrot(draft string, in Input) string {
	dw := normWords(draft)
	if in.Tone != "" && strings.TrimSpace(in.CurrentDraft) != "" && similarAtLeast(dw, normWords(in.CurrentDraft), 0.9) {
		return in.CurrentDraft
	}
	if len(strings.Fields(dw)) < 3 {
		return ""
	}
	h := in.History
	from := max(currentStretch(h).start, 0)
	n := 0
	for i := len(h) - 1; i >= from; i-- {
		if strings.TrimSpace(h[i].Text) == "" {
			continue
		}
		if n++; n > parrotRecent {
			from = i + 1
			break
		}
	}
	same := func(m string, mine bool) bool {
		mw := normWords(m)
		words := len(strings.Fields(mw))
		if words < 3 || (!mine && words < parrotLongWords) {
			return false
		}
		return similarAtLeast(dw, mw, 0.8)
	}
	run, runMine := "", false
	for _, m := range h[min(from, len(h)):] {
		if strings.TrimSpace(m.Text) == "" {
			continue
		}
		if same(m.Text, m.FromMe) {
			return m.Text
		}
		if run != "" && m.FromMe == runMine {
			run += "\n" + m.Text
		} else {
			run, runMine = m.Text, m.FromMe
		}
		if run != m.Text && same(run, runMine) {
			return run
		}
	}
	return ""
}

const (
	parrotRecent    = 8
	parrotLongWords = 8
)

type judged struct {
	candidate
	item verdictItem
	best bool
}

func isNoopToneRewrite(text string, in Input) bool {
	return in.Tone != "" && strings.TrimSpace(in.CurrentDraft) != "" &&
		similarAtLeast(normWords(text), normWords(in.CurrentDraft), 0.9)
}

func matchesDismissed(text string, in Input) bool {
	if in.Profile == nil || len(in.Profile.Rejected) == 0 {
		return false
	}
	nw := normWords(text)
	if nw == "" {
		return false
	}
	words := len(strings.Fields(nw))
	for _, r := range in.Profile.Rejected {
		rw := normWords(r)
		if rw == "" {
			continue
		}
		if words < 3 || len(strings.Fields(rw)) < 3 {
			if nw == rw {
				return true
			}
			continue
		}
		if similarAtLeast(nw, rw, 0.85) {
			return true
		}
	}
	return false
}

func rankJudged(js []judged, in Input, checked bool) []Option {
	hasFresh := false
	for _, j := range js {
		if !j.parroted && !j.selfRepeat && !matchesDismissed(j.text, in) && !isNoopToneRewrite(j.text, in) {
			hasFresh = true
			break
		}
	}
	cands := make([]candidate, 0, len(js))
	type view struct {
		bonus   float64
		judged  bool
		fits    bool
		problem string
	}
	views := map[string]view{}
	for _, j := range js {
		noop := isNoopToneRewrite(j.text, in)
		dismissed := matchesDismissed(j.text, in)
		// Never offer a no-op tone rewrite, recently dismissed draft, self-flagged repeat, or
		// parroted draft alongside a fresh one (unless a non-rewrite repeat was explicitly approved
		// by the checker).
		if hasFresh && (noop || dismissed || ((j.parroted || j.selfRepeat) && !(checked && j.item.Judged && j.item.Fits))) {
			continue
		}
		if noop {
			j.item = verdictItem{Judged: true, Fits: false, Score: 0, Problem: "kept the current draft unchanged"}
		}
		cands = append(cands, j.candidate)
		if !checked || !j.item.Judged {
			var bonus float64
			if j.unlabeled {
				bonus -= 20
			}
			if j.parroted || j.selfRepeat {
				bonus -= 25
			}
			if dismissed {
				bonus -= 25
			}
			if bonus != 0 {
				views[j.model+"\x00"+j.text] = view{bonus: bonus}
			}
			continue
		}
		v := view{judged: true, fits: j.item.Fits, bonus: 1.5 * math.Max(0, math.Min(10, j.item.Score))}
		if j.best {
			v.bonus += 3
		}
		if dismissed {
			v.bonus -= 20
		}
		if !j.item.Fits {
			v.bonus -= 30
			v.problem = j.item.Problem
			if v.problem == "" {
				v.problem = "didn't fit the conversation"
			}
		}
		views[j.model+"\x00"+j.text] = v
	}
	opts := rankOptionsWith(cands, in, func(c candidate) (float64, bool) {
		v := views[c.model+"\x00"+c.text]
		return v.bonus, v.judged
	})
	for i := range opts {
		if v, ok := views[opts[i].Model+"\x00"+opts[i].Text]; ok && v.judged {
			opts[i].Fits = v.fits
			opts[i].Unfit, opts[i].Problem = !v.fits, v.problem
		}
	}
	return opts
}

func carryVetoes(js2, js1 []judged) {
	for i := range js2 {
		if js2[i].item.Judged {
			continue
		}
		for _, j := range js1 {
			if j.item.Judged && !j.item.Fits && similarAtLeast(normWords(j.text), normWords(js2[i].text), 0.9) {
				js2[i].item = verdictItem{Judged: true, Problem: j.item.Problem}
				break
			}
		}
	}
}

// applyPriorVetoes marks any candidate (including backup rewrites) that nearly duplicates a
// draft already rejected in an earlier round so a rewrite can never sneak a vetoed line back in.
func applyPriorVetoes(js []judged, prior []Rejection) {
	if len(prior) == 0 {
		return
	}
	for i := range js {
		if js[i].item.Judged && !js[i].item.Fits {
			continue
		}
		nw := normWords(js[i].text)
		for _, r := range prior {
			if similarAtLeast(nw, normWords(r.Text), 0.9) {
				why := strings.TrimSpace(r.Why)
				if why == "" {
					why = "repeated a rejected draft"
				}
				js[i].item = verdictItem{Judged: true, Fits: false, Problem: why}
				js[i].best = false
				break
			}
		}
	}
}
