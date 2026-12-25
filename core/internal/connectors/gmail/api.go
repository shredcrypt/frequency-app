package gmail

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"

	"frequency/core/internal/connector"
)

const (
	apiBase    = "https://gmail.googleapis.com/gmail/v1/users/me/"
	pubsubBase = "https://pubsub.googleapis.com/v1/"

	scopeModify = "https://www.googleapis.com/auth/gmail.modify"
	scopePubSub = "https://www.googleapis.com/auth/pubsub"
)

// OAuthApp is the user's own Google Cloud "Desktop app" OAuth client (Settings → Mail → Google setup).
type OAuthApp struct {
	ClientID     string `json:"client_id"`
	ClientSecret string `json:"client_secret"`
	ProjectID    string `json:"project_id"`
}

func (a OAuthApp) config(redirect string, scopes []string) *oauth2.Config {
	return &oauth2.Config{
		ClientID:     a.ClientID,
		ClientSecret: a.ClientSecret,
		Endpoint:     google.Endpoint,
		RedirectURL:  redirect,
		Scopes:       scopes,
	}
}

// One shared transport: every account multiplexes over the same HTTP/2 connections to Google.
var sharedTransport = &http.Transport{
	DialContext:         (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
	ForceAttemptHTTP2:   true,
	MaxIdleConns:        16,
	MaxIdleConnsPerHost: 8,
	IdleConnTimeout:     90 * time.Second,
	TLSHandshakeTimeout: 10 * time.Second,
}

type client struct {
	http *http.Client
}

func newClient(ts oauth2.TokenSource) *client {
	return &client{http: &http.Client{
		Timeout:   100 * time.Second,
		Transport: &oauth2.Transport{Source: ts, Base: sharedTransport},
	}}
}

// newPullClient uses a longer timeout for Cloud Pub/Sub long-poll (:pull blocks up to ~90s).
func newPullClient(ts oauth2.TokenSource) *client {
	return &client{http: &http.Client{
		Timeout:   150 * time.Second,
		Transport: &oauth2.Transport{Source: ts, Base: sharedTransport},
	}}
}

// APIError carries the HTTP status so callers can react to 401/404/429.
type APIError struct {
	Status int
	Body   string
}

func (e *APIError) Error() string { return fmt.Sprintf("google api %d: %s", e.Status, e.Body) }

func isStatus(err error, code int) bool {
	var ae *APIError
	return errors.As(err, &ae) && ae.Status == code
}

func (c *client) do(ctx context.Context, method, url string, body, out any) error {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, rd)
	if err != nil {
		return err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		var re *oauth2.RetrieveError
		if errors.As(err, &re) {
			return &APIError{Status: 401, Body: "Google sign-in expired: " + re.ErrorCode}
		}
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == 429 || (resp.StatusCode == 403 && strings.Contains(resp.Header.Get("Content-Type"), "json")) {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		if resp.StatusCode == 429 || bytes.Contains(b, []byte("ateLimitExceeded")) {
			wait := 30 * time.Second
			if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil {
				wait = time.Duration(s) * time.Second
			}
			return &connector.RateLimitedError{RetryAfter: wait, Reason: "gmail"}
		}
		return &APIError{Status: resp.StatusCode, Body: string(b)}
	}
	if resp.StatusCode >= 300 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return &APIError{Status: resp.StatusCode, Body: string(b)}
	}
	if out == nil {
		io.Copy(io.Discard, resp.Body)
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func (c *client) get(ctx context.Context, path string, out any) error {
	return c.do(ctx, http.MethodGet, apiBase+path, nil, out)
}

func (c *client) post(ctx context.Context, path string, body, out any) error {
	return c.do(ctx, http.MethodPost, apiBase+path, body, out)
}

// ---- Gmail API shapes (only the fields we use) ----

type header struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

type part struct {
	PartID   string   `json:"partId"`
	MimeType string   `json:"mimeType"`
	Filename string   `json:"filename"`
	Headers  []header `json:"headers"`
	Body     struct {
		AttachmentID string `json:"attachmentId"`
		Size         int64  `json:"size"`
		Data         string `json:"data"`
	} `json:"body"`
	Parts []part `json:"parts"`
}

type message struct {
	ID           string   `json:"id"`
	ThreadID     string   `json:"threadId"`
	LabelIDs     []string `json:"labelIds"`
	Snippet      string   `json:"snippet"`
	InternalDate string   `json:"internalDate"`
	HistoryID    string   `json:"historyId"`
	Payload      part     `json:"payload"`
}

func (m *message) header(name string) string {
	for _, h := range m.Payload.Headers {
		if strings.EqualFold(h.Name, name) {
			return h.Value
		}
	}
	return ""
}

type profile struct {
	EmailAddress string `json:"emailAddress"`
	HistoryID    string `json:"historyId"`
}

type historyList struct {
	History []struct {
		MessagesAdded   []struct{ Message message } `json:"messagesAdded"`
		MessagesDeleted []struct{ Message message } `json:"messagesDeleted"`
		LabelsAdded     []struct{ Message message } `json:"labelsAdded"`
		LabelsRemoved   []struct{ Message message } `json:"labelsRemoved"`
	} `json:"history"`
	NextPageToken string `json:"nextPageToken"`
	HistoryID     string `json:"historyId"`
}

type SendAs struct {
	SendAsEmail        string `json:"sendAsEmail"`
	DisplayName        string `json:"displayName"`
	Signature          string `json:"signature"`
	IsDefault          bool   `json:"isDefault"`
	IsPrimary          bool   `json:"isPrimary"`
	VerificationStatus string `json:"verificationStatus"`
}
