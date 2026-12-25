package ai

import (
	"strings"
	"testing"
)

func trustedProfile() *Profile {
	return &Profile{Samples: 40, MedianWords: 5, MaxWords: 10, EmojiRate: 0.05, Place: "Texas", TheirNow: "Fri 14:05", PersonaNow: "Fri 15:05",
		Notes: "likes cars", Rejected: []string{"omg that sounds so amazing, tell me everything about it right now"}}
}

func TestFinishStripsEmojiWhenRare(t *testing.T) {
	if got := Finish("haha good one 😂", trustedProfile()); got != "haha good one" {
		t.Fatalf("got %q", got)
	}
	p := trustedProfile()
	p.EmojiRate = 0.5
	if got := Finish("haha 😂", p); got != "haha 😂" {
		t.Fatalf("emoji kept for someone who uses them, got %q", got)
	}
}

func TestFinishNeverTruncatesLongDraft(t *testing.T) {
	in1 := "no sorry, I can't do friday but saturday at 3 works great"
	if got := Finish(in1, trustedProfile()); got != in1 {
		t.Fatalf("Finish truncated comma answer: got %q, want %q", got, in1)
	}
	in2 := "haha yes of course. I leave on the 14th and get back the 22nd"
	if got := Finish(in2, trustedProfile()); got != in2 {
		t.Fatalf("Finish truncated multi-sentence answer: got %q, want %q", got, in2)
	}
}

func TestFinishLeavesShortOrUntrustedAlone(t *testing.T) {
	if got := Finish("long long long long long long long long long long long long 😂", &Profile{Samples: 3, MaxWords: 3}); !strings.Contains(got, "😂") {
		t.Fatalf("untrusted profile changed the draft: %q", got)
	}
	if got := Finish("ok cool", trustedProfile()); got != "ok cool" {
		t.Fatalf("got %q", got)
	}
	if got := Finish("anything", nil); got != "anything" {
		t.Fatalf("nil profile: %q", got)
	}
}

func TestFinishKeepsEmojiWhenFrequent(t *testing.T) {
	p := trustedProfile()
	p.EmojiRate = 0.6
	in := "honestly yeah, that would be so great if we could do it sometime soon 😂"
	if got := Finish(in, p); got != in {
		t.Fatalf("got %q, want %q", got, in)
	}
}

func TestPromptHasPersonBlock(t *testing.T) {
	msgs := buildMessages(Input{Conversation: "Oliver", History: []Msg{{Text: "hey"}}, Profile: trustedProfile()})
	u := msgs[0]["content"]
	for _, want := range []string{"they are in Texas", "Fri 14:05", "Fri 15:05", "likes cars", "about 5 words and rarely over 10", "Use none"} {
		if !strings.Contains(u, want) {
			t.Errorf("prompt missing %q", want)
		}
	}
	if strings.Contains(u, "threw away") {
		t.Error("old rejected drafts must not be dumped verbatim into the writer prompt")
	}
}
