package ai

import (
	"fmt"
	"strings"
)

// Profile is what is known about one chat's person and how the user writes to them. It is built
// by the engine from the saved contact facts, the user's own messages in that chat and the
// drafts they threw away (ai_events), and it only shapes a draft: nothing is ever sent for the user.
type Profile struct {
	Place       string   `json:"place,omitempty"`       // "Texas"
	TheirNow    string   `json:"their_now,omitempty"`   // "Fri 14:05" on their clock
	PersonaNow  string   `json:"persona_now,omitempty"` // "Fri 15:05" on your own clock
	Notes       string   `json:"notes,omitempty"`
	Samples     int      `json:"samples,omitempty"`      // my messages the numbers below come from
	MedianWords int      `json:"median_words,omitempty"` // my usual length in this chat
	MaxWords    int      `json:"max_words,omitempty"`    // my long end (90th percentile)
	EmojiRate   float64  `json:"emoji_rate,omitempty"`   // share of my messages with an emoji
	Rejected    []string `json:"rejected,omitempty"`     // drafts I dismissed or cleared, newest last
}

// minProfileSamples is how many of the user's messages a chat needs before its numbers are trusted.
const minProfileSamples = 15

func (p *Profile) trusted() bool { return p != nil && p.Samples >= minProfileSamples }

// promptBlock is the per-person part of the prompt ("" when there is nothing to say).
func (p *Profile) promptBlock() string {
	if p == nil {
		return ""
	}
	var b strings.Builder
	if p.Place != "" || p.TheirNow != "" {
		b.WriteString("About them:")
		if p.Place != "" {
			fmt.Fprintf(&b, " they are in %s.", p.Place)
		}
		if p.TheirNow != "" {
			fmt.Fprintf(&b, " Right now it is %s where they are", p.TheirNow)
			if p.PersonaNow != "" {
				fmt.Fprintf(&b, " and %s where I am", p.PersonaNow)
			}
			b.WriteString(".")
		}
		b.WriteString("\n")
	}
	if p.Notes != "" {
		b.WriteString("Keep in mind: " + p.Notes + "\n")
	}
	if p.trusted() {
		fmt.Fprintf(&b, "Length: my messages to this person are usually about %d words and rarely over %d. Match that depth when the moment calls for it.\n", max(p.MedianWords, 1), max(p.MaxWords, 3))
		switch {
		case p.EmojiRate < 0.12:
			b.WriteString("Emoji: I almost never use them with this person. Use none.\n")
		case p.EmojiRate < 0.35:
			b.WriteString("Emoji: I use them only now and then with this person. Usually none.\n")
		}
	}
	return b.String()
}

// Finish is the last, deterministic pass on a finished draft: with enough history it removes
// emoji when the user hardly uses them with this person (unless the entire reply is emoji, so a
// valid answer is never wiped empty). It never truncates text, so answers, dates and follow-ups
// can never be chopped off before the checker or user sees them.
func Finish(t string, p *Profile) string {
	if !p.trusted() {
		return t
	}
	if p.EmojiRate < 0.12 {
		if stripped := strings.TrimSpace(reSpaces.ReplaceAllString(stripEmoji(t), " ")); stripped != "" {
			return stripped
		}
	}
	return strings.TrimSpace(reSpaces.ReplaceAllString(t, " "))
}

func stripEmoji(t string) string {
	return strings.Map(func(r rune) rune {
		switch {
		case isEmojiRune(r), r == 0x200D, r >= 0xFE00 && r <= 0xFE0F, r == 0x20E3:
			return -1
		}
		return r
	}, t)
}
