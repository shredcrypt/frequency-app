package telegram

import (
	"context"
	"testing"

	"github.com/gotd/td/tg"
)

func TestPeerKeysAndSentID(t *testing.T) {
	if peerKey(&tg.PeerUser{UserID: 5}) != "u5" || peerKey(&tg.PeerChat{ChatID: 6}) != "c6" || peerKey(&tg.PeerChannel{ChannelID: 7}) != "ch7" {
		t.Fatal("peer keys")
	}
	if sentID(&tg.UpdateShortSentMessage{ID: 42}) != "42" {
		t.Fatal("short sent id")
	}
	if sentID(&tg.Updates{Updates: []tg.UpdateClass{&tg.UpdateMessageID{ID: 9}}}) != "9" {
		t.Fatal("updates sent id")
	}
}

func TestSaveAppValidation(t *testing.T) {
	if err := SaveApp(context.Background(), nil, App{ID: 0, Hash: "x"}); err == nil {
		t.Fatal("accepted a bad api_id/api_hash")
	}
}
