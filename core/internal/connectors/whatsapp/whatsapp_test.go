package whatsapp

import (
	"bytes"
	"context"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	wastore "go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"

	"frequency/core/internal/store"
)

func TestDeviceStoreInEncryptedDB(t *testing.T) {
	db, err := store.Open(filepath.Join(t.TempDir(), "state.db"), bytes.Repeat([]byte{3}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	h := NewHub(db)
	c, err := h.Container(context.Background())
	if err != nil {
		t.Fatalf("whatsmeow store upgrade in SQLCipher DB: %v", err)
	}
	if dev := c.NewDevice(); dev == nil || dev.NoiseKey == nil {
		t.Fatal("no device keys generated")
	}
}

func TestTextAndMedia(t *testing.T) {
	m := &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String("hi"),
		ContextInfo: &waE2E.ContextInfo{StanzaID: proto.String("ABC")}}}
	if body, kind := textOf(m); body != "hi" || kind != "text" {
		t.Fatalf("got %q %q", body, kind)
	}
	if contextInfo(m).GetStanzaID() != "ABC" {
		t.Fatal("reply id lost")
	}
	img := &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: proto.String("look"), Mimetype: proto.String("image/jpeg"), FileLength: proto.Uint64(10)}}
	if body, kind := textOf(img); body != "look" || kind != "image" {
		t.Fatalf("image: %q %q", body, kind)
	}
	if mi := mediaOf(img); mi == nil || mi.kind != "image" {
		t.Fatal("image media not detected")
	}
}

func TestDeviceLookupByPhoneJID(t *testing.T) {
	mk := func(user string, dev uint8) *wastore.Device {
		j := types.NewADJID(user, 0, dev)
		return &wastore.Device{ID: &j}
	}
	all := []*wastore.Device{mk("15551234567", 12), mk("19998887777", 40), mk("15551234567", 31)}
	got := pickDevice(all, types.NewJID("15551234567", types.DefaultUserServer))
	if got == nil || got.ID.Device != 31 {
		t.Fatalf("want newest device 31 for the account, got %+v", got)
	}
	if pickDevice(all, types.NewJID("10000000000", types.DefaultUserServer)) != nil {
		t.Fatal("matched a device from another number")
	}
}
