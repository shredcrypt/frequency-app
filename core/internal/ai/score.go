package ai

import (
	"math"
	"regexp"
	"sort"
	"strings"
)

// Cleaning: whatever a model wraps around the message (a "[Sat 19 Dec, 08:16]" stamp, a "Me:"
// label, a "(2 hours later)" note, quotes, a second transcript line) is removed, so only the text
// the user would send is left.

var (
	reLeadStamp  = regexp.MustCompile(`^\s*[\[⟨][^\]⟩\n]{1,40}[\]⟩]\s*`)
	reParenStamp = regexp.MustCompile(`(?i)^\s*\((?:(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,?\s+\d{1,2}[^)\n]{0,30}|\d{1,2}:\d{2}[^)\n]{0,20})\)\s*`)
	reLeadGap    = regexp.MustCompile(`(?i)^\s*\((?:\d+|a|an|a few)\s+(?:mins?|minutes?|hours?|days?|weeks?)\s+later\)\s*`)
	reLeadPrefix = regexp.MustCompile(`(?i)^\s*(?:draft|reply|response|message|my reply|my message|next message)\s*:\s*`)
)

// stripWrappingQuotes removes only matching wrapping quote pairs ("..." or “...”) around the
// whole string, leaving unpaired or interior quotes (like `you mean "the thing"`) intact.
func stripWrappingQuotes(s string) string {
	for {
		t := strings.TrimSpace(s)
		r := []rune(t)
		if len(r) >= 2 && ((r[0] == '"' && r[len(r)-1] == '"') || (r[0] == '“' && r[len(r)-1] == '”')) {
			s = string(r[1 : len(r)-1])
			continue
		}
		return t
	}
}

func cleanDraft(s string, in Input) string {
	s = clean(s)
	labels := speakerLabels(in)
	lines := strings.Split(s, "\n")
	var keep []string
	for i, l := range lines {
		t, hadLabel := stripLead(l, labels)
		if i > 0 && hadLabel != "" && hadLabel != "me" {
			break // the model went on writing their side of the chat
		}
		if i > 0 && hadLabel == "me" && len(keep) > 0 {
			break // a second "Me:" line is a second message, not part of this one
		}
		if strings.TrimSpace(t) == "" && len(keep) == 0 {
			continue
		}
		keep = append(keep, t)
	}
	s = strings.TrimSpace(strings.Join(keep, "\n"))
	return stripWrappingQuotes(s)
}

// stripLead removes stamps and labels from the start of one line. It reports which label it
// removed ("me", "them" or "").
func stripLead(l string, labels map[string]string) (string, string) {
	found := ""
	for range 4 {
		before := l
		l = reLeadStamp.ReplaceAllString(l, "")
		l = reParenStamp.ReplaceAllString(l, "")
		l = reLeadGap.ReplaceAllString(l, "")
		l = reLeadPrefix.ReplaceAllString(l, "")
		if i := strings.Index(l, ":"); i > 0 && i <= 40 {
			if who, ok := labels[strings.ToLower(strings.TrimSpace(strings.Trim(l[:i], "*_ ")))]; ok {
				l = strings.TrimSpace(l[i+1:])
				if found == "" {
					found = who
				}
			}
		}
		l = strings.TrimLeft(l, " \t")
		if l == before {
			break
		}
	}
	return stripWrappingQuotes(strings.Trim(l, " \t")), found
}

func speakerLabels(in Input) map[string]string {
	labels := map[string]string{"me": "me", "me (you)": "me", "assistant": "me", "user": "them", "them": "them"}
	add := func(n string) {
		n = strings.ToLower(strings.TrimSpace(n))
		if n != "" && n != "me" {
			labels[n] = "them"
			if f := strings.Fields(n); len(f) > 1 {
				labels[f[0]] = "them"
			}
		}
	}
	add(in.Conversation)
	for _, m := range in.History {
		if !m.FromMe {
			add(m.Sender)
		}
	}
	return labels
}

// Scoring: higher is better. Ranks candidates by length, emoji, punctuation, format match against
// the user's own habits, and avoiding verbatim echoes of their recent words — zero hard-coded
// phrase or pet-name lists (the dynamic cross-model checker evaluates tone and fit).

// scoreDraft rates one cleaned draft for this chat.
func scoreDraft(text string, in Input) float64 { return scoreShape(text, in) + scoreWording(text, in) }

// scoreWording checks only for verbatim echoes of the user's own recent words when no checker ran.
// Zero hard-coded phrase, opener, or pet-name lists.
func scoreWording(text string, in Input) float64 {
	// Copies of my own recent words; a checker that read the chat may approve saying it again.
	if FindEcho(text, in) != "" {
		return -6
	}
	return 0
}

