package signalmeow

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"
)

// tusServer behaves like cdn3: creation with upload, HEAD for the offset, PATCH for the rest.
// cut[i] = break the connection after this many body bytes of the i-th upload request (0 = don't).
type tusServer struct {
	mu      sync.Mutex
	data    []byte
	length  int64
	made    bool
	cut     []int
	posts   int
	patches int
	hang    bool // first upload request: take some bytes, then go silent
}

func (s *tusServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodHead {
		s.mu.Lock()
		defer s.mu.Unlock()
		if !s.made {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("Upload-Offset", strconv.Itoa(len(s.data)))
		return
	}
	s.mu.Lock()
	if r.Method == http.MethodPost {
		s.posts++
		s.made, s.data = true, nil
		s.length, _ = strconv.ParseInt(r.Header.Get("Upload-Length"), 10, 64)
	} else {
		s.patches++
		if off, _ := strconv.Atoi(r.Header.Get("Upload-Offset")); off != len(s.data) {
			s.mu.Unlock()
			w.WriteHeader(http.StatusConflict)
			return
		}
	}
	cut := 0
	if len(s.cut) > 0 {
		cut, s.cut = s.cut[0], s.cut[1:]
	}
	hang := s.hang
	s.hang = false
	s.mu.Unlock()
	body := io.Reader(r.Body)
	if cut > 0 {
		body = io.LimitReader(r.Body, int64(cut))
	}
	got, _ := io.ReadAll(body)
	s.mu.Lock()
	s.data = append(s.data, got...)
	s.mu.Unlock()
	if hang {
		time.Sleep(700 * time.Millisecond)
	}
	if cut > 0 {
		panic(http.ErrAbortHandler)
	}
	w.Header().Set("Upload-Offset", strconv.Itoa(len(s.data)))
	w.WriteHeader(http.StatusNoContent)
}

func pending(t *testing.T, plain []byte, srv *httptest.Server) *PendingAttachment {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "movie.mp4")
	if err := os.WriteFile(path, plain, 0o600); err != nil {
		t.Fatal(err)
	}
	p, err := prepareAttachment(context.Background(), path, dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(p.Close)
	p.http = srv.Client()
	p.getForm = func(context.Context, int64) (*attachmentV4UploadAttributes, error) {
		return &attachmentV4UploadAttributes{Cdn: 3, Key: "key1", SignedUploadLocation: srv.URL + "/upload/attachments"}, nil
	}
	return p
}

func quickWaits(t *testing.T) {
	w, s := uploadWaits, uploadStall
	uploadWaits = []time.Duration{time.Millisecond, time.Millisecond, time.Millisecond}
	t.Cleanup(func() { uploadWaits, uploadStall = w, s })
}

func TestAttachmentFileResumesAndDecrypts(t *testing.T) {
	quickWaits(t)
	for _, size := range []int{1, 540, 541, 542, 4096, 256 << 10, 3<<20 + 17} {
		plain := make([]byte, size)
		rand.Read(plain)
		h := &tusServer{}
		if size > 1<<20 {
			h.cut = []int{700_000, 900_000, 100_000}
		}
		srv := httptest.NewServer(h)
		p := pending(t, plain, srv)
		var last int64
		ptr, err := p.Upload(context.Background(), func(sent, total int64) { last = sent })
		srv.Close()
		if err != nil {
			t.Fatalf("size %d: %v", size, err)
		}
		if h.posts != 1 {
			t.Fatalf("size %d: started over %d times instead of resuming", size, h.posts)
		}
		if size > 1<<20 && h.patches != 3 {
			t.Fatalf("expected 3 resumed requests, got %d", h.patches)
		}
		if last != p.size || int64(len(h.data)) != p.size || h.length != p.size {
			t.Fatalf("size %d: progress %d server %d length %d want %d", size, last, len(h.data), h.length, p.size)
		}
		got, err := decryptAttachment(h.data, ptr.Key, ptr.Digest, false, ptr.GetSize())
		if err != nil || !bytes.Equal(got, plain) {
			t.Fatalf("size %d: what arrived doesn't open again: %v", size, err)
		}
	}
}

func TestAttachmentFileContinuesOnNextCall(t *testing.T) {
	quickWaits(t)
	plain := make([]byte, 2<<20)
	rand.Read(plain)
	h := &tusServer{cut: []int{1_000_000}}
	srv := httptest.NewServer(h)
	defer srv.Close()
	p := pending(t, plain, srv)
	ctx, cancel := context.WithCancel(context.Background())
	_, err := p.Upload(ctx, func(sent, _ int64) {
		if sent > 900_000 {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("stopping gave %v", err)
	}
	time.Sleep(50 * time.Millisecond)
	if _, err := p.Upload(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	if h.posts != 1 || int64(len(h.data)) != p.size {
		t.Fatalf("posts=%d got=%d want=%d", h.posts, len(h.data), p.size)
	}
}

func TestAttachmentFileStallIsNoticed(t *testing.T) {
	quickWaits(t)
	uploadStall = 150 * time.Millisecond
	old := uploadAnswer
	uploadAnswer = 150 * time.Millisecond
	defer func() { uploadAnswer = old }()
	plain := make([]byte, 1<<20)
	h := &tusServer{hang: true}
	srv := httptest.NewServer(h)
	defer srv.Close()
	p := pending(t, plain, srv)
	start := time.Now()
	if _, err := p.Upload(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took > 3*time.Second {
		t.Fatalf("took %v", took)
	}
}

func TestAttachmentFileTooLarge(t *testing.T) {
	quickWaits(t)
	srv := httptest.NewServer(&tusServer{})
	defer srv.Close()
	p := pending(t, []byte("x"), srv)
	p.getForm = func(context.Context, int64) (*attachmentV4UploadAttributes, error) {
		return nil, &UploadStatusError{"upload form", 413}
	}
	if _, err := p.Upload(context.Background(), nil); !errors.Is(err, ErrAttachmentTooLarge) {
		t.Fatalf("got %v", err)
	}
}

func TestPaddedSizeNeverShorter(t *testing.T) {
	for n := int64(1); n < 3_000_000; n += 7 {
		if paddedAttachmentSize(n) < n {
			t.Fatalf("%d", n)
		}
	}
}
