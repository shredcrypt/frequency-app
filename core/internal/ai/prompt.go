package ai

import (
	"fmt"
	"strings"
	"time"
)

// The Mac's drafts send the chat as real turns: their messages are "user" turns and mine are
// "assistant" turns, so the model writes my next turn the way I write mine. A flat transcript
// ("[Sat 19 Dec, 08:16] Me: …") taught models to copy the time and the name into the draft.
// SystemPrompt below is the older single-block prompt the iPhone still uses.

// gapMarkAfter is the pause that starts a new stretch of chatting for timelineFacts/FindEcho/parrot.
const gapMarkAfter = 3 * time.Hour

// compactGapMarkAfter is the shorter pause after which a turn carries "(45 min later)" so timing
// stays natural inside an ongoing chat without printing copyable clock/name stamps.
const compactGapMarkAfter = 20 * time.Minute

func buildMessages(in Input) []map[string]string {
	now := in.Now
	if now.IsZero() {
		now = time.Now()
	}
	msgs := []map[string]string{{"role": "system", "content": chatSystem(in, now)}}
	return append(msgs, transcriptTurns(in)...)
}

// transcriptTurns merges adjacent runs of messages from one side into one turn, WITHOUT merging
// across pauses >= compactGapMarkAfter on either side. Timing dividers use compact "(5 hours later)"
// markers in user turns so providers always see alternating user/assistant turns without copyable
// clock/name stamps.
func transcriptTurns(in Input) []map[string]string {
	var out []map[string]string
	var prev time.Time
	for _, m := range in.History {
		text := strings.TrimSpace(m.Text)
		if text == "" {
			continue
		}
		gap := ""
		if !prev.IsZero() && !m.At.IsZero() && m.At.Sub(prev) >= compactGapMarkAfter {
			gap = "(" + gapWords(m.At.Sub(prev)) + " later)"
		}
		role := "user"
		if m.FromMe {
			role = "assistant"
		} else if in.IsGroup && m.Sender != "" {
			text = m.Sender + ": " + text
		}
		if !m.At.IsZero() {
			prev = m.At
		}
		if role == "user" {
			if gap != "" {
				text = gap + " " + text
			}
			if n := len(out); n > 0 && out[n-1]["role"] == "user" {
				out[n-1]["content"] += "\n" + text
				continue
			}
			out = append(out, map[string]string{"role": "user", "content": text})
			continue
		}
		// My own turn after a pause: insert a minimal user-role divider so consecutive assistant
		// messages never merge across a long gap while turns stay alternating.
		if gap != "" {
			if n := len(out); n > 0 && out[n-1]["role"] == "user" {
				out[n-1]["content"] += "\n" + gap
			} else {
				out = append(out, map[string]string{"role": "user", "content": gap})
			}
			out = append(out, map[string]string{"role": "assistant", "content": text})
			continue
		}
		if n := len(out); n > 0 && out[n-1]["role"] == "assistant" {
			out[n-1]["content"] += "\n" + text
			continue
		}
		out = append(out, map[string]string{"role": "assistant", "content": text})
	}
	if len(out) == 0 || out[0]["role"] != "user" {
		opener := "(chat begins with my message)"
		if in.HistoryTrimmed || strings.TrimSpace(in.TrimmedNote) != "" {
			opener = "(earlier messages not shown)"
		}
		out = append([]map[string]string{{"role": "user", "content": opener}}, out...)
	}
	if out[len(out)-1]["role"] != "user" {
		out = append(out, map[string]string{"role": "user", "content": "(no reply from them yet; write the next message I'd send them now)"})
	}
	return out
}

