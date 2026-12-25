// Package gifs searches Tenor or GIPHY with your own API key and downloads the chosen GIF.
// Network only; nothing is kept in memory.
package gifs

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type Result struct {
	ID      string `json:"id"`
	Preview string `json:"preview"` // small GIF for the picker grid
	GIF     string `json:"gif"`
	MP4     string `json:"mp4"`
	Width   int    `json:"w"`
	Height  int    `json:"h"`
}

var hc = &http.Client{Timeout: 10 * time.Second}

// Search uses Tenor if the key looks like a Google API key (AIza…), else GIPHY.
func Search(ctx context.Context, key, query string) ([]Result, error) {
	if key == "" {
		return nil, errors.New("add a Tenor or GIPHY API key in Settings → Chat")
	}
	if strings.HasPrefix(key, "AIza") {
		return tenor(ctx, key, query)
	}
	return giphy(ctx, key, query)
}

func getJSON(ctx context.Context, u string, out any) error {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	resp, err := hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 300))
		return fmt.Errorf("GIF service %d: %s", resp.StatusCode, b)
	}
	return json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(out)
}

func tenor(ctx context.Context, key, q string) ([]Result, error) {
	endpoint := "featured"
	params := url.Values{"key": {key}, "client_key": {"frequency"}, "limit": {"30"}, "media_filter": {"tinygif,gif,mp4"}, "contentfilter": {"medium"}}
	if strings.TrimSpace(q) != "" {
		endpoint = "search"
		params.Set("q", q)
	}
	var r struct {
		Results []struct {
			ID           string `json:"id"`
			MediaFormats map[string]struct {
				URL  string `json:"url"`
				Dims []int  `json:"dims"`
			} `json:"media_formats"`
		} `json:"results"`
	}
	if err := getJSON(ctx, "https://tenor.googleapis.com/v2/"+endpoint+"?"+params.Encode(), &r); err != nil {
		return nil, err
	}
	out := make([]Result, 0, len(r.Results))
	for _, x := range r.Results {
		g := x.MediaFormats["gif"]
		res := Result{ID: x.ID, Preview: x.MediaFormats["tinygif"].URL, GIF: g.URL, MP4: x.MediaFormats["mp4"].URL}
		if len(g.Dims) == 2 {
			res.Width, res.Height = g.Dims[0], g.Dims[1]
		}
		out = append(out, res)
	}
	return out, nil
}

func giphy(ctx context.Context, key, q string) ([]Result, error) {
	endpoint := "trending"
	params := url.Values{"api_key": {key}, "limit": {"30"}, "rating": {"pg-13"}}
	if strings.TrimSpace(q) != "" {
		endpoint = "search"
		params.Set("q", q)
	}
	var r struct {
		Data []struct {
			ID     string `json:"id"`
			Images map[string]struct {
				URL    string `json:"url"`
				MP4    string `json:"mp4"`
				Width  string `json:"width"`
				Height string `json:"height"`
			} `json:"images"`
		} `json:"data"`
	}
	if err := getJSON(ctx, "https://api.giphy.com/v1/gifs/"+endpoint+"?"+params.Encode(), &r); err != nil {
		return nil, err
	}
	out := make([]Result, 0, len(r.Data))
	for _, x := range r.Data {
		var w, h int
		fmt.Sscan(x.Images["original"].Width, &w)
		fmt.Sscan(x.Images["original"].Height, &h)
		out = append(out, Result{ID: x.ID, Preview: x.Images["fixed_width_small"].URL, GIF: x.Images["downsized"].URL,
			MP4: x.Images["original"].MP4, Width: w, Height: h})
	}
	return out, nil
}

// Download saves the chosen GIF (MP4 for apps that play GIFs as silent video) and returns the path.
func Download(ctx context.Context, dir string, r Result, preferMP4 bool) (string, error) {
	src, ext := r.GIF, ".gif"
	if preferMP4 && r.MP4 != "" {
		src, ext = r.MP4, ".mp4"
	}
	if src == "" {
		return "", errors.New("this GIF has no file to download; pick another one")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, src, nil)
	if err != nil {
		return "", err
	}
	resp, err := hc.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", fmt.Errorf("the GIF service answered %d; pick another one", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 15<<20))
	if err != nil {
		return "", err
	}
	if len(data) == 0 {
		return "", errors.New("the GIF came back empty; pick another one")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	p := filepath.Join(dir, "gif-"+safeID(r.ID)+ext)
	return p, os.WriteFile(p, data, 0o600)
}

// safeID keeps a file name from the service's id: letters, digits, '-' and '_' only.
func safeID(id string) string {
	b := strings.Map(func(c rune) rune {
		if c == '-' || c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') {
			return c
		}
		return -1
	}, id)
	if b == "" {
		b = fmt.Sprintf("%d", time.Now().UnixNano())
	}
	return b
}
