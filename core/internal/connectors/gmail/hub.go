package gmail

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/emersion/go-message/charset"

	"frequency/core/internal/store"
)

const settingPubSub = "gmail.pubsub"

// PubSubConfig is created once by SetupPubSub using the account that owns the Cloud project.
type PubSubConfig struct {
	Project      string `json:"project"`
	Topic        string `json:"topic"`        // projects/P/topics/frequency-gmail
	Subscription string `json:"subscription"` // projects/P/subscriptions/frequency-gmail-pull
	OwnerAccount int64  `json:"owner_account"`
}

// Hub is shared by all Gmail accounts: it routes Pub/Sub pushes to the right mailbox.
type Hub struct {
	st *store.Store

	mu      sync.Mutex
	byEmail map[string]*Connector
	byID    map[int64]*Connector
	puller  context.CancelFunc
	active  bool

	onProblem func(string) // surfaces a notice in the app
	lastOK    time.Time      // last successful pull (long-poll)
	lastPush  time.Time      // last push notification received
	pullErr   string
}

// Status is shown in Settings → Mail.
type Status struct {
	Configured bool   `json:"configured"`
	Active     bool   `json:"active"`
	LastPushMs int64  `json:"last_push_ms"`
	LastOKMs   int64  `json:"last_ok_ms"`
	Error      string `json:"error"`
	Watched    int    `json:"watched"`
	Accounts   int    `json:"accounts"`
}

func (h *Hub) Status() Status {
	_, ok := h.config()
	h.mu.Lock()
	defer h.mu.Unlock()
	s := Status{Configured: ok, Active: h.active, Error: h.pullErr, Accounts: len(h.byID)}
	if !h.lastPush.IsZero() {
		s.LastPushMs = h.lastPush.UnixMilli()
	}
	if !h.lastOK.IsZero() {
		s.LastOKMs = h.lastOK.UnixMilli()
	}
	for _, g := range h.byID {
		if g.watched.Load() {
			s.Watched++
		}
	}
	return s
}

func (h *Hub) OnProblem(f func(string)) { h.onProblem = f }

func NewHub(st *store.Store) *Hub {
	return &Hub{st: st, byEmail: map[string]*Connector{}, byID: map[int64]*Connector{}}
}

func (h *Hub) Connector(accountID int64) *Connector {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.byID[accountID]
}

func (h *Hub) config() (PubSubConfig, bool) {
	var c PubSubConfig
	v, ok, _ := h.st.Setting(context.Background(), settingPubSub)
	if !ok || json.Unmarshal([]byte(v), &c) != nil || c.Subscription == "" {
		return c, false
	}
	return c, true
}

func (h *Hub) register(g *Connector) {
	h.mu.Lock()
	h.byEmail[strings.ToLower(g.acct.RemoteID)] = g
	h.byID[g.acct.ID] = g
	h.mu.Unlock()
	if cfg, ok := h.config(); ok && cfg.OwnerAccount == g.acct.ID {
		h.startPuller(g, cfg)
	}
}

func (h *Hub) unregister(g *Connector) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.byID[g.acct.ID] == g {
		delete(h.byID, g.acct.ID)
		delete(h.byEmail, strings.ToLower(g.acct.RemoteID))
	}
	if cfg, ok := h.config(); ok && cfg.OwnerAccount == g.acct.ID && h.puller != nil {
		h.puller()
		h.puller = nil
		h.active = false
	}
}

func (h *Hub) pushActive() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.active
}

// ensureWatch (re)registers Gmail push for one mailbox. Returns true when push is set up.
func (h *Hub) ensureWatch(ctx context.Context, g *Connector) bool {
	cfg, ok := h.config()
	if !ok {
		return false
	}
	if err := g.watch(ctx, cfg.Topic); err != nil {
		slog.Warn("gmail watch", "account", g.acct.ID, "err", err)
		g.watched.Store(false)
		return false
	}
	slog.Info("gmail push registered", "account", g.acct.ID)
	g.watched.Store(true)
	return true
}

func (h *Hub) startPuller(owner *Connector, cfg PubSubConfig) {
	h.mu.Lock()
	if h.puller != nil {
		h.puller()
	}
	ctx, cancel := context.WithCancel(context.Background())
	h.puller = cancel
	h.mu.Unlock()
	pullClient := owner.c
	if owner.ts != nil {
		pullClient = newPullClient(owner.ts)
	}
	go h.pull(ctx, pullClient, cfg)
}