// feedbackStyleNote summarizes how I edit drafts using aggregate numeric trends only — zero words
// or topics from past edits are ever quoted into the prompt.
func feedbackStyleNote(fb []FeedbackPair) string {
	var valid, draftedWords, sentWords, emojiDrop, emojiAdd, exclDrop, periodDrop int
	for _, pair := range fb {
		d := strings.TrimSpace(pair.Drafted)
		s := strings.TrimSpace(pair.Sent)
		if d == "" || s == "" {
			continue
		}
		valid++
		draftedWords += len(strings.Fields(d))
		sentWords += len(strings.Fields(s))
		de, se := hasEmoji(d), hasEmoji(s)
		if de && !se {
			emojiDrop++
		} else if !de && se {
			emojiAdd++
		}
		if strings.Contains(d, "!") && !strings.Contains(s, "!") {
			exclDrop++
		}
		if strings.HasSuffix(d, ".") && !strings.HasSuffix(s, ".") {
			periodDrop++
		}
	}
	if valid == 0 {
		return ""
	}
	var notes []string
	if draftedWords > 0 {
		ratio := float64(sentWords) / float64(draftedWords)
		switch {
		case ratio <= 0.72:
			notes = append(notes, fmt.Sprintf("you shorten drafts (about %d%% as long)", int(ratio*100+0.5)))
		case ratio >= 1.35:
			notes = append(notes, fmt.Sprintf("you expand drafts (about %d%% as long)", int(ratio*100+0.5)))
		}
	}
	if emojiDrop >= 2 && emojiDrop > emojiAdd {
		notes = append(notes, "you usually remove emoji")
	} else if emojiAdd >= 2 && emojiAdd > emojiDrop {
		notes = append(notes, "you often add an emoji")
	}
	if exclDrop >= 2 && exclDrop*2 >= valid {
		notes = append(notes, "you usually drop exclamation marks")
	}
	if periodDrop >= 2 && periodDrop*2 >= valid {
		notes = append(notes, "you usually drop trailing periods")
	}
	if len(notes) == 0 {
		return ""
	}
	return "Patterns from my past edits (style only): " + strings.Join(notes, "; ") + "."
}

func gapWords(d time.Duration) string {
	switch {
	case d < time.Hour:
		m := max(int(d.Minutes()), 1)
		return fmt.Sprintf("%d min", m)
	case d < 24*time.Hour:
		h := int(d.Hours())
		if h == 1 {
			return "1 hour"
		}
		return fmt.Sprintf("%d hours", h)
	case d < 48*time.Hour:
		return "a day"
	default:
		return fmt.Sprintf("%d days", int(d.Hours()/24))
	}
}

// myHistoryCount counts non-empty, non-placeholder messages I sent inside History.
func myHistoryCount(h []Msg) int {
	n := 0
	for _, m := range h {
		if m.FromMe && strings.TrimSpace(m.Text) != "" && !strings.HasPrefix(strings.TrimSpace(m.Text), "[") {
			n++
		}
	}
	return n
}

