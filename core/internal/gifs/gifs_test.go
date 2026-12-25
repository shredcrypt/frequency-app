package gifs

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestNeedsKey(t *testing.T) {
	if _, err := Search(context.Background(), "", "cat"); err == nil {
		t.Fatal("searched without a key")
	}
}

func TestDownloadPicksTheChosenFile(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/a.mp4":
			w.Write([]byte("mp4-a"))
		case "/a.gif":
			w.Write([]byte("gif-a"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	dir := t.TempDir()
	r := Result{ID: "a/../x", GIF: srv.URL + "/a.gif", MP4: srv.URL + "/a.mp4"}

	p, err := Download(context.Background(), dir, r, true)
	if err != nil {
		t.Fatal(err)
	}
	if filepath.Dir(p) != dir || filepath.Base(p) != "gif-ax.mp4" {
		t.Fatalf("saved at %s", p)
	}
	if b, _ := os.ReadFile(p); string(b) != "mp4-a" {
		t.Fatalf("wrong file: %q", b)
	}
	if p, err = Download(context.Background(), dir, r, false); err != nil || filepath.Ext(p) != ".gif" {
		t.Fatalf("gif: %s %v", p, err)
	}

	if _, err := Download(context.Background(), dir, Result{ID: "b", GIF: srv.URL + "/missing.gif"}, false); err == nil {
		t.Fatal("a 404 page was saved as the GIF")
	}
	if _, err := Download(context.Background(), dir, Result{ID: "c"}, true); err == nil {
		t.Fatal("downloaded a GIF with no address")
	}
}
