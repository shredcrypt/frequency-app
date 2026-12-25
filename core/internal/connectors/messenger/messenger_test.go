package messenger

import (
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestChatKeysAndCookies(t *testing.T) {
	if chatKey(42, table.ONE_TO_ONE) != "t42" || chatKey(42, table.ENCRYPTED_OVER_WA_ONE_TO_ONE) != "e42" || chatKey(7, table.ENCRYPTED_OVER_WA_GROUP) != "g7" {
		t.Fatal("chat keys")
	}
	c := parseCookies("c_user=1001; xs=abc; datr=zzz; fr=1")
	if !c.IsLoggedIn() || c.GetUserID() != 1001 {
		t.Fatalf("cookies not parsed: logged=%v id=%d", c.IsLoggedIn(), c.GetUserID())
	}
}
