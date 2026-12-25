package ai

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// These tests pin the "read the room" pipeline: every model first reads where the conversation is
// and then writes; a second call checks every round of drafts against the whole conversation and
// can throw them all out, which buys exactly one rewrite with its reasons. Nothing here knows what
// a greeting is: the checker in these tests is a fake that answers like a model would.

// fakeRouter answers OpenRouter-style requests. check is called for checker requests, write for
// draft requests. Each gets the model, the system prompt and every other message joined.
type fakeRouter struct {
	mu      sync.Mutex
	write   func(model, sys, rest string, round int) (int, string)
	check   func(model, sys, rest string, n int) (int, string)
	writes  []string // system prompts of draft requests, in arrival order
	checks  []string // full text of checker requests
	round   int      // draft rounds seen (a new round starts when the system prompt changes)
	lastSys string
}

func (f *fakeRouter) serve(t *testing.T) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readBody(t, r)
		model, _ := body["model"].(string)
		msgs, _ := body["messages"].([]any)
		var sys string
		var rest strings.Builder
		for i, m := range msgs {
			mm := m.(map[string]any)
			c, _ := mm["content"].(string)
			if i == 0 && mm["role"] == "system" {
				sys = c
				continue
			}
			rest.WriteString(fmt.Sprint(mm["role"]) + ": " + c + "\n")
		}
		all := sys + "\n" + rest.String()
		if strings.Contains(all, checkMarker) {
			f.mu.Lock()
			f.checks = append(f.checks, all)
			n := len(f.checks)
			f.mu.Unlock()
			code, text := 500, `{"error":{"message":"no checker in this test"}}`
			if f.check != nil {
				code, text = f.check(model, sys, rest.String(), n)
			}
			reply(w, code, text)
			return
		}
		f.mu.Lock()
		if sys != f.lastSys {
			f.round++
			f.lastSys = sys
		}
		f.writes = append(f.writes, sys)
		round := f.round
		f.mu.Unlock()
		code, text := f.write(model, sys, rest.String(), round)
		reply(w, code, text)
	}))
}

// useFitEndpoint points writers and checkers at a fake server; the checkers are c/one and c/two.
func useFitEndpoint(t *testing.T, url string, attempt time.Duration) {
	t.Helper()
	useTestEndpoint(t, url, 2*time.Second, 0, attempt)
	DefaultCheckModels = []string{"c/one", "c/two"}
}

func reply(w http.ResponseWriter, code int, text string) {
	if code != 200 {
		w.WriteHeader(code)
		_, _ = io.WriteString(w, text)
		return
	}
	writeReply(w, text)
}

// verdictJSON builds a checker answer: fits[i] says whether draft i+1 fits.
func verdictJSON(best int, fits []bool, problems []string) string {
	type item struct {
		N       int    `json:"n"`
		Fits    bool   `json:"fits"`
		Score   int    `json:"score"`
		Problem string `json:"problem"`
	}
	var items []item
	for i, ok := range fits {
		s := 3
		if ok {
			s = 8
		}
		p := ""
		if i < len(problems) {
			p = problems[i]
		}
		items = append(items, item{N: i + 1, Fits: ok, Score: s, Problem: p})
	}
	b, _ := json.Marshal(map[string]any{"moment": "mid-conversation, flirting", "verdicts": items, "best": best})
	return string(b)
}

var bt = time.FixedZone("ET", -5*3600)

// longMorning is a long conversation that opened with greetings hours ago and never paused.
func longMorning(n int) Input {
	start := time.Date(2026, 12, 20, 2, 14, 0, 0, bt)
	h := []Msg{
		{Text: "Good morning sunshine", At: start},
		{FromMe: true, Text: "Good morning you", At: start.Add(time.Minute)},
	}
	lines := []string{"how did you sleep", "like a log", "had a weird dream", "ooo tell me", "it was about trains", "wow", "always", "what you up to", "coffee and toast", "smooth"}
	for i := 0; len(h) < n-2; i++ {
		h = append(h, Msg{FromMe: i%2 == 1, Text: lines[i%len(lines)] + fmt.Sprint(" ", i), At: start.Add(time.Duration(2+i*2) * time.Minute)})
	}
	last := h[len(h)-1].At
	h = append(h,
		Msg{FromMe: true, Text: "How is the hamster feeling today?", At: last.Add(time.Minute)},
		Msg{Text: "the hamster is just fine again", At: last.Add(3 * time.Minute)},
	)
	return Input{Conversation: "Alex", History: h, Now: last.Add(4 * time.Minute)}
}

func TestReadReplyParsing(t *testing.T) {
	for raw, want := range map[string]string{
		"READ: he is teasing me about last night\nREPLY: lol he better be": "lol he better be",
		"**READ:** mid convo\n**REPLY:** haha obviously":                   "haha obviously",
		"read: they asked when I leave\nreply: the 14th!! back the 22nd":   "the 14th!! back the 22nd",
		"READ: winding down\nREPLY: night night 😴\nsleep well":             "night night 😴\nsleep well",
		"Reply: just this":           "just this",
		"READ: x\nREPLY: \"quoted\"": "\"quoted\"",
		"READ: they are flirting\n\nREPLY:\nwhat did you have in mind":             "what did you have in mind",
		"READ: the reply should mention REPLY: as a word\nREPLY: ok so here it is": "ok so here it is",
		"REPLY: ok cool see you then\nREAD: they confirmed the plan":               "ok cool see you then",
	} {
		_, got := splitReadReply(raw)
		if got != want {
			t.Errorf("splitReadReply(%q) = %q, want %q", raw, got, want)
		}
	}
	// A reading with no reply is no draft at all: it must never reach the message box.
	// A model that skipped the labels may still have written just the message (GLM does: "nice.
	// morning or afternoon work for you?"), but text that talks about the chat instead of in it is
	// the model thinking out loud ("the user just asked what to eat, so I need to…pizza" came back
	// live) and is never a message.
	for raw, want := range map[string]string{
		"lol okay": "lol okay",
		"nice. morning or afternoon work for you?": "nice. morning or afternoon work for you?",
		"I need to sleep lol":                      "I need to sleep lol",
	} {
		if _, got := splitReadReply(raw); got != want {
			t.Errorf("unlabeled %q = %q, want %q", raw, got, want)
		}
	}
	for _, raw := range []string{"READ: they are winding down and I should say goodnight", "READ: x\nREPLY:", "READ: x\nREPLY:   "} {
		if _, got := splitReadReply(raw); got != "" {
			t.Errorf("splitReadReply(%q) = %q, want empty", raw, got)
		}
	}
	if read, _ := splitReadReply("READ: he answered my question\nREPLY: good"); read != "he answered my question" {
		t.Errorf("read = %q", read)
	}
}

