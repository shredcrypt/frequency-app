package ai

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"syscall"
	"time"
)

// Failure is why no draft could be written, in plain words for the person, with what can be done
// about it. Which model said what is in Detail, for the log.
type Failure struct {
	Text     string
	Reason   string    // Text without when it works again, for once that time has passed
	RetryAt  time.Time // when a draft can work again (zero: waiting doesn't help)
	NeedsKey bool      // a key in Settings → AI solves it
	Detail   string
	// Private: Text holds the check's own words about the conversation (they may quote the chat), so
	// it goes on the card only, never into a log.
	Private bool
	cause   error
}

func (f *Failure) Error() string { return f.Text }

// LogSafe is any draft error as it may be written to a log: the check's words about the chat (they
// may quote it) never are.
func LogSafe(err error) string {
	if err == nil {
		return ""
	}
	var f *Failure
	if errors.As(err, &f) {
		return f.LogText()
	}
	if errors.Is(err, errNoFit) {
		return "no draft fits this moment (the check's reason is on the card only: it may quote the chat)"
	}
	return err.Error()
}

// LogText is Text as it may be written to a log.
func (f *Failure) LogText() string {
	if f.Private {
		return "no draft fits this moment (the check's reason is on the card only: it may quote the chat)"
	}
	return f.Text
}
func (f *Failure) Unwrap() error { return f.cause }

// modelFail is one model's failed try; gatherError is all of them, when none wrote a reply.
type modelFail struct {
	model string
	err   error
	until time.Time // it rests until then (zero: not known)
}

type gatherError []modelFail

func (g gatherError) Error() string {
	var l []string
	for _, f := range g {
		l = append(l, shortName(f.model)+": "+shortReason(f.err.Error()))
	}
	return strings.Join(l, " · ")
}

// withResting adds when each failed model may be asked again, and the models that weren't even
// tried because they are resting: what can be written next, and when, depends on those too.
func (g gatherError) withResting(models []string, now time.Time) gatherError {
	healthMu.Lock()
	defer healthMu.Unlock()
	tried := map[string]bool{}
	for i, f := range g {
		tried[f.model] = true
		if u := modelHealth.cooldownUntil[f.model]; u.After(now) {
			g[i].until = u
		}
	}
	for _, m := range models {
		m = strings.TrimSpace(m)
		u := modelHealth.cooldownUntil[m]
		if m == "" || tried[m] || !u.After(now) {
			continue
		}
		tried[m] = true
		err := modelHealth.lastErr[m]
		if err == nil {
			err = errors.New("busy")
		}
		g = append(g, modelFail{model: m, err: err, until: u})
	}
	return g
}

type failKind int

const (
	failUnusable failKind = iota // it answered, with nothing that can be sent
	failBusy                     // busy, overloaded, slow, broken for a moment
	failDaily                    // its free requests for the day are used up
	failKey                      // it refused the key
	failOffline                  // never reached
	failRefused                  // it won't take this request (too long, model gone): waiting doesn't help
)

func kindOf(err error) failKind {
	l := strings.ToLower(err.Error())
	switch {
	case isDailyCap(err):
		return failDaily
	case keyRefused(err):
		return failKey
	case offline(err, l):
		return failOffline
	case isRateLimited(l) || errors.Is(err, context.DeadlineExceeded) || strings.Contains(l, "http 408") || strings.Contains(l, "http 5") ||
		strings.Contains(l, "overloaded") || strings.Contains(l, "busy") || strings.Contains(l, "timeout") || strings.Contains(l, "timed out"):
		return failBusy
	case strings.Contains(l, "http 4") || strings.Contains(l, "unavailable for free") || strings.Contains(l, "no endpoints"):
		return failRefused
	}
	return failUnusable
}

