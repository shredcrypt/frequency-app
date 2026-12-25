package engine

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"frequency/core/internal/connector"
	"frequency/core/internal/connectors/fanvue"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

func fanvueEngine(t *testing.T) *Engine {
	t.Helper()
	st, err := store.New(filepath.Join(t.TempDir(), "p.db"), bytes.Repeat([]byte{4}, 32))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return New(st, ipc.NewPeer(bytes.NewReader(nil), io.Discard), map[string]Factory{
		"fanvue": func(store.Account, connector.Sink) (connector.Connector, error) { return &fakeMail{}, nil },
	}, t.TempDir())
}

func writeFanvueEnv(t *testing.T, e *Engine, text string) {
	t.Helper()
	if err := os.WriteFile(e.fanvueEnv(), []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

func fanvueOutcome(o fanvue.AuthOutcome) <-chan fanvue.AuthOutcome {
	c := make(chan fanvue.AuthOutcome, 1)
	c <- o
	return c
}

// A wrong ID or secret must never stick: correcting fanvue.env and signing in again has to work.
func TestFanvueWrongAppCanBeCorrected(t *testing.T) {
	e, ctx := fanvueEngine(t), context.Background()
	if _, err := e.fanvueApp(ctx); err == nil || !strings.Contains(err.Error(), "docs/fanvue-setup.md") {
		t.Fatalf("no app: want the setup steps, got %v", err)
	}

	writeFanvueEnv(t, e, "OAUTH_CLIENT_ID=wrong\nOAUTH_CLIENT_SECRET=s\n")
	app, err := e.fanvueApp(ctx)
	if err != nil || app.ClientID != "wrong" {
		t.Fatalf("file not used: %+v %v", app, err)
	}
	e.finishFanvueLogin(app, fanvueOutcome(fanvue.AuthOutcome{Err: errors.New("invalid_client")}), "", 0)
	if _, err := fanvue.LoadApp(ctx, e.store); err == nil {
		t.Fatal("a failed sign-in saved the wrong app")
	}

	writeFanvueEnv(t, e, "OAUTH_CLIENT_ID=right\nOAUTH_CLIENT_SECRET=s\nMISTRAL_API_KEY=m\n")
	if app, err = e.fanvueApp(ctx); err != nil || app.ClientID != "right" {
		t.Fatalf("corrected file not used: %+v %v", app, err)
	}
	e.finishFanvueLogin(app, fanvueOutcome(fanvue.AuthOutcome{Me: fanvue.Me{UUID: "u1", Handle: "me"}, Session: "{}"}), "", 0)
	if saved, err := fanvue.LoadApp(ctx, e.store); err != nil || saved.ClientID != "right" {
		t.Fatalf("a good sign-in wasn't saved: %+v %v", saved, err)
	}

	// The file is deleted after signing in: the saved app takes over.
	if err := os.Remove(e.fanvueEnv()); err != nil {
		t.Fatal(err)
	}
	if app, err = e.fanvueApp(ctx); err != nil || app.ClientID != "right" || app.MistralKey != "m" {
		t.Fatalf("saved app not used: %+v %v", app, err)
	}

	// A new secret later: the file wins again and the saved Mistral key stays.
	writeFanvueEnv(t, e, "OAUTH_CLIENT_ID=right\nOAUTH_CLIENT_SECRET=new\n")
	if app, err = e.fanvueApp(ctx); err != nil || app.ClientSecret != "new" || app.MistralKey != "m" {
		t.Fatalf("new secret not used: %+v %v", app, err)
	}

	// An unusable file says so instead of quietly using the old app.
	writeFanvueEnv(t, e, "OAUTH_CLIENT_ID=right\n")
	if _, err = e.fanvueApp(ctx); err == nil || !strings.Contains(err.Error(), "fanvue.env") {
		t.Fatalf("broken file: want a reason, got %v", err)
	}
}
