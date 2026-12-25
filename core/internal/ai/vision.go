package ai

import (
	"context"
	"encoding/base64"
	"errors"
	"regexp"
	"strings"
	"sync"
	"time"
)

var visionCooldown sync.Map // model → time it may be tried again for images

// VisionModels look at a photo someone sent so the draft can react to what is in it. Free models
// that take images (OpenRouter's model list, 19 Dec 2026: input_modalities includes "image").
var VisionModels = []string{
	"google/gemma-4-31b-it:free",
	"nvidia/nemotron-3.5-super-vl:free",
	"google/gemma-4-26b-a4b-it:free",
}

const visionPrompt = `Someone sent this photo in a private chat. Describe it for a person who will text back without seeing it.
One line, at most 25 words: what it shows, who or what is in it and what they're doing, any visible text, and the mood.
Plain and factual, no preamble, no guessing at names. If it's a screenshot, say what it's of and its main text.
Answer in exactly this form: PHOTO: <the description>
If you won't or can't describe it, answer exactly: SKIP`

// photoLabel heads a description, SKIP is a model that declined: the form decides, never the
// wording (a screenshot that reads "I can't make it" is a description). An answer in neither form
// is taken as the description (some models leave the label off).
var (
	photoLabel = regexp.MustCompile(`(?is)^[\s*_#>]*photo[\s*_]*:[\s*_]*(.+)$`)
	skipLabel  = regexp.MustCompile(`(?i)^[\s*_#>]*skip\b`)
)

// photoNote reads a vision model's answer: the description, or declined.
func photoNote(raw string) (note string, declined bool) {
	text := stripThinking(raw)
	if skipLabel.MatchString(text) {
		return "", true
	}
	note = text
	if m := photoLabel.FindStringSubmatch(text); m != nil {
		note = m[1]
	}
	note = strings.Join(strings.Fields(note), " ")
	if r := []rune(note); len(r) > 1 && strings.ContainsRune("\"“", r[0]) && strings.ContainsRune("\"”", r[len(r)-1]) {
		note = string(r[1 : len(r)-1]) // wrapped in quotes as a whole: not part of it
	}
	return strings.TrimSpace(note), false
}

// ErrDeclined means every vision model that answered refused to describe the photo.
var ErrDeclined = errors.New("the free AI models refused to describe it")

// ErrDailyLimit means today's free requests are used up.
var ErrDailyLimit = errors.New("today's free AI allowance is used up")

// DescribeImage returns a one-line description of a JPEG, PNG or WebP, trying the vision models
// in turn, and how many model requests that took. mime is the image's type ("image/jpeg").
func DescribeImage(ctx context.Context, key string, img []byte, mime string) (note, model string, requests int, err error) {
	if key == "" {
		return "", "", 0, errors.New("no OpenRouter key")
	}
	if keyCooling(key, time.Now()) {
		return "", "", 0, ErrDailyLimit
	}
	msgs := []map[string]any{{"role": "user", "content": []map[string]any{
		{"type": "text", "text": visionPrompt},
		{"type": "image_url", "image_url": map[string]any{"url": "data:" + mime + ";base64," + base64.StdEncoding.EncodeToString(img)}},
	}}}
	var fails []string
	declined := 0
	// Vision failures are kept apart from drafting: a model that can't take this image stays
	// usable for text.
	for _, m := range VisionModels {
		if until, ok := visionCooldown.Load(m); ok && time.Now().Before(until.(time.Time)) {
			continue
		}
		requests++
		text, err := complete(ctx, key, m, msgs)
		if err == nil {
			var no bool
			if text, no = photoNote(text); no {
				err = errors.New("declined to describe")
				declined++
			} else if text == "" {
				err = errors.New("empty reply")
			}
		}
		if err == nil {
			visionCooldown.Delete(m)
			return trimRunes(text, 220), m, requests, nil
		}
		if ctx.Err() != nil {
			return "", "", requests, ctx.Err()
		}
		if keyIsOut(ctx, key, err) {
			noteKeyCooldown(key, openRouterRest(time.Now()))
			return "", "", requests, ErrDailyLimit
		}
		if d, ok := cooldownFor(err); ok {
			visionCooldown.Store(m, time.Now().Add(d).Round(0)) // wall clock: time asleep counts
		}
		fails = append(fails, shortName(m)+": "+shortReason(err.Error()))
	}
	if len(fails) == 0 {
		return "", "", requests, errors.New("no vision model is available right now")
	}
	if declined == len(fails) {
		return "", "", requests, ErrDeclined
	}
	return "", "", requests, errors.New(strings.Join(fails, " · "))
}