// offline: the request never got an answer through: no connection, or it broke on the way (a VPN
// switching, Wi-Fi dropping). Waiting helps; the model is not to blame.
func offline(err error, l string) bool {
	var ne net.Error
	if errors.As(err, &ne) && !ne.Timeout() {
		return true
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.ECONNREFUSED) {
		return true
	}
	for _, w := range []string{"dial tcp", "no such host", "network is unreachable", "connection reset", "connection refused", "broken pipe",
		"unexpected eof", "eof", "tls handshake", "network connection was lost", "no route to host"} {
		if strings.Contains(l, w) {
			return true
		}
	}
	return false
}

const goneWords = "the chosen models aren't offered any more"

// refusalWords says why a model didn't take the request, never in the provider's own words.
func refusalWords(err error) string {
	l := strings.ToLower(err.Error())
	switch {
	case strings.Contains(l, "http 413") || strings.Contains(l, "too large") || strings.Contains(l, "too long") || strings.Contains(l, "context length"):
		return "this chat is too long for it"
	case strings.Contains(l, "http 404") || strings.Contains(l, "no longer") || strings.Contains(l, "does not exist") ||
		strings.Contains(l, "unavailable for free") || strings.Contains(l, "no endpoints"):
		return goneWords
	case strings.Contains(l, "http 403"):
		return "it refuses requests from this network or account (a VPN can cause this)"
	}
	return "it didn't accept the request"
}

// answerWords says what was wrong with an answer nobody could send.
func answerWords(err error) string {
	l := strings.ToLower(err.Error())
	switch {
	case strings.Contains(l, "copied"):
		return "they only repeated a message already in the chat"
	case strings.Contains(l, "empty") || strings.Contains(l, "without a reply"):
		return "they were empty"
	case strings.Contains(l, "cut off"):
		return "they were cut off"
	}
	return "they made no sense"
}

// briefWords is the same in a few words, for a note beside a draft. Names and details are logged.
func briefWords(err error) string {
	var tries gatherError
	if !errors.As(err, &tries) || len(tries) == 0 {
		if errors.Is(err, context.DeadlineExceeded) {
			return "out of time"
		}
		return "the AI gave no answer"
	}
	count := map[failKind]int{}
	for _, t := range tries {
		count[kindOf(t.err)]++
	}
	switch {
	case count[failOffline] == len(tries):
		return "the AI couldn't be reached"
	case count[failBusy]+count[failOffline] > 0:
		return "the AI was busy"
	case count[failDaily] > 0:
		return "the AI's free requests for today are used up"
	case count[failKey] > 0:
		return "the AI refused the key"
	}
	return "the AI gave no usable answer"
}

// skippedWords is why a draft wasn't checked, as shown after "not checked: ".
func skippedWords(err error) string {
	if errors.Is(err, errCheckLimit) || errors.Is(err, errCheckTime) || errors.Is(err, errNoChecker) {
		return err.Error()
	}
	return strings.Replace(briefWords(err), "the AI", "the AI that checks drafts", 1)
}

// tookTooLong: the whole draft ran out of time (a run replaced by a newer one is cancelled, not this).
func tookTooLong(err error) error {
	detail := fmt.Sprint(err)
	if errors.Is(err, errNoFit) { // the check's words about the chat never go into the log
		detail = "the check threw every draft out"
	}
	return &Failure{Text: "The AI took too long to answer. Ask for a new draft to try again.", Detail: detail, cause: err}
}

// sentence starts with a capital letter.
func sentence(s string) string {
	r := []rune(s)
	if len(r) == 0 {
		return s
	}
	return strings.ToUpper(string(r[:1])) + string(r[1:])
}

// clockWords is "at 3:04 PM", or "at 8:00 AM on Tuesday" when that is another day (never "tomorrow":
// the card may still be read after midnight).
func clockWords(now, t time.Time) string {
	t = t.In(now.Location())
	if t.YearDay() != now.YearDay() {
		return "at " + t.Format("3:04 PM") + " on " + t.Format("Monday")
	}
	return "at " + t.Format("3:04 PM")
}

