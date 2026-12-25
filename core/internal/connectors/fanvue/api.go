// Package fanvue connects a Fanvue creator account through Fanvue's official API (OAuth).
// Messages are checked every ~15 s (Fanvue's instant webhooks need a public server, which a Mac
// app doesn't have); posts are scheduled with Fanvue's own publishAt, so they go out even when
// the Mac is off. Captions come from Mistral's vision model, like the old Fanvue app.
package fanvue

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/brand"
	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

const (
	apiBase    = "https://api.fanvue.com"
	authBase   = "https://auth.fanvue.com"
	apiVersion = "2025-06-26"
	scopes     = "openid offline_access offline read:self read:media write:media write:post read:chat write:chat read:insights read:fan"
	settingApp = "fanvue.app"
	// DefaultRedirect is the redirect address to enter in your Fanvue app (docs/fanvue-setup.md).
	DefaultRedirect = "http://localhost:3000/api/oauth/callback"
)

// App is the Fanvue developer app (client id/secret) plus the Mistral key used for captions.
type App struct {
	ClientID     string `json:"client_id"`
	ClientSecret string `json:"client_secret"`
	Redirect     string `json:"redirect"`
	MistralKey   string `json:"mistral_key"`
}

func LoadApp(ctx context.Context, st *store.Store) (App, error) {
	var a App
	v, ok, err := st.Setting(ctx, settingApp)
	if err != nil {
		return a, err
	}
	if !ok {
		return a, errors.New("Fanvue isn't set up yet")
	}
	err = json.Unmarshal([]byte(v), &a)
	if a.Redirect == "" {
		a.Redirect = DefaultRedirect
	}
	return a, err
}

func SaveApp(ctx context.Context, st *store.Store, a App) error {
	b, _ := json.Marshal(a)
	return st.SetSetting(ctx, settingApp, string(b))
}

// ImportEnv reads fanvue.env (client id/secret, redirect, Mistral key).
func ImportEnv(path string) (App, error) {
	f, err := os.Open(path)
	if err != nil {
		return App{}, err
	}
	defer f.Close()
	vals := map[string]string{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		vals[strings.TrimSpace(k)] = strings.Trim(strings.TrimSpace(v), `"'`)
	}
	a := App{ClientID: vals["OAUTH_CLIENT_ID"], ClientSecret: vals["OAUTH_CLIENT_SECRET"],
		Redirect: vals["OAUTH_REDIRECT_URI"], MistralKey: vals["MISTRAL_API_KEY"]}
	if a.ClientID == "" || a.ClientSecret == "" {
		return App{}, errors.New("that file has no OAUTH_CLIENT_ID / OAUTH_CLIENT_SECRET")
	}
	if a.Redirect == "" {
		a.Redirect = DefaultRedirect
	}
	return a, nil
}

type token struct {
	Access  string `json:"access"`
	Refresh string `json:"refresh"`
	Expiry  int64  `json:"expiry"` // unix ms
}

// tokenURL is the only Fanvue call that must not be given up early. Fanvue rotates the sign-in
// when it accepts this request. On 9 Dec 2026 a 25s header timeout closed the connection after
// Fanvue had already rotated, so the new sign-in was never saved and the next try was rejected
// with "the refresh token was already used".
var tokenURL = authBase + "/oauth2/token"

func tokenCall(ctx context.Context, app App, form url.Values) (token, error) {
	return tokenCallWith(ctx, tokenHTTP, app, form)
}

