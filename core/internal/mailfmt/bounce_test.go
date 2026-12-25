package mailfmt

import "testing"

func TestIsBounce(t *testing.T) {
	yes := [][2]string{
		{"Mail Delivery Subsystem <mailer-daemon@googlemail.com>", "Delivery Status Notification (Failure)"},
		{"postmaster@outlook.com", "Undeliverable: hello"},
		{"MAILER-DAEMON@mx.example.com", "Undelivered Mail Returned to Sender"},
		{"Mail Delivery System <Mailer-Daemon@host>", "Mail delivery failed: returning message to sender"},
	}
	no := [][2]string{
		{"Mail Delivery Subsystem <mailer-daemon@googlemail.com>", "Delivery Status Notification (Delay)"},
		{"Lee <lee@example.com>", "Re: undeliverable package lol"},
		{"friend@example.com", "hello"},
	}
	for _, c := range yes {
		if !IsBounce(c[0], c[1]) {
			t.Errorf("want bounce: %v", c)
		}
	}
	for _, c := range no {
		if IsBounce(c[0], c[1]) {
			t.Errorf("not a bounce: %v", c)
		}
	}
	if d := Domains([]string{"A <a@Gmail.com>", "b@gmail.com", "typo-no-at"}); d != "gmail.com,?" {
		t.Errorf("domains = %q", d)
	}
}

func TestBadAddress(t *testing.T) {
	if b := BadAddress([]string{"a@gmail.com", `"Doe, John" <john@x.co>`, "Lee <lee@proton.me>"}); b != "" {
		t.Errorf("flagged a good address: %q", b)
	}
	for _, bad := range []string{"lee@gmail", "lee gmail.com", "lee@", "@gmail.com", "lee@gmail."} {
		if BadAddress([]string{"ok@x.com", bad}) != bad {
			t.Errorf("missed %q", bad)
		}
	}
}