// pull long-polls the subscription; each message is {"emailAddress":..., "historyId":...}.
func (h *Hub) pull(ctx context.Context, c *client, cfg PubSubConfig) {
	backoff := time.Second
	for ctx.Err() == nil {
		var res struct {
			ReceivedMessages []struct {
				AckID   string `json:"ackId"`
				Message struct {
					Data string `json:"data"`
				} `json:"message"`
			} `json:"receivedMessages"`
		}
		err := c.do(ctx, http.MethodPost, pubsubBase+cfg.Subscription+":pull", map[string]any{"maxMessages": 100}, &res)
		if err != nil {
			h.setActive(false)
			h.mu.Lock()
			h.pullErr = err.Error()
			if len(h.pullErr) > 160 {
				h.pullErr = h.pullErr[:160]
			}
			h.mu.Unlock()
			if ctx.Err() != nil {
				return
			}
			if isStatus(err, 403) && strings.Contains(err.Error(), "SCOPE_INSUFFICIENT") {
				if backoff < 10*time.Minute {
					slog.Warn("pubsub pull: owner sign-in lacks the pubsub permission")
					if h.onProblem != nil {
						h.onProblem("Instant push is paused: sign in to your project-owner Gmail again (Settings → Mail → Add Gmail account, tick the owner box, and keep the Pub/Sub permission ticked on Google's page). Mail still syncs every 20 s.")
					}
				}
				backoff = 30 * time.Minute
			} else {
				slog.Warn("pubsub pull", "err", err)
			}
			timer := time.NewTimer(backoff)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			if backoff < 30*time.Minute {
				backoff = min(backoff*2, 2*time.Minute)
			}
			continue
		}
		h.setActive(true)
		h.mu.Lock()
		h.lastOK, h.pullErr = time.Now(), ""
		if len(res.ReceivedMessages) > 0 {
			h.lastPush = time.Now()
		}
		h.mu.Unlock()
		backoff = time.Second
		var acks []string
		for _, m := range res.ReceivedMessages {
			acks = append(acks, m.AckID)
			raw, _ := base64.StdEncoding.DecodeString(m.Message.Data)
			var n struct {
				EmailAddress string `json:"emailAddress"`
			}
			if json.Unmarshal(raw, &n) == nil {
				h.mu.Lock()
				g := h.byEmail[strings.ToLower(n.EmailAddress)]
				h.mu.Unlock()
				if g != nil {
					slog.Info("gmail push received", "account", g.acct.ID)
					g.Refresh()
				}
			}
		}
		if len(acks) > 0 {
			_ = c.do(ctx, http.MethodPost, pubsubBase+cfg.Subscription+":acknowledge", map[string]any{"ackIds": acks}, nil)
		}
	}
}

func (h *Hub) setActive(v bool) {
	h.mu.Lock()
	h.active = v
	h.mu.Unlock()
}

// SetupPubSub creates the topic + pull subscription in the user's project and lets Gmail publish to it.
// Needs an account signed in with the pubsub scope that owns (or edits) the project.
func (h *Hub) SetupPubSub(ctx context.Context, owner *Connector, project string) error {
	if owner == nil || owner.c == nil {
		return errors.New("the project owner's Gmail account isn't connected")
	}
	topic := "projects/" + project + "/topics/frequency-gmail"
	sub := "projects/" + project + "/subscriptions/frequency-gmail-pull"
	c := owner.c
	ignoreConflict := func(err error) error {
		if isStatus(err, 409) {
			return nil
		}
		return err
	}
	if err := ignoreConflict(c.do(ctx, http.MethodPut, pubsubBase+topic, map[string]any{}, nil)); err != nil {
		return explainPubSub(err)
	}
	policy := map[string]any{"policy": map[string]any{"bindings": []any{
		map[string]any{"role": "roles/pubsub.publisher", "members": []string{"serviceAccount:gmail-api-push@system.gserviceaccount.com"}},
	}}}
	if err := c.do(ctx, http.MethodPost, pubsubBase+topic+":setIamPolicy", policy, nil); err != nil {
		return explainPubSub(err)
	}
	subBody := map[string]any{"topic": topic, "ackDeadlineSeconds": 20, "messageRetentionDuration": "3600s",
		"expirationPolicy": map[string]any{}}
	if err := ignoreConflict(c.do(ctx, http.MethodPut, pubsubBase+sub, subBody, nil)); err != nil {
		return explainPubSub(err)
	}
	cfg := PubSubConfig{Project: project, Topic: topic, Subscription: sub, OwnerAccount: owner.acct.ID}
	b, _ := json.Marshal(cfg)
	if err := h.st.SetSetting(ctx, settingPubSub, string(b)); err != nil {
		return err
	}
	h.startPuller(owner, cfg)
	h.mu.Lock()
	all := make([]*Connector, 0, len(h.byID))
	for _, g := range h.byID {
		all = append(all, g)
	}
	h.mu.Unlock()
	for _, g := range all {
		g.Refresh() // each mailbox registers its own watch from its loop, paced with its sync
	}
	slog.Info("gmail pubsub configured", "project", project)
	return nil
}

func explainPubSub(err error) error {
	if isStatus(err, 403) {
		return errors.New("Google refused: enable the Cloud Pub/Sub API in your project and make sure this Gmail account owns the project")
	}
	return err
}

func charsetReader(label string, data []byte) (string, error) {
	r, err := charset.Reader(label, bytes.NewReader(data))
	if err != nil {
		return "", err
	}
	b, err := io.ReadAll(r)
	return string(b), err
}
