package fanvue

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

type seen struct {
	Method, Path, Query, Body string
}

// fanvueServer answers like Fanvue and records what was asked.
func fanvueServer(t *testing.T, reply func(r seen) (int, string)) (*Connector, *[]seen) {
	t.Helper()
	var log []seen
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		s := seen{r.Method, r.URL.Path, r.URL.RawQuery, string(b)}
		log = append(log, s)
		if r.Header.Get("Authorization") != "Bearer at" || r.Header.Get("X-Fanvue-API-Version") == "" {
			t.Errorf("request without sign-in or version header: %s %s", r.Method, r.URL.Path)
		}
		code, body := reply(s)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_, _ = io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	cl := &client{base: srv.URL, tok: token{Access: "at", Refresh: "rt", Expiry: time.Now().Add(time.Hour).UnixMilli()}}
	conn, _ := Factory(testAccount(), nil)
	c := conn.(*Connector)
	c.cl = cl
	return c, &log
}

const fan = "11111111-2222-3333-4444-555555555555"
const msg = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

func TestUnsendUsesTheOfficialPath(t *testing.T) {
	c, log := fanvueServer(t, func(seen) (int, string) { return 204, "" })
	if err := c.Unsend(context.Background(), fan, msg); err != nil {
		t.Fatal(err)
	}
	got := (*log)[0]
	if got.Method != "DELETE" || got.Path != "/v1/chats/"+fan+"/messages/"+msg {
		t.Fatalf("asked %s %s", got.Method, got.Path)
	}
}

func TestUnsendRefusalIsPlainWords(t *testing.T) {
	for code, want := range map[int]string{
		400: "Fanvue says: Purchased messages cannot be deleted",
		404: "can't find it any more",
		410: "Frequency needs an update",
		401: "Sign in to Fanvue again",
		500: "having trouble right now",
	} {
		c, _ := fanvueServer(t, func(seen) (int, string) {
			if code == 401 {
				return code, `{"error":"Unauthorized"}`
			}
			return code, `{"message":"Purchased messages cannot be deleted."}`
		})
		if code == 401 {
			useTokenServer(t, func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.WriteString(w, `{"access_token":"at","refresh_token":"rt2","expires_in":3600}`)
			})
			c.cl.save = func(token) {}
		}
		err := c.Unsend(context.Background(), fan, msg)
		if err == nil || !strings.Contains(err.Error(), want) || !strings.HasPrefix(err.Error(), "Couldn't unsend this message") {
			t.Errorf("%d: got %v, want it to contain %q", code, err, want)
		}
		if err != nil && (strings.Contains(err.Error(), "/v1/") || strings.Contains(err.Error(), "DELETE")) {
			t.Errorf("%d: technical text shown to the person: %v", code, err)
		}
	}
}

func TestRateLimitIsPlain(t *testing.T) {
	err := plain(&connector.RateLimitedError{RetryAfter: time.Second, Reason: "Fanvue 429"}, "save your notes")
	if err == nil || !strings.Contains(err.Error(), "slow down") {
		t.Fatalf("got %v", err)
	}
}

func TestInfoReadsChatAndNotes(t *testing.T) {
	c, log := fanvueServer(t, func(r seen) (int, string) {
		if strings.HasSuffix(r.Path, "/notes") {
			return 200, `{"notes":"likes hiking","updatedAt":"2026-12-01T10:00:00Z"}`
		}
		return 200, `{"data":[{"isMuted":true,"online":true,"lastSeenAt":"2026-12-14T09:00:00Z","user":{"uuid":"` + fan + `","handle":"sam","nickname":"Sam H"}}],"nextCursor":null,"total":null}`
	})
	info, err := c.Info(context.Background(), fan)
	if err != nil {
		t.Fatal(err)
	}
	if !info.Online || !info.Muted || info.Nickname != "Sam H" || info.Handle != "sam" || info.Notes != "likes hiking" || info.LastSeenAt == "" {
		t.Fatalf("info = %+v", info)
	}
	first := (*log)[0]
	if first.Path != "/v1/chats" || !strings.Contains(first.Query, "userUuids="+fan) {
		t.Fatalf("chat asked as %s?%s", first.Path, first.Query)
	}
	if (*log)[1].Path != "/v1/chats/"+fan+"/notes" || (*log)[1].Method != "GET" {
		t.Fatalf("notes asked as %+v", (*log)[1])
	}
}