// plainFailure turns "no model wrote a reply" into one plain reason and the earliest time a draft
// can work again. out: OpenRouter's free requests are used up, and these were the backups' tries.
func plainFailure(err error, out bool, now time.Time) error {
	if errors.Is(err, errNoFit) {
		return &Failure{Text: strings.TrimSuffix(sentence(err.Error()), ".") + ". Ask for a new draft to try again.", Detail: "the check threw every draft out", Private: true, cause: err}
	}
	var tries gatherError
	if !errors.As(err, &tries) || len(tries) == 0 {
		return err // the draft was stopped: that says why itself
	}
	f := &Failure{Detail: tries.Error(), cause: err}
	count := map[failKind]int{}
	var soonest time.Time // of the models that only need time
	refused, unusable, turnedDown := "", "", ""
	for _, t := range tries {
		k := kindOf(t.err)
		count[k]++
		switch k {
		case failKey:
			if refused = BackupLabel(t.model); refused == "" {
				refused = "OpenRouter"
			}
		case failUnusable:
			unusable = answerWords(t.err)
		case failRefused:
			turnedDown = refusalWords(t.err)
		case failBusy, failDaily, failOffline:
			wait, ok := cooldownFor(t.err)
			if !ok {
				wait = 2 * time.Minute
			}
			at := now.Add(wait)
			if !t.until.IsZero() {
				at = t.until
			}
			if soonest.IsZero() || at.Before(soonest) {
				soonest = at
			}
		}
	}
	back := openRouterBack(now)
	if out && (soonest.IsZero() || back.Before(soonest)) {
		soonest = back
	}
	if !soonest.IsZero() {
		// Up to the next minute, so the time shown is never too early.
		f.RetryAt = soonest.Add(time.Minute - time.Nanosecond).Truncate(time.Minute)
	}
	outWords := "OpenRouter's free AI requests for today are used up until " + strings.TrimPrefix(clockWords(now, back), "at ")
	outShort := "OpenRouter's free AI requests for today are used up"
	switch {
	case count[failOffline] == len(tries):
		f.Text = "The AI couldn't be reached. Check your internet connection."
	case count[failKey] == len(tries):
		f.NeedsKey = true
		f.Text = refused + " refused its key. Check it in Settings → AI."
		if out {
			f.Text = outWords + ", and " + f.Text
		}
	case out && count[failDaily]+count[failKey] == len(tries):
		f.Reason = "All the free AI requests for today are used up."
		f.Text = f.Reason + " They come back " + clockWords(now, f.RetryAt) + "."
		if f.RetryAt.Before(back) { // a backup frees its requests one by one, not all at once
			f.Reason = "All the free AI requests are used up for now."
			f.Text = f.Reason + " The next one can be used " + clockWords(now, f.RetryAt) + "."
		}
	case count[failBusy]+count[failDaily]+count[failOffline] > 0 && out:
		f.Reason = outShort + ", and the backups are busy."
		// One time only, the one that matters: when a draft can come again (the app's "tries again then" follows it).
		f.Text = outShort + ", and the backups are busy. They should answer again " + clockWords(now, f.RetryAt) + "."
	case count[failBusy]+count[failDaily]+count[failOffline] > 0:
		f.Reason = "The free AI models are busy."
		f.Text = f.Reason + " They should answer again " + clockWords(now, f.RetryAt) + "."
	case count[failRefused] > 0 && out:
		f.Text = outWords + ", and the backups couldn't help: " + turnedDown + "."
	case count[failRefused] > 0:
		f.RetryAt = time.Time{}
		f.Text = "No AI model could write this draft: " + turnedDown + "."
		if turnedDown == goneWords {
			f.NeedsKey = true
			f.Text += " Choose others in Settings → AI."
		}
	default:
		f.RetryAt = time.Time{}
		f.Text = "The AI's answers couldn't be used: " + unusable + ". Ask for a new draft to try again."
	}
	if out && refused != "" && count[failKey] < len(tries) { // the rest is only waiting; this needs the person
		f.NeedsKey = true
		f.Text += " " + refused + " refused its key: replace it in Settings → AI."
		if f.Reason != "" {
			f.Reason += " " + refused + " refused its key: replace it in Settings → AI."
		}
	}
	if f.Reason == "" {
		f.Reason = f.Text
	}
	return f
}