// chatSystem is everything the model must know besides the chat itself.
// It deliberately avoids echoing messages already in the transcript, unrelated past edits,
// or old rejected drafts verbatim, since negative-list repetition primes free models to repeat them.
func chatSystem(in Input, now time.Time) string {
	who := in.Conversation
	if who == "" {
		who = "them"
	}
	if in.IsGroup {
		who = fmt.Sprintf("the group chat %q (each of their lines starts with who wrote it)", in.Conversation)
	}
	var b strings.Builder
	fmt.Fprintf(&b, `You ghost-write text messages for me. In this chat the user turns are messages from %s and the assistant turns are messages I really sent. Write my next message.

Answer in exactly this shape:
DONE: <very short list of conversational moves already completed in this stretch — e.g. openers, check-ins, answered questions, settled plans — or "none">
NEED: <one short sentence: what their latest unanswered message(s) actually do and what my reply has to do>
REPEATS: <"yes" if your draft repeats or rewords anything in DONE (and they didn't ask again), otherwise "no">
REPLY: <exactly the text I'd type and send>
Only the REPLY line is sent. It has no quotes, no name, no time or date, no label like "Me:", no DONE/NEED/REPEATS text, no explanation, no options.

Rules:
- Fit the whole conversation from start to finish, not just the last line. Never redo any conversational move listed in DONE (unless they explicitly ask again).
- Answer what they actually said or asked in their latest message(s), including any question buried above a photo or a short follow-up line.
- Copy my exact length, casing, punctuation, slang and emoji habits from my messages in this chat. Match my real reply depth — never answer news or a meaningful moment with a bare one-word acknowledgement when an actual reaction fits.
- Text like a real person, never an assistant, therapist or customer support. No pep talks, no therapy-speak, no unasked advice, no lists.
- Never invent facts, plans, events or details about my life that aren't in the chat or notes below.
- No pet names or nicknames unless I already use that exact word with this person.
- Photos show as [photo: what it shows]: react naturally to what's in it. A bare [photo], [video] or [voice note] means you can't see it: don't guess what's in it.
- If the chat is flirty or sexual between adults, match that energy naturally; explicit is fine there.
- Never say or hint that you're an AI.`, who)

	fmt.Fprintf(&b, "\n\nIt is now %s for me.", now.Format("Mon 2 Jan, 15:04"))
	if n := len(in.History); n > 0 {
		last := in.History[n-1]
		if !last.At.IsZero() {
			whose := "Their"
			if last.FromMe {
				whose = "My"
			}
			fmt.Fprintf(&b, " %s last message was sent %s.", whose, ago(last.At, now))
		}
	}
	b.WriteString(" Pauses show as (45 min later) or (5 hours later); don't talk as if an old message just arrived.")
	if t := timelineFacts(in, now); t != "" {
		b.WriteString("\n" + t)
	}
	if tn := strings.TrimSpace(in.TrimmedNote); tn != "" {
		b.WriteString("\n" + tn)
	}

	if blk := in.Profile.promptBlock(); blk != "" {
		b.WriteString("\n\n" + strings.TrimSpace(blk))
	}
	// Numeric voice stats only — never repeat lines already visible in the chat transcript.
	if samples := collectVoiceSamples(in); len(samples) > 0 {
		stats := strings.TrimSpace(voiceStatsLine(samples))
		if i := strings.Index(stats, ")."); i > 0 {
			stats = stats[:i+2]
		}
		b.WriteString("\n\n" + stats)
	}
	if note := feedbackStyleNote(in.Feedback); note != "" {
		b.WriteString("\n" + note)
	}
	if len(in.Rejected) > 0 || len(in.Avoid) > 0 {
		// Fixed non-quoting category guidance only: free-text checker reasons and summaries may
		// quote the chat (re-priming repeats), so they stay on the UI card and never enter here.
		b.WriteString("\nFix these problems from the previous try (write something fresh that fits):\n")
		seen := map[string]bool{}
		add := func(line string) {
			if !seen[line] {
				seen[line] = true
				fmt.Fprintf(&b, "- %s\n", line)
			}
		}
		for _, r := range in.Rejected {
			if len(r.Flags) == 0 {
				add("the previous try didn't fit this moment of the conversation — write something fresh that responds to their latest message")
				continue
			}
			for _, f := range r.Flags {
				switch f {
				case "repeat_move":
					add("the previous try repeated a conversational move that already happened in this stretch — move forward instead")
				case "misses_point":
					add("the previous try missed what their latest unanswered message(s) actually say or ask — answer them directly")
				case "timing_issue":
					add("the previous try misread the timing or pause in the conversation — fit the real time gap shown")
				default:
					add("the previous try didn't fit this moment of the conversation — write something fresh that responds to their latest message")
				}
			}
		}
		if len(in.Avoid) > 0 {
			add("the previous try repeated something I already said — say something new instead")
		}
	}
	if s := strings.TrimSpace(in.Style); s != "" {
		b.WriteString("\nMy own style rules (these win over everything above):\n" + s + "\n")
	}
	if in.OneParagraph {
		b.WriteString("\nWrite it as one single line: no line breaks.")
	}
	if in.NoPeriods {
		b.WriteString("\nNever use periods (full stops). End without punctuation, or with ? or ! when it fits.")
	}
	if note := toneNote(in.Tone, in.CurrentDraft); note != "" {
		b.WriteString("\n\nYOUR TASK: " + note)
	}
	return strings.TrimSpace(b.String())
}