func tokenCallWith(ctx context.Context, hc *http.Client, app App, form url.Values) (token, error) {
	if hc == nil {
		hc = tokenHTTP
	}
	req, err := http.NewRequestWithContext(ctx, "POST", tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return token{}, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.SetBasicAuth(app.ClientID, app.ClientSecret)
	resp, err := hc.Do(req)
	if err != nil {
		return token{}, err
	}
	defer resp.Body.Close()
	body, rerr := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if rerr != nil {
		// The request was sent. A short read can mean Fanvue already rotated the sign-in.
		return token{}, fmt.Errorf("Fanvue token read failed: %w", rerr)
	}
	if resp.StatusCode/100 != 2 {
		return token{}, fmt.Errorf("Fanvue sign-in failed: %d %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	access, refresh, secs, err := parseTokenBody(body)
	if err != nil {
		return token{}, err
	}
	if secs <= 0 {
		secs = 3600
	}
	return token{Access: access, Refresh: refresh, Expiry: time.Now().Add(time.Duration(secs) * time.Second).UnixMilli()}, nil
}

func parseTokenBody(body []byte) (access, refresh string, secs int64, err error) {
	var raw map[string]any
	if err = json.Unmarshal(body, &raw); err != nil {
		return "", "", 0, err
	}
	access, _ = raw["access_token"].(string)
	refresh, _ = raw["refresh_token"].(string)
	if access == "" {
		return "", "", 0, errors.New("Fanvue sign-in came back without a session")
	}
	switch v := raw["expires_in"].(type) {
	case float64:
		secs = int64(v)
	case string:
		secs, _ = strconv.ParseInt(strings.TrimSpace(v), 10, 64)
	}
	return access, refresh, secs, nil
}

// Me is the signed-in creator.
type Me struct {
	UUID        string `json:"uuid"`
	Handle      string `json:"handle"`
	DisplayName string `json:"displayName"`
}

// AuthOutcome is the result of a browser sign-in.
type AuthOutcome struct {
	Me      Me
	Session string // token JSON for the encrypted store
	Err     error
}

func b64url(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// ErrReplaced ends a sign-in because a newer one was started.
var ErrReplaced = errors.New("Another Fanvue sign-in was started, so this one stopped. Sign in again.")

// waiting is the sign-in that still holds the redirect port. With a wrong Client ID Fanvue shows its own
// error page and never comes back here, so the next try has to be able to take over.
var waiting struct {
	sync.Mutex
	stop func()
}

// BeginAuth starts the sign-in in your browser, listening on the redirect address the Fanvue
// developer app already has registered (http://localhost:3000/api/oauth/callback).
func BeginAuth(ctx context.Context, app App) (string, <-chan AuthOutcome, error) {
	ru, err := url.Parse(app.Redirect)
	if err != nil || ru.Port() == "" {
		return "", nil, fmt.Errorf("unusable redirect address %q", app.Redirect)
	}
	waiting.Lock()
	defer waiting.Unlock()
	if waiting.stop != nil {
		waiting.stop()
		waiting.stop = nil
	}
	var lns []net.Listener
	for _, addr := range []string{"127.0.0.1:" + ru.Port(), "[::1]:" + ru.Port()} {
		if ln, err := net.Listen("tcp", addr); err == nil {
			lns = append(lns, ln)
		}
	}
	if len(lns) == 0 {
		return "", nil, fmt.Errorf("port %s is in use — Fanvue sign-in returns there. If your local dev site (npm run dev) is running, stop it for a minute, sign in, then start it again", ru.Port())
	}
	vb := make([]byte, 32)
	rand.Read(vb)
	verifier := b64url(vb)
	sum := sha256.Sum256([]byte(verifier))
	sb := make([]byte, 16)
	rand.Read(sb)
	state := hex.EncodeToString(sb)
	q := url.Values{
		"response_type": {"code"}, "client_id": {app.ClientID}, "redirect_uri": {app.Redirect},
		"scope": {scopes}, "state": {state}, "code_challenge": {b64url(sum[:])},
		"code_challenge_method": {"S256"}, "prompt": {"login"},
	}
	authURL := authBase + "/oauth2/auth?" + q.Encode()

	out := make(chan AuthOutcome, 1)
	srv := &http.Server{ReadHeaderTimeout: 10 * time.Second}
	var once sync.Once
	srv.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if brand.ServeIcon(w, r) {
			return
		}
		if r.URL.Path != ru.Path {
			http.NotFound(w, r)
			return
		}
		finish := func(o AuthOutcome) {
			msg := "Signed in to Fanvue. You can close this tab and go back to Frequency."
			if o.Err != nil {
				msg = "Sign-in failed: " + html.EscapeString(o.Err.Error())
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprintf(w, `<!doctype html><meta charset=utf-8><title>Frequency</title>`+brand.Head+`<body style="font:16px -apple-system;padding:40px">%s</body>`, msg)
			once.Do(func() {
				out <- o
				go func() { time.Sleep(time.Second); srv.Close() }()
			})
		}
		p := r.URL.Query()
		if p.Get("state") != state {
			finish(AuthOutcome{Err: errors.New("Fanvue sign-in didn't match. Close the window and sign in again.")})
			return
		}
		if e := p.Get("error"); e != "" {
			finish(AuthOutcome{Err: errors.New(e + ": " + p.Get("error_description"))})
			return
		}
		tok, err := tokenCall(r.Context(), app, url.Values{"grant_type": {"authorization_code"}, "code": {p.Get("code")},
			"redirect_uri": {app.Redirect}, "client_id": {app.ClientID}, "code_verifier": {verifier}})
		if err != nil {
			finish(AuthOutcome{Err: err})
			return
		}
		c := &client{app: app, tok: tok}
		var me Me
		if err := c.do(r.Context(), "GET", "/users/me", nil, &me); err != nil {
			finish(AuthOutcome{Err: err})
			return
		}
		sess, _ := json.Marshal(tok)
		finish(AuthOutcome{Me: me, Session: string(sess)})
	})
	for _, ln := range lns {
		go srv.Serve(ln)
	}
	waiting.stop = func() {
		once.Do(func() { out <- AuthOutcome{Err: ErrReplaced} })
		for _, ln := range lns { // free the port now, even if Serve hasn't started yet
			ln.Close()
		}
		srv.Close()
	}
	go func() {
		select {
		case <-ctx.Done():
		case <-time.After(10 * time.Minute):
		}
		srv.Close()
		once.Do(func() { out <- AuthOutcome{Err: errors.New("The Fanvue sign-in window timed out. Sign in again.")} })
	}()
	return authURL, out, nil
}

// errSignedOut is the only Fanvue error that means the saved sign-in is dead.
// Anything else (timeout, no network) keeps the sign-in and tries later.
var errSignedOut = errors.New("Fanvue signed you out. Sign in again.")

// client calls the Fanvue API, refreshing the access token before it expires.
type client struct {
	app    App
	base   string
	hc     *http.Client // token endpoint only; nil uses tokenHTTP
	mu     sync.Mutex
	tok    token
	save   func(token)          // persist rotated tokens
	reload func() (token, bool) // read the saved token back
	// claim is the cross-process lock so a second Frequency core can't rotate the same sign-in.
	claim            func(ctx context.Context) (func(), bool, error)
	ambiguousRefresh string
	ambiguousAt      time.Time
}

var httpTransport = &http.Transport{
	DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
	TLSHandshakeTimeout:   10 * time.Second,
	ResponseHeaderTimeout: 25 * time.Second,
	IdleConnTimeout:       90 * time.Second,
	MaxIdleConns:          16,
	MaxIdleConnsPerHost:   8,
}

var (
	httpc        = &http.Client{Timeout: 35 * time.Second, Transport: httpTransport}
	uploadClient = &http.Client{Timeout: 10 * time.Minute, Transport: httpTransport}
	// Chat calls give up after 25s. The sign-in refresh must not: Fanvue can accept it and then
	// take longer than that to answer, and giving up throws the new sign-in away.
	tokenHTTP = &http.Client{Timeout: 3*time.Minute + 15*time.Second, Transport: &http.Transport{
		DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
		TLSHandshakeTimeout:   15 * time.Second,
		ResponseHeaderTimeout: 3 * time.Minute,
		IdleConnTimeout:       30 * time.Second,
		MaxIdleConns:          2,
		MaxIdleConnsPerHost:   2,
	}}
)

// refreshMayHaveReachedServer is true when Fanvue might already have rotated the sign-in
// even though we never read the reply. Sending the same sign-in again is what makes Fanvue
// revoke it ("already used").
func refreshMayHaveReachedServer(err error) bool {
	if err == nil {
		return false
	}
	s := err.Error()
	return strings.Contains(s, "timeout awaiting response headers") ||
		strings.Contains(s, "Client.Timeout") ||
		strings.Contains(s, "Fanvue token read failed") ||
		strings.Contains(s, "connection reset") ||
		strings.Contains(s, "broken pipe") ||
		strings.Contains(s, "unexpected EOF")
}

// adoptSaved copies a newer saved sign-in over the one in memory.
func (c *client) adoptSaved() (changed bool) {
	if c.reload == nil {
		return false
	}
	saved, ok := c.reload()
	if !ok || saved.Access == "" {
		return false
	}
	if saved.Refresh == c.tok.Refresh && saved.Access == c.tok.Access && saved.Expiry <= c.tok.Expiry {
		return false
	}
	c.tok = saved
	return true
}

func (c *client) savedIsUsable(force, changed bool) bool {
	if c.tok.Access == "" || time.Now().UnixMilli() >= c.tok.Expiry-60_000 {
		return false
	}
	// A 401 means this access token was rejected. Only a different saved sign-in can skip the refresh.
	return !force || changed
}

func (c *client) waitClaim(ctx context.Context, force bool) (release func(), adopted bool, err error) {
	if c.claim == nil {
		return func() {}, false, nil
	}
	deadline := time.Now().Add(4 * time.Minute)
	for {
		rel, ok, cerr := c.claim(ctx)
		if cerr != nil {
			return nil, false, fmt.Errorf("can't reach Fanvue right now: %w", cerr)
		}
		changed := c.adoptSaved()
		if c.savedIsUsable(force, changed) {
			if ok {
				rel()
			}
			return nil, true, nil
		}
		if ok {
			return rel, false, nil
		}
		if !time.Now().Before(deadline) {
			return nil, false, errors.New("can't reach Fanvue right now: another sign-in refresh is still finishing")
		}
		timer := time.NewTimer(500 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, false, ctx.Err()
		case <-timer.C:
		}
	}
}

func (c *client) access(ctx context.Context, force bool) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	changed := c.adoptSaved()
	if c.savedIsUsable(force, changed) {
		return c.tok.Access, nil
	}
	if c.tok.Refresh == "" {
		if c.tok.Access == "" {
			return "", errSignedOut
		}
		return c.tok.Access, nil
	}
	// A refresh that timed out may already have been accepted. Don't send it again yet.
	if c.ambiguousRefresh != "" && c.ambiguousRefresh == c.tok.Refresh && time.Since(c.ambiguousAt) < 3*time.Minute {
		if !force && c.tok.Access != "" && time.Now().UnixMilli() < c.tok.Expiry {
			return c.tok.Access, nil
		}
		return "", errors.New("can't reach Fanvue right now: the last sign-in refresh didn't finish")
	}
	release, adopted, err := c.waitClaim(ctx, force)
	if err != nil {
		return "", err
	}
	if adopted {
		return c.tok.Access, nil
	}
	defer release()

	refreshCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Minute)
	defer cancel()
	used := c.tok.Refresh
	t, err := tokenCallWith(refreshCtx, c.hc, c.app, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {used}, "client_id": {c.app.ClientID}})
	if err != nil && strings.Contains(err.Error(), "invalid_grant") && c.adoptSaved() {
		if time.Now().UnixMilli() < c.tok.Expiry-60_000 {
			c.ambiguousRefresh = ""
			return c.tok.Access, nil
		}
		if c.tok.Refresh != used {
			used = c.tok.Refresh
			t, err = tokenCallWith(refreshCtx, c.hc, c.app, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {used}, "client_id": {c.app.ClientID}})
		}
	}
	if err != nil {
		if strings.Contains(err.Error(), "invalid_grant") {
			slog.Warn("fanvue refresh rejected", "err", err)
			return "", errSignedOut
		}
		if refreshMayHaveReachedServer(err) {
			c.ambiguousRefresh = used
			c.ambiguousAt = time.Now()
			slog.Warn("fanvue refresh uncertain", "err", err)
		} else {
			slog.Warn("fanvue refresh failed", "err", err)
		}
		return "", fmt.Errorf("can't reach Fanvue right now: %w", err)
	}
	prev := c.tok.Refresh
	if t.Refresh == "" {
		t.Refresh = prev
	}
	c.tok = t
	c.ambiguousRefresh = ""
	if c.save != nil {
		c.save(t)
	}
	slog.Info("fanvue token refreshed", "expires_in_s", (t.Expiry-time.Now().UnixMilli())/1000, "rotated", t.Refresh != prev)
	return t.Access, nil
}

