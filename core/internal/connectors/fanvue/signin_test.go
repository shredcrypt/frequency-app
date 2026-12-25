package fanvue

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"testing"
	"time"
)

// With a wrong Client ID Fanvue never comes back, so the first sign-in is still waiting on the redirect
// port when the next one starts. The next one must take the port over right away, every time.
func TestNewSignInTakesOverTheWaitingOne(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()
	app := App{ClientID: "id", ClientSecret: "s", Redirect: fmt.Sprintf("http://localhost:%d/api/oauth/callback", port)}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var prev <-chan AuthOutcome
	for i := range 20 {
		_, done, err := BeginAuth(ctx, app)
		if err != nil {
			t.Fatalf("sign-in %d: %v", i, err)
		}
		if prev != nil {
			select {
			case o := <-prev:
				if !errors.Is(o.Err, ErrReplaced) {
					t.Fatalf("sign-in %d: the old one ended with %v", i, o.Err)
				}
			case <-time.After(2 * time.Second):
				t.Fatalf("sign-in %d: the old one is still waiting", i)
			}
		}
		prev = done
	}

	// The newest one is the one that answers on the port.
	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/api/oauth/callback?state=other", port))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	select {
	case o := <-prev:
		if o.Err == nil || errors.Is(o.Err, ErrReplaced) {
			t.Fatalf("the newest sign-in didn't answer: %v", o.Err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("nothing answered on the port")
	}
}
