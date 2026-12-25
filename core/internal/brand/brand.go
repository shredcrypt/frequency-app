// Package brand serves Frequency's icon on the little sign-in pages it hosts on localhost, so
// the browser shows Frequency's icon (not a cached one from another app that used the same port).
package brand

import (
	_ "embed"
	"net/http"
)

//go:embed favicon.png
var favicon []byte

// Head goes inside <head>: a fresh icon URL so browsers don't reuse a cached favicon for the port.
const Head = `<link rel="icon" type="image/png" href="/frequency-favicon.png?v=2">`

// ServeIcon answers favicon requests; returns true if it did.
func ServeIcon(w http.ResponseWriter, r *http.Request) bool {
	switch r.URL.Path {
	case "/favicon.ico", "/favicon.png", "/frequency-favicon.png":
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Cache-Control", "no-cache")
		_, _ = w.Write(favicon)
		return true
	}
	return false
}