func TestVerdictParsing(t *testing.T) {
	cases := []struct {
		raw     string
		n       int
		ok      bool
		best    int
		fits    []bool
		problem string
	}{
		{verdictJSON(2, []bool{false, true}, []string{"restarts the chat", ""}), 2, true, 2, []bool{false, true}, "restarts the chat"},
		{"```json\n" + verdictJSON(1, []bool{true}, nil) + "\n```", 1, true, 1, []bool{true}, ""},
		{"Sure! Here is my verdict:\n" + verdictJSON(1, []bool{true, true}, nil) + "\nHope that helps.", 2, true, 1, []bool{true, true}, ""},
		// Numbers as strings and an index out of range: the bad entry is ignored, best falls back to the best fitting one.
		{`{"verdicts":[{"n":"1","fits":"false","score":"2","problem":"asks what was answered"},{"n":7,"fits":true,"score":9}],"best":7}`, 1, true, 0, []bool{false}, "asks what was answered"},
		{"I think the second one is best", 2, false, 0, nil, ""},
		// No clear yes or no is no verdict on that draft: never read as "doesn't fit".
		{`{"verdicts":[{"n":1,"score":9}],"best":1}`, 1, false, 0, nil, ""},
		{`{"verdicts":[{"n":1,"fits":null,"score":9},{"n":2,"fits":"maybe"}],"best":1}`, 2, false, 0, nil, ""},
		{`{"verdicts":[]}`, 2, false, 0, nil, ""},
		{"", 2, false, 0, nil, ""},
	}
	for i, c := range cases {
		v, err := parseVerdict(c.raw, c.n)
		if (err == nil) != c.ok {
			t.Errorf("case %d: err=%v want ok=%v", i, err, c.ok)
			continue
		}
		if !c.ok {
			continue
		}
		if v.Best != c.best {
			t.Errorf("case %d: best=%d want %d", i, v.Best, c.best)
		}
		for j, want := range c.fits {
			if v.Items[j].Fits != want {
				t.Errorf("case %d: item %d fits=%v want %v", i, j+1, v.Items[j].Fits, want)
			}
		}
		if c.problem != "" && v.Items[0].Problem != c.problem {
			t.Errorf("case %d: problem=%q", i, v.Items[0].Problem)
		}
		if len(v.Items) != c.n {
			t.Errorf("case %d: %d items for %d drafts", i, len(v.Items), c.n)
		}
	}
}

// The model must be told where the conversation is in time: when this stretch of chatting began,
// how much has been said in it and what came before. These are facts, not rules.
func TestTimelineFacts(t *testing.T) {
	in := longMorning(40)
	sys := buildMessages(in)[0]["content"]
	for _, want := range []string{"02:14", "40 messages", "no pause"} {
		if !strings.Contains(sys, want) {
			t.Fatalf("system prompt lacks %q:\n%s", want, sys)
		}
	}
	// After a real break the timeline says how long the break was and when chatting resumed.
	y := time.Date(2026, 12, 19, 22, 30, 0, 0, bt)
	in2 := Input{Conversation: "Ana", Now: time.Date(2026, 12, 20, 7, 46, 0, 0, bt), History: []Msg{
		{Text: "watching anything good?", At: y},
		{FromMe: true, Text: "rewatching the office lol", At: y.Add(time.Minute)},
		{Text: "night x", At: y.Add(40 * time.Minute)},
		{FromMe: true, Text: "night!!", At: y.Add(41 * time.Minute)},
		{Text: "rise and shine", At: time.Date(2026, 12, 20, 7, 45, 0, 0, bt)},
	}}
	sys2 := buildMessages(in2)[0]["content"]
	for _, want := range []string{"07:45", "8 hours", "23:11"} {
		if !strings.Contains(sys2, want) {
			t.Fatalf("timeline after a break lacks %q:\n%s", want, sys2)
		}
	}
}

