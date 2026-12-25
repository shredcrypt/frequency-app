package mailfmt

import (
	"strings"
	"testing"
	"time"
)

func TestBuildParseRoundTrip(t *testing.T) {
	raw, id, err := Build(Compose{
		From: `"Me" <me@example.com>`, To: []string{"you@example.com"}, Cc: []string{"Boss <boss@example.com>"},
		Subject: "Lunch? ☕", Text: "Café at 1?\nSee you", HTML: "<b>Café</b> at 1?",
		Reply: &Original{RFCID: "<root@x>", Refs: "<a@x>", Subject: "Lunch", From: "you@example.com", Date: time.Now(), Text: "hungry?"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if id == "" || !strings.Contains(string(raw), "In-Reply-To: <root@x>") || !strings.Contains(string(raw), "References: <a@x> <root@x>") {
		t.Fatalf("threading headers missing:\n%s", raw)
	}
	p, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if p.Header.Subject != "Lunch? ☕" || !strings.Contains(p.Body.Text, "Café at 1?") || !strings.Contains(p.Body.Text, "> hungry?") {
		t.Fatalf("parsed = %+v", p)
	}
	if !strings.Contains(p.Body.HTML, "<b>Café</b>") || len(p.Header.Cc) != 1 {
		t.Fatalf("html/cc lost: %+v", p.Header)
	}
}

func TestReplyInsertsQuotedBlockBeforeClosingBody(t *testing.T) {
	doc := `<!doctype html><html><body><div>Card</div></body></html>`
	raw, _, err := Build(Compose{
		From:    `Sam from Example <sam@example.com>`,
		To:      []string{"you@example.com"},
		Subject: "Re: Welcome",
		Text:    "Thanks for replying.",
		HTML:    doc,
		Reply:   &Original{RFCID: "<r@x>", Subject: "Welcome", From: "you@example.com", Date: time.Now(), Text: "Original line"},
	})
	if err != nil {
		t.Fatal(err)
	}
	p, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	bodyIdx := strings.LastIndex(p.Body.HTML, "</body>")
	quoteIdx := strings.Index(p.Body.HTML, "<blockquote")
	if quoteIdx < 0 || bodyIdx < 0 || quoteIdx > bodyIdx {
		t.Fatalf("quoted block should appear before </body>:\n%s", p.Body.HTML)
	}
	if !strings.Contains(p.Header.From, "sam@example.com") {
		t.Fatalf("from lost: %q", p.Header.From)
	}
}

func TestHelpers(t *testing.T) {
	if s := CleanSubject("RE: Fwd: re: Plans"); s != "Plans" {
		t.Fatalf("CleanSubject = %q", s)
	}
	got := HTMLToText(`<style>x{}</style><p>Hello&nbsp;<b>there</b></p><script>alert(1)</script><div>Line 2</div>`)
	if got != "Hello there\nLine 2" {
		t.Fatalf("HTMLToText = %q", got)
	}
}

func TestFixName(t *testing.T) {
	cases := map[[2]string]string{
		{"photo.pjpeg", "image/jpeg"}: "photo.jpg",
		{"video.mpg4", "video/mp4"}:   "video.mp4",
		{"voice.wav", "audio/ogg"}:    "voice.wav",
		{"report.pdf", "application/pdf"}: "report.pdf",
		{"photo", "image/png"}:        "photo.png",
	}
	for in, want := range cases {
		if got := FixName(in[0], in[1]); got != want {
			t.Errorf("FixName(%q, %q) = %q, want %q", in[0], in[1], got, want)
		}
	}
}
