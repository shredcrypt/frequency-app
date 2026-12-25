package whatsapp

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"

	"frequency/core/internal/connector"
	fstore "frequency/core/internal/store"
)

func box(kind string, body []byte) []byte {
	b := binary.BigEndian.AppendUint32(nil, uint32(8+len(body)))
	return append(append(b, kind...), body...)
}

func film(t *testing.T, name string, codecs string, moovLast bool) string {
	t.Helper()
	moov, mdat := box("moov", []byte(codecs)), box("mdat", bytes.Repeat([]byte("hvc1"), 1000)) // film data that looks like a codec name
	parts := [][]byte{box("ftyp", []byte("isom")), moov, mdat}
	if moovLast {
		parts = [][]byte{box("ftyp", []byte("isom")), mdat, moov}
	}
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, bytes.Join(parts, nil), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestShapeFor(t *testing.T) {
	h264 := film(t, "a.mp4", "vide avc1 soun mp4a", false)
	for _, c := range []struct {
		path, mime string
		size       int64
		want       string
	}{
		{h264, "video/mp4", 1 << 20, "video"},
		{film(t, "b.mp4", "vide avc1", true), "video/mp4", 1 << 20, "video"}, // no sound, index at the end
		{h264, "video/mp4", 90 << 20, "document"},                            // too big to play in the chat
		{film(t, "c.mp4", "vide hvc1 soun mp4a", false), "video/mp4", 1 << 20, "document"},
		{film(t, "d.mp4", "vide avc1 soun ac-3", false), "video/mp4", 1 << 20, "document"},
		{h264, "video/quicktime", 1 << 20, "document"},
		{"/x/photo.jpg", "image/jpeg", 1 << 20, "image"},
		{"/x/photo.heic", "image/heic", 1 << 20, "document"},
		{"/x/gif-1.mp4", "video/mp4", 1 << 20, "gif"},
		{"/x/a.pdf", "application/pdf", 1 << 20, "document"},
		{"/x/missing.mp4", "video/mp4", 1 << 20, "document"},
	} {
		if got := shapeFor(c.path, c.mime, c.size); got != c.want {
			t.Errorf("%s %s %d = %s, want %s", filepath.Base(c.path), c.mime, c.size, got, c.want)
		}
	}
}

// What we build must read back (as it does on your other devices) with its caption, kind and reply.
func TestBuiltMediaReadsBack(t *testing.T) {
	up := whatsmeow.UploadResponse{URL: "u", DirectPath: "d", FileLength: 5}
	info := &waE2E.ContextInfo{StanzaID: proto.String("ABC")}
	for shape, kind := range map[string]string{"image": "image", "video": "video", "document": "file"} {
		msg := buildMedia(shape, "a.bin", connector.Media{Mime: "video/mp4", Width: 4, Height: 3, DurationMS: 2600}, "hello", up, info)
		if inner := msg.GetDocumentWithCaptionMessage().GetMessage(); inner != nil {
			msg = inner // whatsmeow unwraps it like this for incoming messages
		}
		body, got := textOf(msg)
		if body != "hello" || got != kind || mediaOf(msg) == nil {
			t.Errorf("%s: body=%q kind=%q", shape, body, got)
		}
		if ci := contextInfo(msg); ci.GetStanzaID() != "ABC" {
			t.Errorf("%s: the reply was lost", shape)
		}
	}
	if v := buildMedia("video", "a", connector.Media{DurationMS: 2600}, "", up, nil).GetVideoMessage(); v.GetSeconds() != 3 || v.Caption != nil {
		t.Errorf("seconds %d caption %v", v.GetSeconds(), v.Caption)
	}
}

func TestMessageNameIsTheSameOnEveryTry(t *testing.T) {
	w := &Connector{acct: fstore.Account{RemoteID: "1@s.whatsapp.net"}}
	a := w.messageID(connector.Outgoing{MessageID: 5, TS: 10, ChatRemoteID: "c"})
	if b := w.messageID(connector.Outgoing{MessageID: 5, TS: 10, ChatRemoteID: "c"}); a != b {
		t.Fatalf("%s != %s", a, b)
	}
	if b := w.messageID(connector.Outgoing{MessageID: 6, TS: 11, ChatRemoteID: "c"}); a == b {
		t.Fatal("two messages share a name")
	}
	if !strings.HasPrefix(string(a), "3EB0") || len(a) != 22 {
		t.Fatalf("odd name %s", a)
	}
}

func TestWatchTransportCountsUploads(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		_, _ = io.WriteString(w, strings.Repeat("x", len(b)/1000))
	}))
	defer srv.Close()
	var last, total atomic.Int64
	ctx := context.WithValue(context.Background(), uploadKey{}, &uploadWatch{moved: func(s, t int64) { last.Store(s); total.Store(t) }})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL, bytes.NewReader(make([]byte, 300_000)))
	resp, err := (&http.Client{Transport: watchTransport{http.DefaultTransport}}).Do(req)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if len(b) != 300 || last.Load() != 300_000 || total.Load() != 300_000 {
		t.Fatalf("server got %d000, counted %d of %d", len(b), last.Load(), total.Load())
	}
}
