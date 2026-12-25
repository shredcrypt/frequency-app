package linkpreview

import (
	"bytes"
	"strings"
	"testing"
)

func TestReadHTMLHeadStopsAtHeadEnd(t *testing.T) {
	head := `<html><head><title>Hello</title><meta property="og:title" content="World"></head>`
	hugeBody := strings.Repeat("<div>lots of body content</div>", 20000) // ~600 KB
	got := readHTMLHead(bytes.NewBufferString(head + hugeBody))
	if string(got) != head {
		t.Fatalf("read %d bytes, want %d bytes stopping at </head>", len(got), len(head))
	}
}

func TestClip(t *testing.T) {
	if got := clip("  hello \n\t world  ", 12); got != "hello world" {
		t.Fatalf("got %q", got)
	}
	if got := clip(strings.Repeat("a", 20)+" b", 10); got != strings.Repeat("a", 10)+"…" {
		t.Fatalf("got %q", got)
	}
}
