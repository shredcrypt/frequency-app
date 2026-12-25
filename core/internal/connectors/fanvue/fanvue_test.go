package fanvue

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestImportEnv(t *testing.T) {
	p := filepath.Join(t.TempDir(), ".env.local")
	os.WriteFile(p, []byte("OAUTH_CLIENT_ID=abc\nOAUTH_CLIENT_SECRET=\"s3\"\n# c\nMISTRAL_API_KEY=m\n"), 0o600)
	a, err := ImportEnv(p)
	if err != nil || a.ClientID != "abc" || a.ClientSecret != "s3" || a.MistralKey != "m" || a.Redirect != DefaultRedirect {
		t.Fatalf("%+v %v", a, err)
	}
}

func TestDescribe(t *testing.T) {
	yes, img, txt := true, "image", "hey"
	m := apiMessage{Text: &txt, HasMedia: &yes, MediaType: &img}
	m.Pricing = &struct {
		USD struct {
			Price int `json:"price"`
		} `json:"USD"`
	}{}
	m.Pricing.USD.Price = 1500
	kind, body := describe(m)
	if kind != "text" || body != "📷 Photo · 💰 $15.00\nhey" {
		t.Fatalf("%q %q", kind, body)
	}
}

func TestClientDoTruncatedBodyError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Length", "100")
		_, _ = w.Write([]byte(`{"data":[`))
		if hj, ok := w.(http.Hijacker); ok {
			if conn, _, err := hj.Hijack(); err == nil {
				conn.Close()
			}
		}
	}))
	defer srv.Close()

	cl := &client{
		base: srv.URL,
		tok:  token{Access: "tok", Expiry: time.Now().Add(time.Hour).UnixMilli()},
	}
	var out page[chatSummary]
	err := cl.do(context.Background(), "GET", "/chats", nil, &out)
	if err == nil {
		t.Fatal("expected read error on truncated body")
	}
	if strings.Contains(err.Error(), "unexpected end of JSON input") {
		t.Fatalf("expected transport read error, got JSON parse error: %v", err)
	}
}

func useTokenServer(t *testing.T, h http.HandlerFunc) {
	t.Helper()
	srv := httptest.NewServer(h)
	prev := tokenURL
	tokenURL = srv.URL + "/oauth2/token"
	t.Cleanup(func() {
		srv.Close()
		tokenURL = prev
	})
}

func TestTokenRefreshWaitsLongerThanChatCalls(t *testing.T) {
	tr, ok := tokenHTTP.Transport.(*http.Transport)
	if !ok || tr.ResponseHeaderTimeout < time.Minute {
		t.Fatalf("sign-in refresh must wait at least a minute for Fanvue's reply, got %#v", tokenHTTP.Transport)
	}
	chat, ok := httpc.Transport.(*http.Transport)
	if !ok || chat.ResponseHeaderTimeout >= tr.ResponseHeaderTimeout {
		t.Fatal("chat calls should still give up sooner than the sign-in refresh")
	}
}

func TestRefreshKeepsNewSignIn(t *testing.T) {
	var calls atomic.Int32
	useTokenServer(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"access_token":"a2","refresh_token":"r2","expires_in":"3600"}`))
	})
	var saved token
	cl := &client{
		app:  App{ClientID: "id", ClientSecret: "sec"},
		tok:  token{Access: "a1", Refresh: "r1", Expiry: time.Now().Add(-time.Minute).UnixMilli()},
		save: func(t token) { saved = t },
	}
	got, err := cl.access(context.Background(), false)
	if err != nil || got != "a2" || saved.Refresh != "r2" {
		t.Fatalf("got %q saved %+v err %v", got, saved, err)
	}
	got, err = cl.access(context.Background(), false)
	if err != nil || got != "a2" || calls.Load() != 1 {
		t.Fatalf("second access got %q calls %d err %v", got, calls.Load(), err)
	}
}

func TestRefreshTimeoutDoesNotSignOutOrRetry(t *testing.T) {
	var calls atomic.Int32
	useTokenServer(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		time.Sleep(300 * time.Millisecond)
		w.WriteHeader(http.StatusOK)
	})
	cl := &client{
		hc:  &http.Client{Timeout: 40 * time.Millisecond},
		app: App{ClientID: "id"},
		tok: token{Access: "a1", Refresh: "r1", Expiry: time.Now().Add(-time.Minute).UnixMilli()},
	}
	_, err := cl.access(context.Background(), false)
	if err == nil || errors.Is(err, errSignedOut) || !strings.Contains(err.Error(), "can't reach Fanvue") {
		t.Fatal(err)
	}
	_, err = cl.access(context.Background(), true)
	if errors.Is(err, errSignedOut) || calls.Load() != 1 {
		t.Fatalf("calls %d err %v", calls.Load(), err)
	}
}

func TestRefreshAlreadyUsedAdoptsSavedSignIn(t *testing.T) {
	var calls atomic.Int32
	same := token{Access: "old", Refresh: "r-old", Expiry: time.Now().Add(-time.Minute).UnixMilli()}
	newer := token{Access: "saved-access", Refresh: "r-new", Expiry: time.Now().Add(time.Hour).UnixMilli()}
	var rotated atomic.Bool
	useTokenServer(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		rotated.Store(true)
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"error":"invalid_grant","error_description":"The refresh token was already used."}`))
	})
	cl := &client{
		app: App{ClientID: "id"},
		tok: same,
		reload: func() (token, bool) {
			if rotated.Load() {
				return newer, true
			}
			return same, true
		},
	}
	got, err := cl.access(context.Background(), false)
	if err != nil || got != "saved-access" || calls.Load() != 1 {
		t.Fatalf("got %q calls %d err %v", got, calls.Load(), err)
	}
}

func TestRefreshAlreadyUsedSignsOutOnce(t *testing.T) {
	var calls atomic.Int32
	useTokenServer(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"error":"invalid_grant","error_description":"The refresh token is malformed or not valid."}`))
	})
	same := token{Access: "old", Refresh: "r1", Expiry: time.Now().Add(-time.Minute).UnixMilli()}
	cl := &client{
		app:    App{ClientID: "id"},
		tok:    same,
		reload: func() (token, bool) { return same, true },
	}
	_, err := cl.access(context.Background(), false)
	if !errors.Is(err, errSignedOut) || calls.Load() != 1 {
		t.Fatalf("calls %d err %v", calls.Load(), err)
	}
}

func TestRefreshSingleFlight(t *testing.T) {
	var calls atomic.Int32
	useTokenServer(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		time.Sleep(80 * time.Millisecond)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"access_token":"a2","refresh_token":"r2","expires_in":3600}`))
	})
	cl := &client{
		app: App{ClientID: "id"},
		tok: token{Access: "a1", Refresh: "r1", Expiry: time.Now().Add(-time.Minute).UnixMilli()},
	}
	var wg sync.WaitGroup
	errCh := make(chan error, 2)
	for range 2 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			got, err := cl.access(context.Background(), false)
			if err != nil || got != "a2" {
				errCh <- errors.New("bad result")
			}
		}()
	}
	wg.Wait()
	close(errCh)
	if err := <-errCh; err != nil {
		t.Fatal(err)
	}
	if calls.Load() != 1 {
		t.Fatalf("refresh ran %d times", calls.Load())
	}
}