func TestCheckPicksTheReplyThatFits(t *testing.T) {
	f := &fakeRouter{
		write: func(model, _, _ string, _ int) (int, string) {
			switch model {
			case "w/one":
				return 200, "READ: he answered my question\nREPLY: good morning sunshine lol"
			case "w/two":
				return 200, "READ: he answered my question\nREPLY: glad he survived last night lol"
			default:
				return 200, "READ: x\nREPLY: lol"
			}
		},
		check: func(_, _, rest string, _ int) (int, string) {
			// Answer by position the way a model would, after finding each draft in the list.
			fits := make([]bool, 0, 3)
			var probs []string
			for _, line := range strings.Split(rest, "\n") {
				if m := regexp.MustCompile(`^(\d+)\. (.*)$`).FindStringSubmatch(line); m != nil {
					bad := strings.Contains(m[2], "good morning")
					fits = append(fits, !bad)
					if bad {
						probs = append(probs, "we have been chatting for hours; this restarts the conversation")
					} else {
						probs = append(probs, "")
					}
				}
			}
			best := 0
			for i, ok := range fits {
				if ok && strings.Contains(rest, fmt.Sprintf("%d. glad", i+1)) {
					best = i + 1
				}
			}
			return 200, verdictJSON(best, fits, probs)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/one", "w/two", "w/three"}, longMorning(40))
	if err != nil {
		t.Fatal(err)
	}
	if d.Text != "glad he survived last night lol" {
		t.Fatalf("draft = %q (options %+v)", d.Text, d.Options)
	}
	if d.Check == nil || !d.Check.Ran || !d.Check.Fits || d.Check.Retried {
		t.Fatalf("check = %+v", d.Check)
	}
	for _, o := range d.Options {
		if strings.Contains(o.Text, "good morning") && !o.Unfit {
			t.Fatalf("a draft the check threw out is offered as an option: %+v", o)
		}
	}
	if len(f.checks) != 1 {
		t.Fatalf("checker called %d times, want 1", len(f.checks))
	}
	if strings.Contains(d.Text, "READ") {
		t.Fatal("the model's reading leaked into the draft")
	}
}

func TestCheckVetoAllRewritesOnceWithReasons(t *testing.T) {
	f := &fakeRouter{
		write: func(model, sys, _ string, round int) (int, string) {
			if round == 1 {
				return 200, "READ: x\nREPLY: rise and shine sleepyhead, coffee yet? " + model
			}
			return 200, "READ: x\nREPLY: lol he better be " + strings.TrimPrefix(model, "w/")
		},
		check: func(_, _, rest string, n int) (int, string) {
			if n == 1 {
				return 200, verdictJSON(0, []bool{false, false}, []string{"restarts a conversation that has been going for hours", "restarts a conversation that has been going for hours"})
			}
			return 200, verdictJSON(1, []bool{true, true}, nil)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a", "w/b"}, longMorning(30))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(d.Text, "lol he better be") {
		t.Fatalf("draft = %q", d.Text)
	}
	if d.Check == nil || !d.Check.Retried || !d.Check.Fits {
		t.Fatalf("check = %+v", d.Check)
	}
	if len(f.checks) != 2 {
		t.Fatalf("checker called %d times, want 2", len(f.checks))
	}
	if f.round != 2 {
		t.Fatalf("draft rounds = %d, want exactly 2", f.round)
	}
	// The rewrite receives fixed non-quoting category guidance without priming it with rejected
	// draft text or free-text checker wording.
	second := f.writes[len(f.writes)-1]
	if !strings.Contains(second, "Fix these problems from the previous try") {
		t.Fatalf("rewrite prompt lacks the retry guidance:\n%s", second)
	}
	if strings.Contains(second, "rise and shine sleepyhead") {
		t.Fatalf("rewrite prompt leaked rejected draft text:\n%s", second)
	}
	if strings.Contains(second, "restarts a conversation that has been going for hours") {
		t.Fatalf("rewrite prompt leaked free-text checker reason:\n%s", second)
	}
}

// When the check throws out every draft twice, no draft is shown: a wrong draft is worse than
// none. The error says why, in plain words, and still counts the requests.
func TestCheckVetoTwiceShowsNoDraft(t *testing.T) {
	f := &fakeRouter{
		write: func(model, _, _ string, round int) (int, string) {
			return 200, fmt.Sprintf("READ: x\nREPLY: try %d from %s", round, model)
		},
		check: func(_, _, _ string, n int) (int, string) {
			return 200, verdictJSON(0, []bool{false}, []string{fmt.Sprintf("repeats what I said at 09:23 (%d)", n)})
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a"}, longMorning(20))
	if err == nil || d.Text != "" {
		t.Fatalf("a draft the check threw out twice was shown: %q", d.Text)
	}
	if !strings.Contains(err.Error(), "fits") || !strings.Contains(err.Error(), "repeats what I said at 09:23") {
		t.Fatalf("error = %v", err)
	}
	if d.Check == nil || !d.Check.Retried || d.Requests == 0 {
		t.Fatalf("check = %+v requests = %d", d.Check, d.Requests)
	}
	if f.round != 2 || len(f.checks) != 2 {
		t.Fatalf("rounds=%d checks=%d, want 2 and 2 (never a third round)", f.round, len(f.checks))
	}
}

func TestCheckFailureFallsBackToScoring(t *testing.T) {
	for name, check := range map[string]func(string, string, string, int) (int, string){
		"http error": func(string, string, string, int) (int, string) { return 500, `{"error":{"message":"overloaded"}}` },
		"junk":       func(string, string, string, int) (int, string) { return 200, "I think the second one is the best." },
	} {
		t.Run(name, func(t *testing.T) {
			f := &fakeRouter{
				write: func(model, _, _ string, _ int) (int, string) {
					if model == "w/long" {
						return 200, "READ: x\nREPLY: Oh that is wonderful to hear, I'm here for you if you ever need anything at all!"
					}
					return 200, "READ: x\nREPLY: lol good"
				},
				check: check,
			}
			srv := f.serve(t)
			defer srv.Close()
			useFitEndpoint(t, srv.URL, 2*time.Second)
			start := time.Now()
			d, err := Generate(context.Background(), "key", []string{"w/long", "w/short"}, longMorning(20))
			if err != nil {
				t.Fatal(err)
			}
			if d.Text != "lol good" {
				t.Fatalf("fallback picked %q", d.Text)
			}
			if d.Check == nil || d.Check.Ran || d.Check.Skipped == "" {
				t.Fatalf("check = %+v, want a skip with its reason", d.Check)
			}
			if len(f.checks) > checkTries {
				t.Fatalf("a broken checker was asked %d times", len(f.checks))
			}
			if time.Since(start) > 3*time.Second {
				t.Fatalf("fallback took %v", time.Since(start))
			}
		})
	}
}

// The checker reads the whole conversation with times, from its first message to the last.
func TestCheckSeesTheWholeConversation(t *testing.T) {
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: lol obviously" },
		check: func(_, _, rest string, _ int) (int, string) {
			var fits []bool
			var probs []string
			best := 0
			for _, line := range strings.Split(rest, "\n") {
				if len(line) > 3 && line[0] >= '1' && line[0] <= '9' && line[1] == '.' && line[2] == ' ' {
					ok := !strings.Contains(line, "sorry been slammed")
					fits = append(fits, ok)
					if ok {
						probs = append(probs, "")
						if best == 0 {
							best = len(fits)
						}
					} else {
						probs = append(probs, "repeats an earlier message")
					}
				}
			}
			return 200, verdictJSON(best, fits, probs)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := longMorning(90)
	if _, err := Generate(context.Background(), "key", []string{"w/a"}, in); err != nil {
		t.Fatal(err)
	}
	if len(f.checks) != 1 {
		t.Fatalf("checks = %d", len(f.checks))
	}
	c := f.checks[0]
	for _, want := range []string{"Good morning sunshine", "Good morning you", "the hamster is just fine again", "02:14", "lol obviously"} {
		if !strings.Contains(c, want) {
			t.Fatalf("checker request lacks %q", want)
		}
	}
	// Each of the writer's requests got the whole conversation too.
	if !strings.Contains(f.writes[0], "02:14") {
		t.Fatalf("writer was not told when this conversation started:\n%s", f.writes[0])
	}
}

func TestToneRewriteIsCheckedAgainstTheRequest(t *testing.T) {
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: glad he lived" },
		check: func(_, _, rest string, _ int) (int, string) {
			var fits []bool
			var probs []string
			best := 0
			for _, line := range strings.Split(rest, "\n") {
				if len(line) > 3 && line[0] >= '1' && line[0] <= '9' && line[1] == '.' && line[2] == ' ' {
					ok := !strings.Contains(line, "sorry been slammed")
					fits = append(fits, ok)
					if ok {
						probs = append(probs, "")
						if best == 0 {
							best = len(fits)
						}
					} else {
						probs = append(probs, "repeats an earlier message")
					}
				}
			}
			return 200, verdictJSON(best, fits, probs)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := longMorning(20)
	in.Tone, in.CurrentDraft = "shorter", "haha I'm so glad the hamster survived, that wheel never stopped last night"
	if _, err := Generate(context.Background(), "key", []string{"w/a"}, in); err != nil {
		t.Fatal(err)
	}
	if len(f.checks) != 1 || !strings.Contains(f.checks[0], "shorter") || !strings.Contains(f.checks[0], "that wheel never stopped last night") {
		t.Fatalf("checker was not told about the rewrite request")
	}
}

func TestCheckRespectsCancellation(t *testing.T) {
	release := make(chan struct{})
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: hey" },
		check: func(string, string, string, int) (int, string) { <-release; return 200, "" },
	}
	srv := f.serve(t)
	defer srv.Close()
	defer close(release) // runs first, so the server can close
	useFitEndpoint(t, srv.URL, 5*time.Second)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	time.AfterFunc(300*time.Millisecond, cancel)
	start := time.Now()
	_, err := Generate(ctx, "key", []string{"w/a"}, longMorning(10))
	if err == nil {
		t.Fatal("a cancelled draft must not come back as a success")
	}
	if time.Since(start) > 1500*time.Millisecond {
		t.Fatalf("cancel took %v", time.Since(start))
	}
}

// The user asked for understanding, not a phrase list: the production code must not special-case
// greetings or any other phrase. (Tests and the live evaluation may name them; the code may not.)
func TestNoPhraseRulesInProductionCode(t *testing.T) {
	files, _ := filepath.Glob("*.go")
	engFiles, _ := filepath.Glob(filepath.Join("..", "engine", "ai*.go"))
	files = append(files, engFiles...)
	re := regexp.MustCompile(`(?i)good\s*morning|good\s*night|\bgm\b|\bgn\b|morning|goodnight|afternoon|evening|greet|assistantTells|petNames|echoStop|externalVoiceSamples`)
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		b, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		for i, line := range strings.Split(string(b), "\n") {
			if re.MatchString(line) {
				t.Errorf("%s:%d names a phrase: %s", f, i+1, strings.TrimSpace(line))
			}
		}
	}
}

// A draft that says again a whole message already in the chat (theirs or mine) is never shown,
// and neither is a "rewrite" that hands back the draft it was asked to change. Short replies
// like "lol" may repeat; whole sentences may not.
func TestParrotsNeverShown(t *testing.T) {
	in := Input{Conversation: "Emma", History: []Msg{
		{FromMe: true, Text: "wanna get coffee saturday?"},
		{Text: "sorry been slammed all day!!"},
		{Text: "yes to coffee saturday"},
		{FromMe: true, Text: "lol"},
		{Text: "lol"},
	}}
	for draft, copied := range map[string]bool{
		"sorry been slammed all day!!\nyes to coffee saturday": true,
		"Wanna get coffee Saturday":                            true,
		"yes to coffee saturday!!":                             false, // a short line of theirs: the checker decides
		"lol":                                                  false,
		"yay! 10am at the usual place?":                        false,
		"saturday it is":                                       false,
	} {
		if got := parrot(draft, in) != ""; got != copied {
			t.Errorf("parrot(%q) = %v, want %v", draft, got, copied)
		}
	}
	re := in
	re.Tone, re.CurrentDraft = "shorter", "yay saturday works, what time suits you"
	if parrot("yay saturday works, what time suits you", re) == "" {
		t.Error("a rewrite that returns the same draft must not be shown")
	}
	if parrot("yay what time", re) != "" {
		t.Error("a real rewrite was flagged")
	}

	// Live: every writer parrots except one; only that one can be the draft. When all parrot, the
	// draft fails with a plain reason instead of showing a copy.
	f := &fakeRouter{
		write: func(model, _, _ string, _ int) (int, string) {
			if model == "w/good" {
				return 200, "READ: they said yes\nREPLY: yay! 10am?"
			}
			return 200, "READ: x\nREPLY: sorry been slammed all day!! yes to coffee saturday"
		},
		check: func(_, _, rest string, _ int) (int, string) {
			var fits []bool
			var probs []string
			best := 0
			for _, line := range strings.Split(rest, "\n") {
				if len(line) > 3 && line[0] >= '1' && line[0] <= '9' && line[1] == '.' && line[2] == ' ' {
					ok := !strings.Contains(line, "sorry been slammed")
					fits = append(fits, ok)
					if ok {
						probs = append(probs, "")
						if best == 0 {
							best = len(fits)
						}
					} else {
						probs = append(probs, "repeats an earlier message")
					}
				}
			}
			return 200, verdictJSON(best, fits, probs)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/bad1", "w/good", "w/bad2"}, in)
	if err != nil || d.Text != "yay! 10am?" {
		t.Fatalf("draft = %q err = %v", d.Text, err)
	}
	for _, o := range d.Options {
		if parrot(o.Text, in) != "" {
			t.Fatalf("a copy is offered: %q", o.Text)
		}
	}
	// When every writer parrots and the checker rejects them, no draft is shown.
	f.check = func(_ string, _, _ string, _ int) (int, string) {
		return 200, verdictJSON(2, []bool{false, false}, []string{"repeats an earlier message", "repeats an earlier message"})
	}
	_, err = Generate(context.Background(), "key", []string{"w/bad1", "w/bad2"}, in)
	if err == nil || !errors.Is(err, errNoFit) {
		t.Fatalf("all rejected copies: err = %v", err)
	}
}

// When the free pool is busy, the check keeps trying: the writers' models are asked when the
// checkers are cooling down after failures, and a cooling checker is still tried before giving up.
func TestCheckTriesHarderWhenModelsAreBusy(t *testing.T) {
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: glad he lived lol" },
		check: func(model, _, _ string, _ int) (int, string) {
			if model == "c/two" {
				return 200, verdictJSON(1, []bool{true}, nil)
			}
			return 429, `{"error":{"message":"rate-limited upstream"}}`
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	healthMu.Lock()
	modelHealth.cooldownUntil["c/one"] = time.Now().Add(5 * time.Minute)
	modelHealth.cooldownUntil["c/two"] = time.Now().Add(1 * time.Minute)
	healthMu.Unlock()
	// When w/a (the only ready checker) returns 429, cooling models are not hammered in the same round.
	d, err := Generate(context.Background(), "key", []string{"w/a"}, longMorning(20))
	if err != nil {
		t.Fatal(err)
	}
	if len(f.checks) != 1 {
		t.Fatalf("checker calls = %d, want only ready w/a (no hammering cooling models)", len(f.checks))
	}
	if d.Check == nil || d.Check.Ran {
		t.Fatalf("expected unchecked draft when only ready checker returned 429, got %+v", d.Check)
	}
	// When every checker is cooling (call checkDrafts directly so gather doesn't clear w/a's cooldown),
	// only the soonest-expiring cooling model (c/two) is probed once.
	f.checks = nil
	healthMu.Lock()
	modelHealth.cooldownUntil["w/a"] = time.Now().Add(3 * time.Minute)
	healthMu.Unlock()
	v, m, _, err := checkDrafts(context.Background(), "key", DefaultCheckModels, []string{"w/a"}, longMorning(20), time.Now(), []candidate{{text: "glad he lived lol", model: "w/a"}})
	if err != nil || m != "c/two" || !v.Items[0].Fits {
		t.Fatalf("expected soonest-expiring cooling model c/two to run, got m=%q v=%+v err=%v calls=%d", m, v, err, len(f.checks))
	}
	if len(f.checks) != 1 {
		t.Fatalf("expected single probe when all checkers cooling, got %d", len(f.checks))
	}
}

// The check failing on the rewrite must not cost the draft: the first round was thrown out, the
// rewrite is new and was never judged, so it is shown, marked as not checked, with the reason.
func TestRewriteCheckFailureShowsTheRewriteUnchecked(t *testing.T) {
	f := &fakeRouter{
		write: func(model, _, _ string, round int) (int, string) {
			if round == 1 {
				return 200, "READ: x\nREPLY: rise and shine sleepyhead"
			}
			return 200, "READ: x\nREPLY: lol he better be ok"
		},
		check: func(_, _, _ string, n int) (int, string) {
			if n == 1 {
				return 200, verdictJSON(0, []bool{false}, []string{"restarts the chat"})
			}
			return 429, `{"error":{"message":"rate-limited upstream"}}`
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a"}, longMorning(20))
	if err != nil {
		t.Fatalf("a checker that failed on the rewrite blocked the draft: %v", err)
	}
	if d.Text != "lol he better be ok" {
		t.Fatalf("draft = %q, want the rewrite", d.Text)
	}
	c := d.Check
	if c == nil || !c.Ran || !c.Retried || c.Fits || !strings.Contains(c.Problem, "not checked") || c.Skipped == "" {
		t.Fatalf("check = %+v", c)
	}
	for _, o := range d.Options {
		if o.Text == "rise and shine sleepyhead" && !o.Unfit {
			t.Fatalf("the thrown-out first try lost its mark: %+v", o)
		}
		if o.Text == "lol he better be ok" && o.Unfit {
			t.Fatalf("the unjudged rewrite was marked unfit: %+v", o)
		}
	}
}

// A checker that answers without a clear yes or no about a draft has not judged it. Leaving a
// draft out, in both rounds, must not turn into "no draft fits".
func TestUnjudgedDraftsAreNotThrownOut(t *testing.T) {
	f := &fakeRouter{
		write: func(model, _, _ string, round int) (int, string) {
			if model == "w/a" {
				return 200, fmt.Sprintf("READ: x\nREPLY: aaa morning again %d", round)
			}
			return 200, fmt.Sprintf("READ: x\nREPLY: bbb glad he lived %d", round)
		},
		check: func(_, _, rest string, _ int) (int, string) {
			// Judges only the "aaa" draft (unfit); says nothing about the other one.
			var items []string
			for _, line := range strings.Split(rest, "\n") {
				if m := regexp.MustCompile(`^(\d+)\. (.*)$`).FindStringSubmatch(line); m != nil && strings.Contains(m[2], "aaa") {
					items = append(items, fmt.Sprintf(`{"n":%s,"fits":false,"score":1,"problem":"redoes the opener"}`, m[1]))
				}
			}
			return 200, `{"moment":"x","verdicts":[` + strings.Join(items, ",") + `],"best":0}`
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a", "w/b"}, longMorning(20))
	if err != nil {
		t.Fatalf("drafts the checker left out were treated as thrown out: %v", err)
	}
	if !strings.HasPrefix(d.Text, "bbb") {
		t.Fatalf("draft = %q, want the one the checker didn't throw out", d.Text)
	}
	if d.Check == nil || d.Check.Fits || !strings.Contains(d.Check.Problem, "not checked (the checker skipped this one)") {
		t.Fatalf("check = %+v", d.Check)
	}

	// A checker that never says yes or no for anything is a checker that didn't answer: the
	// drafts fall back to the old scoring.
	g := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: glad he lived lol" },
		check: func(string, string, string, int) (int, string) {
			return 200, `{"verdicts":[{"n":1,"score":9}],"best":1}`
		},
	}
	srv2 := g.serve(t)
	defer srv2.Close()
	useFitEndpoint(t, srv2.URL, 2*time.Second)
	d, err = Generate(context.Background(), "key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Text != "glad he lived lol" || d.Check == nil || d.Check.Ran || d.Check.Skipped == "" {
		t.Fatalf("draft = %q err = %v check = %+v", d.Text, err, d.Check)
	}
}

// A checker that hangs must not take the draft down with it: its time is bounded on its own and
// a little is kept before the caller's deadline, so the draft comes back unchecked, in time.
func TestHangingCheckerKeepsTheDraft(t *testing.T) {
	release := make(chan struct{})
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: glad he lived lol" },
		check: func(string, string, string, int) (int, string) { <-release; return 200, "" },
	}
	srv := f.serve(t)
	defer srv.Close()
	defer close(release)
	useFitEndpoint(t, srv.URL, 5*time.Second)
	finishReserve = 200 * time.Millisecond

	// The caller's deadline is near.
	ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
	defer cancel()
	start := time.Now()
	d, err := Generate(ctx, "key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Text != "glad he lived lol" {
		t.Fatalf("draft = %q err = %v (after %v)", d.Text, err, time.Since(start))
	}
	if d.Check == nil || d.Check.Ran || !strings.Contains(d.Check.Skipped, "out of time") {
		t.Fatalf("check = %+v", d.Check)
	}
	if time.Since(start) > 1200*time.Millisecond {
		t.Fatalf("took %v, past the caller's deadline", time.Since(start))
	}

	// No deadline from the caller: the checks' own budget ends it.
	checkBudget = 300 * time.Millisecond
	start = time.Now()
	d, err = Generate(context.Background(), "key", []string{"w/a"}, longMorning(20))
	if err != nil || d.Text != "glad he lived lol" || d.Check == nil || d.Check.Ran {
		t.Fatalf("draft = %q err = %v check = %+v", d.Text, err, d.Check)
	}
	if time.Since(start) > 1500*time.Millisecond {
		t.Fatalf("took %v with a 300ms check budget", time.Since(start))
	}
}

// Ordinary closing lines said days ago may be said again; only the last few messages, or a long
// message from any time, can't be repeated word for word.
func TestParrotLeavesOldShortLinesToTheChecker(t *testing.T) {
	old := time.Date(2026, 12, 17, 23, 0, 0, 0, bt)
	h := []Msg{
		{Text: "night!! talk tomorrow", At: old},
		{FromMe: true, Text: "love you too", At: old.Add(time.Minute)},
		{FromMe: true, Text: "night, sleep well!", At: old.Add(2 * time.Minute)},
		{FromMe: true, Text: "see you tomorrow!", At: old.Add(3 * time.Minute)},
		{Text: "sounds good to me", At: old.Add(4 * time.Minute)},
		{Text: "honestly that was the best pasta I have had all year in this city", At: old.Add(5 * time.Minute)},
	}
	now := old.Add(72 * time.Hour)
	for i := 0; i < 12; i++ {
		h = append(h, Msg{FromMe: i%2 == 0, Text: fmt.Sprintf("catching up about the week, part %d", i), At: now.Add(time.Duration(i-30) * time.Minute)})
	}
	h = append(h, Msg{Text: "ok I'm off to bed, love you", At: now.Add(-time.Minute)})
	in := Input{Conversation: "Sam", History: h, Now: now}
	for draft, copied := range map[string]bool{
		"love you too":       false,
		"night, sleep well!": false,
		"see you tomorrow!":  false,
		"sounds good to me":  false,
		"honestly that was the best pasta I have had all year in this city": false, // days ago: the checker decides
		"ok I'm off to bed, love you":                                       false, // mirroring a short line of theirs
		"ok I'm off to bed, love you too":                                   false,
		"catching up about the week, part 10":                               true, // mine, minutes ago: saying it twice
	} {
		if got := parrot(draft, in) != ""; got != copied {
			t.Errorf("parrot(%q) = %v, want %v", draft, got, copied)
		}
	}
}

// The checker judges by the same rules the writers follow: my style rules (which win), what I've
// noted about this person and how long my messages to them usually are.
func TestCheckerKnowsMyStyleAndNotes(t *testing.T) {
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: glad he lived lol" },
		check: func(_, _, rest string, _ int) (int, string) {
			var fits []bool
			var probs []string
			best := 0
			for _, line := range strings.Split(rest, "\n") {
				if len(line) > 3 && line[0] >= '1' && line[0] <= '9' && line[1] == '.' && line[2] == ' ' {
					ok := !strings.Contains(line, "sorry been slammed")
					fits = append(fits, ok)
					if ok {
						probs = append(probs, "")
						if best == 0 {
							best = len(fits)
						}
					} else {
						probs = append(probs, "repeats an earlier message")
					}
				}
			}
			return 200, verdictJSON(best, fits, probs)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := longMorning(20)
	in.Style = "Write long, warm messages of three or four sentences."
	in.Profile = &Profile{Notes: "he moves to Lisbon in May", Samples: 30, MedianWords: 7, MaxWords: 15, EmojiRate: 0.5}
	if _, err := Generate(context.Background(), "key", []string{"w/a"}, in); err != nil {
		t.Fatal(err)
	}
	c := f.checks[0]
	for _, want := range []string{"Write long, warm messages of three or four sentences.", "win over", "he moves to Lisbon in May", "about 7 words"} {
		if !strings.Contains(c, want) {
			t.Errorf("checker request lacks %q", want)
		}
	}
}

// With today's free requests nearly gone, the check is skipped (and says why) instead of
// spending one more request per draft.
func TestCheckSkippedToSaveRequests(t *testing.T) {
	f := &fakeRouter{
		write: func(string, string, string, int) (int, string) { return 200, "READ: x\nREPLY: glad he lived lol" },
		check: func(_, _, rest string, _ int) (int, string) {
			var fits []bool
			var probs []string
			best := 0
			for _, line := range strings.Split(rest, "\n") {
				if len(line) > 3 && line[0] >= '1' && line[0] <= '9' && line[1] == '.' && line[2] == ' ' {
					ok := !strings.Contains(line, "sorry been slammed")
					fits = append(fits, ok)
					if ok {
						probs = append(probs, "")
						if best == 0 {
							best = len(fits)
						}
					} else {
						probs = append(probs, "repeats an earlier message")
					}
				}
			}
			return 200, verdictJSON(best, fits, probs)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	in := longMorning(20)
	in.SaveRequests = true
	d, err := Generate(context.Background(), "key", []string{"w/a"}, in)
	if err != nil || d.Text != "glad he lived lol" {
		t.Fatalf("draft = %q err = %v", d.Text, err)
	}
	if len(f.checks) != 0 || d.Check == nil || d.Check.Ran || !strings.Contains(d.Check.Skipped, "free requests") {
		t.Fatalf("checks = %d, check = %+v", len(f.checks), d.Check)
	}
}

// Handing back their long message, or saying again my own line from this stretch, is never a
// reply; a writer that repeats a thrown-out draft in the rewrite is still thrown out.
func TestParrotRecentLongAndVetoCarry(t *testing.T) {
	now := time.Date(2026, 12, 20, 21, 0, 0, 0, bt)
	in := Input{Conversation: "Sam", Now: now, History: []Msg{
		{FromMe: true, Text: "my address is 14 Rue des Fleurs, apartment 3, second floor", At: now.Add(-72 * time.Hour)},
		{Text: "omg the concert was insane, they played every single song from the first album", At: now.Add(-5 * time.Minute)},
		{FromMe: true, Text: "wait which songs did they open with", At: now.Add(-4 * time.Minute)},
		{Text: "what's your address again?", At: now.Add(-time.Minute)},
	}}
	for draft, copied := range map[string]bool{
		"my address is 14 Rue des Fleurs, apartment 3, second floor":                     false, // re-asked: answering again is right
		"omg the concert was insane, they played every single song from the first album": true,
		"wait which songs did they open with":                                            true,
	} {
		if got := parrot(draft, in) != ""; got != copied {
			t.Errorf("parrot(%q) = %v, want %v", draft, got, copied)
		}
	}
	js1 := []judged{{candidate: candidate{text: "rise and shine sleepyhead!"}, item: verdictItem{Judged: true, Problem: "restarts the chat"}}}
	js2 := []judged{{candidate: candidate{text: "Rise and shine, sleepyhead"}}, {candidate: candidate{text: "lol he better be ok"}}}
	carryVetoes(js2, js1)
	if !js2[0].item.Judged || js2[0].item.Fits || js2[0].item.Problem != "restarts the chat" || js2[1].item.Judged {
		t.Fatalf("vetoes carried = %+v", js2)
	}
}

// With a checker, every draft it judged to fit is offered, whatever the old scoring thinks of it.
func TestJudgedFitDraftsKeepTheirMark(t *testing.T) {
	in := longMorning(20)
	js := []judged{
		{candidate: candidate{model: "a", text: "glad he lived lol"}, item: verdictItem{Judged: true, Fits: true, Score: 9}, best: true},
		{candidate: candidate{model: "b", text: "haha he's tougher than he looks"}, item: verdictItem{Judged: true, Fits: true, Score: 8}},
		{candidate: candidate{model: "c", text: "morning again cutie"}, item: verdictItem{Judged: true, Score: 2, Problem: "restarts"}},
	}
	opts := rankJudged(js, in, true)
	fits := 0
	for _, o := range opts {
		if o.Fits {
			fits++
		}
		if o.Fits == o.Unfit {
			t.Fatalf("option %+v is both or neither", o)
		}
	}
	if fits != 2 || opts[0].Text != "glad he lived lol" {
		t.Fatalf("options = %+v", opts)
	}
}

// They ask again for something I told them days ago: the checker approves answering again, and
// no copy guard may overrule it, force a rewrite or rank a non-answer above it.
func TestCheckerApprovedRepeatIsKept(t *testing.T) {
	now := time.Date(2026, 12, 20, 21, 0, 0, 0, bt)
	in := Input{Conversation: "Sam", Now: now, History: []Msg{
		{Text: "when's your trip?", At: now.Add(-48 * time.Hour)},
		{FromMe: true, Text: "leaving the 14th, back the 22nd", At: now.Add(-48*time.Hour + time.Minute)},
		{Text: "hey! when do you leave again?", At: now.Add(-time.Minute)},
	}}
	f := &fakeRouter{
		write: func(model, _, _ string, _ int) (int, string) {
			if model == "w/a" {
				return 200, "READ: they asked again\nREPLY: leaving the 14th, back the 22nd!"
			}
			return 200, "READ: x\nREPLY: soon!! so excited"
		},
		check: func(_, _, rest string, _ int) (int, string) {
			var items []string
			best := 0
			for _, line := range strings.Split(rest, "\n") {
				if m := regexp.MustCompile(`^(\d+)\. (.*)$`).FindStringSubmatch(line); m != nil {
					if strings.Contains(m[2], "14th") {
						items = append(items, fmt.Sprintf(`{"n":%s,"fits":true,"score":9}`, m[1]))
						best, _ = strconv.Atoi(m[1])
					} else {
						items = append(items, fmt.Sprintf(`{"n":%s,"fits":true,"score":5,"problem":"dodges the question"}`, m[1]))
					}
				}
			}
			return 200, fmt.Sprintf(`{"moment":"they asked again","verdicts":[%s],"best":%d}`, strings.Join(items, ","), best)
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a", "w/b"}, in)
	if err != nil || d.Text != "leaving the 14th, back the 22nd!" {
		t.Fatalf("draft = %q err = %v (options %+v)", d.Text, err, d.Options)
	}
	if f.round != 1 || d.EchoRetried || d.Check.Retried {
		t.Fatalf("an approved answer was sent back for a rewrite (rounds %d)", f.round)
	}
	if FindEcho("leaving the 14th, back the 22nd!", in) != "" {
		t.Fatal("a line from two days ago counted as a copy of my recent words")
	}
}

// When the rewrite can't be written (every model busy) after the check threw everything out, the
// error says so instead of only "no draft fits".
func TestFailedRewriteIsReported(t *testing.T) {
	f := &fakeRouter{
		write: func(_, _, _ string, round int) (int, string) {
			if round == 1 {
				return 200, "READ: x\nREPLY: rise and shine sleepyhead"
			}
			return 429, `{"error":{"message":"rate-limited upstream"}}`
		},
		check: func(string, string, string, int) (int, string) {
			return 200, verdictJSON(0, []bool{false}, []string{"restarts the chat"})
		},
	}
	srv := f.serve(t)
	defer srv.Close()
	useFitEndpoint(t, srv.URL, 2*time.Second)
	d, err := Generate(context.Background(), "key", []string{"w/a"}, longMorning(20))
	if err == nil || !strings.Contains(err.Error(), "restarts the chat") || !strings.Contains(err.Error(), "couldn't write another") {
		t.Fatalf("err = %v", err)
	}
	if d.Check == nil || d.Check.RewriteFailed == "" {
		t.Fatalf("check = %+v", d.Check)
	}
}

// A draft is judged by a model that didn't write it whenever one is free to.
func TestCheckerIsNotTheWriter(t *testing.T) {
	got := checkOrder([]string{"a:free", "b:free", "c:free"}, []string{"a:free", "d:free", "e:free"}, map[string]bool{"a:free": true, "b:free": true, "d:free": true}, time.Now())
	// The chosen checkers first (one that wrote none of the drafts, then the authors), then the
	// writers: a weak writer never judges ahead of a strong checker.
	want := []string{"c:free", "a:free", "b:free", "e:free", "d:free"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("order %v, want %v", got, want)
	}
}

// A photo's description is read by its form, never by its wording: a screenshot that reads
// "I can't make it" is described; SKIP is a model that declined.
func TestPhotoNoteByLabel(t *testing.T) {
	for raw, want := range map[string]string{
		"PHOTO: a screenshot of a text saying \"I can't make it tonight, sorry\"": "a screenshot of a text saying \"I can't make it tonight, sorry\"",
		"**Photo:** a dog on a beach at sunset":                                   "a dog on a beach at sunset",
		"a red square on a white table":                                           "a red square on a white table", // label left off
	} {
		if got, no := photoNote(raw); no || got != want {
			t.Errorf("photoNote(%q) = %q declined=%v", raw, got, no)
		}
	}
	for _, raw := range []string{"SKIP", "skip - not appropriate", "<think>hmm</think>SKIP"} {
		if _, no := photoNote(raw); !no {
			t.Errorf("%q taken for a description", raw)
		}
	}
}