// isDoubledReply reports whether a model accidentally emitted the same reply twice back to back
// (e.g. "Sounds good, see you at 6.Sounds good, see you at 6." or separated by whitespace).
// Short repeats like "ha ha" or "bye bye" are ignored (< 12 runes or < 3 words per half).
func isDoubledReply(s string) bool {
	t := strings.TrimSpace(s)
	r := []rune(t)
	if len(r) < 20 {
		return false
	}
	// Exact split with optional whitespace right around the midpoint.
	mid := len(r) / 2
	for _, off := range []int{0, -1, 1} {
		k := mid + off
		if k <= 0 || k >= len(r) {
			continue
		}
		a := strings.ToLower(strings.TrimSpace(string(r[:k])))
		b := strings.ToLower(strings.TrimSpace(string(r[k:])))
		if a == b && len([]rune(a)) >= 10 && len(strings.Fields(a)) >= 3 {
			return true
		}
	}
	return false
}

// scoreShape rates length, emoji, punctuation and copies of my words against my own habits.
func scoreShape(text string, in Input) float64 {
	words := len(strings.Fields(text))
	if words == 0 {
		return -100
	}
	score := 0.0
	if isDoubledReply(text) {
		score -= 30
	}
	target := targetWords(in)
	// Length: being twice as long costs about 1.4 points; shorter is penalised half as much.
	ratio := math.Log(float64(words+1) / float64(target+1))
	if ratio > 0 {
		score -= 2 * ratio
	} else {
		score += ratio
	}
	for _, s := range in.Avoid {
		if similarAtLeast(normWords(s), normWords(text), 0.6) {
			score -= 4
		}
	}
	mine := strings.ToLower(myText(in))
	emojiRate := myEmojiRate(in)
	if hasEmoji(text) && emojiRate < 0.15 {
		score -= 1.5
	}
	if n := strings.Count(text, "!"); n > 1 && strings.Count(mine, "!") == 0 {
		score -= 0.7
	}
	if strings.Contains(text, "\n") && !iWriteMultiline(in) {
		score -= 0.5
	}
	if strings.ContainsAny(text, "[]") || reLeadStamp.MatchString(text) {
		score -= 3
	}
	return score
}

// rankOptions scores every candidate, drops near-duplicates and returns them best first.
// Ties go to the model listed first.
func rankOptions(cands []candidate, in Input) []Option { return rankOptionsWith(cands, in, nil) }

// rankOptionsWith is rankOptions with the checker's view of each candidate: an extra score, and
// whether it judged it (then the old word lists don't count).
func rankOptionsWith(cands []candidate, in Input, extra func(candidate) (float64, bool)) []Option {
	type scored struct {
		Option
		rank int
	}
	var all []scored
	for _, c := range cands {
		s := scoreShape(c.text, in) - 0.15*float64(c.rank)
		judged := false
		if extra != nil {
			var add float64
			add, judged = extra(c)
			s += add
		}
		if !judged {
			s += scoreWording(c.text, in)
		}
		all = append(all, scored{Option{Text: c.text, Model: c.model, Score: math.Round(s*100) / 100, Ms: c.ms}, c.rank})
	}
	sort.SliceStable(all, func(i, j int) bool {
		if all[i].Score != all[j].Score {
			return all[i].Score > all[j].Score
		}
		return all[i].rank < all[j].rank
	})
	var out []Option
	for _, s := range all {
		dup := false
		for _, o := range out {
			if similarAtLeast(normWords(o.Text), normWords(s.Text), 0.8) {
				dup = true
				break
			}
		}
		if !dup {
			out = append(out, s.Option)
		}
	}
	return out
}

func targetWords(in Input) int {
	if in.Profile.trusted() && in.Profile.MedianWords > 0 {
		return in.Profile.MedianWords
	}
	var counts []int
	for _, m := range in.History {
		if m.FromMe && !strings.HasPrefix(m.Text, "[") {
			counts = append(counts, len(strings.Fields(m.Text)))
		}
	}
	for _, s := range in.MySamples {
		counts = append(counts, len(strings.Fields(s)))
	}
	if len(counts) < 3 {
		return 8
	}
	sort.Ints(counts)
	return max(counts[len(counts)/2], 1)
}

func iWriteMultiline(in Input) bool {
	for _, m := range in.History {
		if m.FromMe && strings.Contains(strings.TrimSpace(m.Text), "\n") {
			return true
		}
	}
	return false
}

func myText(in Input) string {
	var b strings.Builder
	for _, m := range in.History {
		if m.FromMe {
			b.WriteString(m.Text + "\n")
		}
	}
	for _, s := range in.MySamples {
		b.WriteString(s + "\n")
	}
	return b.String()
}

func myEmojiRate(in Input) float64 {
	if in.Profile.trusted() {
		return in.Profile.EmojiRate
	}
	n, with := 0, 0
	for _, s := range strings.Split(myText(in), "\n") {
		if strings.TrimSpace(s) == "" {
			continue
		}
		n++
		if hasEmoji(s) {
			with++
		}
	}
	if n < 3 {
		return 1 // too little to judge: never punish
	}
	return float64(with) / float64(n)
}

func hasEmoji(s string) bool {
	for _, r := range s {
		if isEmojiRune(r) {
			return true
		}
	}
	return false
}

func hasWord(s, w string) bool {
	for _, x := range wordsOf(s) {
		if x == w {
			return true
		}
	}
	return false
}