// do sends a JSON request; out may be nil, *string (raw text) or a struct pointer.
func (c *client) do(ctx context.Context, method, path string, body, out any) error {
	for attempt := 0; attempt < 2; attempt++ {
		at, err := c.access(ctx, attempt > 0)
		if err != nil {
			return err
		}
		var rd io.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rd = bytes.NewReader(b)
		}
		base := c.base
		if base == "" {
			base = apiBase
		}
		req, _ := http.NewRequestWithContext(ctx, method, base+path, rd)
		req.Header.Set("Authorization", "Bearer "+at)
		req.Header.Set("X-Fanvue-API-Version", apiVersion)
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := httpc.Do(req)
		if err != nil {
			return err
		}
		data, rerr := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		resp.Body.Close()
		if rerr != nil {
			return fmt.Errorf("Fanvue %s %s: %w", method, strings.SplitN(path, "?", 2)[0], rerr)
		}
		switch {
		case resp.StatusCode == 401 && attempt == 0:
			continue // refresh and retry once
		case resp.StatusCode == 429:
			wait := 30 * time.Second
			if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil {
				wait = time.Duration(s) * time.Second
			}
			return &connector.RateLimitedError{RetryAfter: wait, Reason: "Fanvue 429"}
		case resp.StatusCode/100 != 2:
			msg := fmt.Sprintf("Fanvue %s %s: %d %s", method, strings.SplitN(path, "?", 2)[0], resp.StatusCode, strings.TrimSpace(string(data)))
			if resp.StatusCode == 403 && strings.Contains(string(data), "Insufficient scopes") {
				msg += " — in Fanvue Developers → your app → permissions, tick the chat/media/post scopes, then sign in again"
			}
			return &apiError{Status: resp.StatusCode, Body: string(data), msg: msg}
		}
		switch o := out.(type) {
		case nil:
		case *string:
			*o = strings.TrimSpace(string(data))
		default:
			if len(data) > 0 {
				return json.Unmarshal(data, out)
			}
		}
		return nil
	}
	return errors.New("Fanvue rejected the session; sign in again")
}

// apiError is a non-2xx reply from Fanvue. Error() is the full technical line (for the log);
// Said() is what Fanvue itself wrote as the reason, when it gave one.
type apiError struct {
	Status int
	Body   string
	msg    string
}

func (e *apiError) Error() string { return e.msg }

func (e *apiError) Said() string {
	var v struct {
		Message string   `json:"message"`
		Error   string   `json:"error"`
		Errors  []string `json:"errors"`
	}
	if json.Unmarshal([]byte(e.Body), &v) != nil {
		return ""
	}
	switch {
	case v.Message != "":
		return v.Message
	case len(v.Errors) > 0:
		return strings.Join(v.Errors, "; ")
	}
	return v.Error
}