// Notes failing must not hide the rest of the panel: the reason is carried next to the data.
func TestInfoKeepsGoingWhenNotesFail(t *testing.T) {
	c, _ := fanvueServer(t, func(r seen) (int, string) {
		if strings.HasSuffix(r.Path, "/notes") {
			return 403, `{"error":"Insufficient scopes"}`
		}
		return 200, `{"data":[],"nextCursor":null,"total":null}`
	})
	info, err := c.Info(context.Background(), fan)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(info.NotesError, "permission") {
		t.Fatalf("notes error = %q", info.NotesError)
	}
}

func TestSetNotes(t *testing.T) {
	c, log := fanvueServer(t, func(r seen) (int, string) { return 200, `{"notes":"new note","updatedAt":"2026-12-14T10:00:00Z"}` })
	saved, err := c.SetNotes(context.Background(), fan, "new note")
	if err != nil || saved != "new note" {
		t.Fatalf("saved=%q err=%v", saved, err)
	}
	got := (*log)[0]
	var body map[string]any
	_ = json.Unmarshal([]byte(got.Body), &body)
	if got.Method != "PUT" || got.Path != "/v1/chats/"+fan+"/notes" || body["notes"] != "new note" {
		t.Fatalf("asked %+v", got)
	}
	// Emptying the notes sends null (the spec's way to clear them).
	_, _ = c.SetNotes(context.Background(), fan, "   ")
	_ = json.Unmarshal([]byte((*log)[1].Body), &body)
	if v, ok := body["notes"]; !ok || v != nil {
		t.Fatalf("clearing sent %s", (*log)[1].Body)
	}
	// Too long is refused here, in plain words, without asking Fanvue.
	n := len(*log)
	if _, err := c.SetNotes(context.Background(), fan, strings.Repeat("x", MaxNotes+1)); err == nil || !strings.Contains(err.Error(), "5000 characters at most") {
		t.Fatalf("too long: %v", err)
	}
	if len(*log) != n {
		t.Fatal("a too-long note was sent anyway")
	}
}

func TestMuteAndUnread(t *testing.T) {
	c, log := fanvueServer(t, func(seen) (int, string) { return 204, "" })
	if err := c.SetMuted(context.Background(), fan, true); err != nil {
		t.Fatal(err)
	}
	if err := c.SetChatUnread(context.Background(), fan, true); err != nil {
		t.Fatal(err)
	}
	for i, want := range []string{`{"isMuted":true}`, `{"isRead":false}`} {
		got := (*log)[i]
		if got.Method != "PATCH" || got.Path != "/v1/chats/"+fan || got.Body != want {
			t.Fatalf("request %d = %+v, want body %s", i, got, want)
		}
	}
	if err := c.SetNickname(context.Background(), fan, strings.Repeat("n", MaxNickname+1)); err == nil || !strings.Contains(err.Error(), "30 characters at most") {
		t.Fatalf("long nickname: %v", err)
	}
}

func TestTemplates(t *testing.T) {
	c, log := fanvueServer(t, func(r seen) (int, string) {
		return 200, `{"data":[
			{"uuid":"t1","name":"Hello","text":"Hey you","price":null,"mediaUuids":[],"mediaPreviewUuid":null,"folderUuid":null,"folderName":null},
			{"uuid":"t2","name":null,"text":null,"price":1500.0,"mediaUuids":["m1","m2"],"mediaPreviewUuid":"m1","folderUuid":"f","folderName":"PPV"}
		],"nextCursor":"abc","total":null}`
	})
	items, next, err := c.Templates(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 2 || next != "abc" {
		t.Fatalf("items=%d next=%q", len(items), next)
	}
	if items[0].Text != "Hey you" || items[0].PriceCents != 0 || len(items[0].Media) != 0 {
		t.Fatalf("first = %+v", items[0])
	}
	if items[1].PriceCents != 1500 || len(items[1].Media) != 2 || items[1].Preview != "m1" || items[1].Folder != "PPV" {
		t.Fatalf("second = %+v", items[1])
	}
	if (*log)[0].Path != "/v1/chats/templates" || !strings.Contains((*log)[0].Query, "size=50") {
		t.Fatalf("asked %+v", (*log)[0])
	}
	_, _, _ = c.Templates(context.Background(), "abc")
	if !strings.Contains((*log)[1].Query, "cursor=abc") {
		t.Fatalf("next page asked as %s", (*log)[1].Query)
	}
}

func testAccount() store.Account { return store.Account{ID: 1, Network: "fanvue", RemoteID: "me"} }
