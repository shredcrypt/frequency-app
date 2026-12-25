package gmail

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"net"
	"net/http"
	"strings"
	"time"

	"golang.org/x/oauth2"

	"frequency/core/internal/brand"
	"frequency/core/internal/store"
)

const settingApp = "gmail.oauth_app"

func LoadApp(ctx context.Context, st *store.Store) (OAuthApp, error) {
	var a OAuthApp
	v, ok, err := st.Setting(ctx, settingApp)
	if err != nil {
		return a, err
	}
	if !ok {
		return a, errors.New("Google setup isn't done yet (Settings → Mail → Google setup)")
	}
	err = json.Unmarshal([]byte(v), &a)
	return a, err
}

func SaveApp(ctx context.Context, st *store.Store, a OAuthApp) error {
	a.ClientID, a.ClientSecret, a.ProjectID = strings.TrimSpace(a.ClientID), strings.TrimSpace(a.ClientSecret), strings.TrimSpace(a.ProjectID)
	if !strings.HasSuffix(a.ClientID, ".apps.googleusercontent.com") {
		return errors.New("that doesn't look like a Google OAuth client ID (it ends in .apps.googleusercontent.com)")
	}
	b, _ := json.Marshal(a)
	return st.SetSetting(ctx, settingApp, string(b))
}

// AuthResult is what a finished browser sign-in produced.
type AuthResult struct {
	Email        string
	RefreshToken string
	PubSub       bool
}

// BeginAuth starts a loopback OAuth flow (PKCE) in the user's own browser.
// It returns the URL to open and a channel that yields the result (or error) once Google redirects back.
func BeginAuth(ctx context.Context, app OAuthApp, withPubSub bool, loginHint string) (string, <-chan AuthOutcome, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	redirect := fmt.Sprintf("http://127.0.0.1:%d/oauth", ln.Addr().(*net.TCPAddr).Port)
	scopes := []string{scopeModify}
	if withPubSub {
		scopes = append(scopes, scopePubSub)
	}
	cfg := app.config(redirect, scopes)
	verifier := oauth2.GenerateVerifier()
	stateBytes := make([]byte, 16)
	rand.Read(stateBytes)
	state := hex.EncodeToString(stateBytes)
	opts := []oauth2.AuthCodeOption{oauth2.AccessTypeOffline, oauth2.S256ChallengeOption(verifier),
		oauth2.SetAuthURLParam("prompt", "consent select_account"),
		oauth2.SetAuthURLParam("include_granted_scopes", "true")}
	if loginHint != "" {
		opts = append(opts, oauth2.SetAuthURLParam("login_hint", loginHint))
	}
	url := cfg.AuthCodeURL(state, opts...)

	out := make(chan AuthOutcome, 1)
	srv := &http.Server{ReadHeaderTimeout: 10 * time.Second}
	srv.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if brand.ServeIcon(w, r) {
			return
		}
		if r.URL.Path != "/oauth" {
			http.NotFound(w, r)
			return
		}
		q := r.URL.Query()
		finish := func(res AuthResult, err error) {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			msg := "Signed in. You can close this tab and go back to Frequency."
			if err != nil {
				msg = "Sign-in failed: " + html.EscapeString(err.Error())
			}
			fmt.Fprintf(w, `<!doctype html><meta charset=utf-8><title>Frequency</title>`+brand.Head+`<body style="font:16px -apple-system;padding:40px">%s</body>`, msg)
			select {
			case out <- AuthOutcome{res, err}:
			default:
			}
			go func() { time.Sleep(time.Second); srv.Close() }()
		}
		if q.Get("state") != state {
			finish(AuthResult{}, errors.New("state mismatch"))
			return
		}
		if e := q.Get("error"); e != "" {
			finish(AuthResult{}, errors.New(e))
			return
		}
		tok, err := cfg.Exchange(r.Context(), q.Get("code"), oauth2.VerifierOption(verifier))
		if err != nil {
			finish(AuthResult{}, err)
			return
		}
		if tok.RefreshToken == "" {
			finish(AuthResult{}, errors.New("Google didn't return a refresh token; remove Frequency's access at myaccount.google.com/permissions and try again"))
			return
		}
		c := newClient(cfg.TokenSource(r.Context(), tok))
		var p profile
		if err := c.get(r.Context(), "profile", &p); err != nil {
			finish(AuthResult{}, err)
			return
		}
		granted, _ := tok.Extra("scope").(string)
		finish(AuthResult{Email: strings.ToLower(p.EmailAddress), RefreshToken: tok.RefreshToken,
			PubSub: strings.Contains(granted, "pubsub")}, nil)
	})
	go srv.Serve(ln)
	go func() {
		select {
		case <-ctx.Done():
		case <-time.After(10 * time.Minute):
		}
		srv.Close()
		select {
		case out <- AuthOutcome{Err: errors.New("sign-in timed out")}:
		default:
		}
	}()
	return url, out, nil
}

type AuthOutcome struct {
	Res AuthResult
	Err error
}

func (o AuthOutcome) Result() (AuthResult, error) { return o.Res, o.Err }

// tokenSource builds an auto-refreshing token source from a stored refresh token.
func tokenSource(app OAuthApp, refresh string) oauth2.TokenSource {
	cfg := app.config("", nil)
	return oauth2.ReuseTokenSource(nil, cfg.TokenSource(context.Background(), &oauth2.Token{RefreshToken: refresh}))
}
