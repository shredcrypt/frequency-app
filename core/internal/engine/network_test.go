package engine

import (
	"errors"
	"testing"
)

func TestIsNetworkError(t *testing.T) {
	net := []string{
		`failed to dial whatsapp web websocket: failed to WebSocket dial: failed to send handshake request: Get "https://web.whatsapp.com/ws/chat": dial tcp: lookup web.whatsapp.com: no such host`,
		`Get "https://api.fanvue.com/chats": dial tcp: lookup api.fanvue.com: i/o timeout`,
		`net/http: TLS handshake timeout`,
	}
	for _, s := range net {
		if !isNetworkError(errors.New(s)) {
			t.Errorf("should be a network error: %s", s)
		}
	}
	for _, s := range []string{"This device was unlinked on your phone", "Fanvue session expired, sign in again"} {
		if isNetworkError(errors.New(s)) {
			t.Errorf("should NOT be a network error: %s", s)
		}
	}
}
