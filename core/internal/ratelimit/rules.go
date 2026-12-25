package ratelimit

import "time"

// Rule caps Limit events per sliding Window.
// Scope "chat" keeps a separate counter per chat; "account" shares one counter across the account.
type Rule struct {
	Name   string        `json:"name"`   // shown in Settings, e.g. "Messages per chat"
	Action Action        `json:"action"` // which kind of action it counts
	Scope  string        `json:"scope"`  // "chat" | "group" | "account"
	Limit  int           `json:"limit"`
	Window time.Duration `json:"window"`
}

// Action classifies an outgoing operation. One send can count against several actions
// (e.g. a photo to a brand-new person is Message + Media + NewContact).
type Action string

const (
	Message    Action = "message"
	NewContact Action = "new_contact"
	Media      Action = "media"
	Reaction   Action = "reaction"
	NewGroup   Action = "new_group"
	Reload     Action = "reload"   // Instagram page reloads
	Backfill   Action = "backfill" // history fetches
)

// Preset scales every window: Safe = 1×, ExtraSafe = 2× longer windows (half the rate), Custom = user multiplier.
type Preset string

const (
	Safe      Preset = "safe"
	ExtraSafe Preset = "extra_safe"
	Custom    Preset = "custom"
)

// NetworkConfig is what the Settings → Safety screen edits for one app.
type NetworkConfig struct {
	Enabled bool    `json:"enabled"`
	Preset  Preset  `json:"preset"`
	Factor  float64 `json:"factor,omitempty"` // Custom only: window multiplier, 0.25 … 8
}

func (c NetworkConfig) windowFactor() float64 {
	switch c.Preset {
	case ExtraSafe:
		return 2
	case Custom:
		if c.Factor < 0.25 {
			return 0.25
		}
		if c.Factor > 8 {
			return 8
		}
		return c.Factor
	default:
		return 1
	}
}

const (
	sec  = time.Second
	min_ = time.Minute
	hour = time.Hour
	day  = 24 * time.Hour
)

// DefaultRules are Frequency's "Safe" limits: each is half of the platform threshold
// (Telegram from its published guidance, the rest conservative estimates of observed limits),
// i.e. a 2× safety margin.
var DefaultRules = map[string][]Rule{
	"whatsapp": {
		{"Messages per chat", Message, "chat", 1, 2 * sec},
		{"Messages total", Message, "account", 20, min_},
		{"New people per hour", NewContact, "account", 5, hour},
		{"New people per day", NewContact, "account", 20, day},
		{"Media", Media, "account", 10, min_},
		{"New groups", NewGroup, "account", 2, day},
	},
	"signal": {
		{"Messages per chat", Message, "chat", 1, 2 * sec},
		{"Messages total", Message, "account", 20, min_},
		{"New people per hour", NewContact, "account", 5, hour},
		{"Media", Media, "account", 10, min_},
	},
	"telegram": {
		{"Messages per chat", Message, "chat", 1, 2 * sec},
		{"Messages per group", Message, "group", 10, min_},
		{"Messages total", Message, "account", 15, min_},
		{"New people per day", NewContact, "account", 10, day},
	},
	"instagram": {
		{"Messages per chat", Message, "chat", 1, 3 * sec},
		{"Messages total", Message, "account", 15, min_},
		{"New people per hour", NewContact, "account", 5, hour},
		{"New people per day", NewContact, "account", 25, day},
		{"Page reloads", Reload, "account", 1, min_},
	},
	"messenger": {
		{"Messages per chat", Message, "chat", 1, 3 * sec},
		{"Messages total", Message, "account", 15, min_},
		{"New people per hour", NewContact, "account", 5, hour},
		{"New people per day", NewContact, "account", 25, day},
	},
	"linkedin": {
		{"Messages per chat", Message, "chat", 1, 5 * sec},
		{"Messages total", Message, "account", 10, min_},
		{"New people per day", NewContact, "account", 10, day},
	},
	"fanvue": {
		{"Messages per chat", Message, "chat", 1, 2 * sec},
		{"Messages total", Message, "account", 30, min_},
	},
	"gmail": {
		{"Emails per day", Message, "account", 250, day},
	},
	"imap": {
		{"Emails per day", Message, "account", 250, day},
	},
	"imessage": {
		{"Messages per chat", Message, "chat", 1, sec},
		{"Messages total", Message, "account", 30, min_},
	},
}

// DefaultConfig: on for WhatsApp, Signal, Telegram, Instagram (requested) plus Messenger and LinkedIn
// (highest risk). Off for mail and iMessage.
func DefaultConfig(network string) NetworkConfig {
	switch network {
	case "whatsapp", "signal", "telegram", "instagram", "messenger", "linkedin", "fanvue":
		return NetworkConfig{Enabled: true, Preset: Safe}
	default:
		return NetworkConfig{Enabled: false, Preset: Safe}
	}
}

// MaxWindow is the longest window of any rule at the largest factor; history older than this is pruned.
const MaxWindow = 8 * day
