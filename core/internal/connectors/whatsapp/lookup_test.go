package whatsapp

import (
	"bytes"
	"context"
	"path/filepath"
	"strings"
	"testing"

	"go.mau.fi/whatsmeow/proto/waVnameCert"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"

	"frequency/core/internal/store"
)

type fakeSink struct {
	st      *store.Store
	changed []int64
}

func (f *fakeSink) Store() *store.Store            { return f.st }
func (f *fakeSink) DataDir() string                { return "" }
func (f *fakeSink) AccountState(int64, string, string) {}
func (f *fakeSink) ChatsChanged(ids ...int64)      { f.changed = append(f.changed, ids...) }
func (f *fakeSink) Notify(int64, int64, int64)          {}
func (f *fakeSink) UICall(string, any, any) error       { return nil }

func TestNormalizePhone(t *testing.T) {
	valid := []struct {
		in     string
		e164   string
		digits string
	}{
		{"+62 812-3456-7890", "+6281234567890", "6281234567890"},
		{"+1 (415) 555-2671", "+14155552671", "14155552671"},
		{"(+62) 812.3456.7890", "+6281234567890", "6281234567890"},
		{"0044 7911 123456", "+447911123456", "447911123456"},
		{"6281234567890", "+6281234567890", "6281234567890"},
		{"\u202a+91\u00a098765–43210\u202c", "+919876543210", "919876543210"},
		{"wa.me/6281234567890", "+6281234567890", "6281234567890"},
		{"https://wa.me/6281234567890?text=hi", "+6281234567890", "6281234567890"},
		{"https://api.whatsapp.com/send?phone=14155552671&text=yo", "+14155552671", "14155552671"},
		{"https://web.whatsapp.com/send/?phone=%2B447911123456", "+447911123456", "447911123456"},
		{"whatsapp://send?phone=+6281234567890", "+6281234567890", "6281234567890"},
		{"1234567", "+1234567", "1234567"},
		{"123456789012345", "+123456789012345", "123456789012345"},
	}
	for _, tc := range valid {
		e164, digits, err := NormalizePhone(tc.in)
		if err != nil {
			t.Fatalf("NormalizePhone(%q) unexpected error: %v", tc.in, err)
		}
		if e164 != tc.e164 || digits != tc.digits {
			t.Fatalf("NormalizePhone(%q) = (%q, %q), want (%q, %q)", tc.in, e164, digits, tc.e164, tc.digits)
		}
	}

	invalid := []struct {
		in      string
		wantSub string
	}{
		{"", "phone number"},
		{"alice", "phone number"},
		{"081234567890", "country code"},
		{"12345", "7 to 15"},
		{"1234567890123456", "7 to 15"},
		{"https://api.whatsapp.com/send?text=hi", "doesn't contain a phone number"},
	}
	for _, tc := range invalid {
		_, _, err := NormalizePhone(tc.in)
		if err == nil {
			t.Fatalf("NormalizePhone(%q) expected error containing %q", tc.in, tc.wantSub)
		}
		if !strings.Contains(strings.ToLower(err.Error()), tc.wantSub) {
			t.Fatalf("NormalizePhone(%q) error = %q, want substring %q", tc.in, err.Error(), tc.wantSub)
		}
	}
}

func TestOpenPhoneLocalAndResolved(t *testing.T) {
	ctx := context.Background()
	st, err := store.New(filepath.Join(t.TempDir(), "messages.db"), bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	acctID, err := st.UpsertAccount(ctx, "whatsapp", "15550000000@s.whatsapp.net", "Me")
	if err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{st: st}
	w := &Connector{acct: store.Account{ID: acctID, Network: "whatsapp"}, sink: sink}

	// New number while offline returns a plain error.
	if _, err := w.OpenPhone(ctx, "+62 812 3456 7890"); err == nil || !strings.Contains(err.Error(), "isn't connected") {
		t.Fatalf("want offline error, got %v", err)
	}

	// Resolved verified business number creates chat with verified name and non-zero last_ts.
	res, err := w.savePhoneChat(ctx, "+6281234567890", types.IsOnWhatsAppResponse{
		JID:          types.NewJID("6281234567890", types.DefaultUserServer),
		PhoneNumber:  types.NewJID("6281234567890", types.DefaultUserServer),
		IsIn:         true,
		VerifiedName: &types.VerifiedName{Details: &waVnameCert.VerifiedNameCertificate_Details{VerifiedName: proto.String("Harbour Surf Shop")}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.ChatID == 0 || res.Already || res.Title != "Harbour Surf Shop" {
		t.Fatalf("unexpected create result: %+v", res)
	}
	var lastTS int64
	if err := st.DB.QueryRow(`SELECT last_ts FROM chats WHERE id = ?`, res.ChatID).Scan(&lastTS); err != nil || lastTS == 0 {
		t.Fatalf("want non-zero last_ts, got %d (err=%v)", lastTS, err)
	}

	// Calling OpenPhone again reuses the existing local chat even with w.cli == nil.
	res2, err := w.OpenPhone(ctx, "+62 812-3456-7890")
	if err != nil {
		t.Fatal(err)
	}
	if !res2.Already || res2.ChatID != res.ChatID || res2.Title != "Harbour Surf Shop" {
		t.Fatalf("unexpected reuse result: %+v", res2)
	}

	// Existing @lid chat is reused instead of creating a duplicate phone-number row.
	lidJID := types.NewJID("9988776655", types.HiddenUserServer)
	lidChatID, err := st.UpsertChat(ctx, acctID, store.ChatInfo{RemoteID: lidJID.String(), Kind: "dm", Title: "Saved Friend"})
	if err != nil {
		t.Fatal(err)
	}
	res3, err := w.savePhoneChat(ctx, "+14155552671", types.IsOnWhatsAppResponse{
		JID:         lidJID,
		PhoneNumber: types.NewJID("14155552671", types.DefaultUserServer),
		IsIn:        true,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !res3.Already || res3.ChatID != lidChatID || res3.Title != "Saved Friend" {
		t.Fatalf("want existing LID chat %d, got %+v", lidChatID, res3)
	}

	// No saved or verified name falls back to +number.
	res4, err := w.savePhoneChat(ctx, "+447911123456", types.IsOnWhatsAppResponse{
		JID:  types.NewJID("447911123456", types.DefaultUserServer),
		IsIn: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	if res4.Already || res4.Title != "+447911123456" {
		t.Fatalf("want fallback title +447911123456, got %+v", res4)
	}
}
