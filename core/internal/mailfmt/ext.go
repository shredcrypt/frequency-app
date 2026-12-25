package mailfmt

import (
	"mime"
	"path/filepath"
	"strings"
)

var common = map[string]string{
	"image/jpeg": ".jpg", "image/jpg": ".jpg", "image/png": ".png", "image/gif": ".gif", "image/webp": ".webp",
	"image/heic": ".heic", "image/heif": ".heif", "video/mp4": ".mp4", "video/quicktime": ".mov", "video/3gpp": ".3gp",
	"video/webm": ".webm", "audio/ogg": ".ogg", "audio/mpeg": ".mp3", "audio/mp4": ".m4a", "audio/aac": ".aac",
	"audio/x-m4a": ".m4a", "audio/wav": ".wav", "application/pdf": ".pdf", "text/plain": ".txt",
	"application/zip": ".zip",
}

// ExtFor returns the everyday extension for a MIME type (".jpg", not ".pjpeg"; ".mp4", not ".mpg4").
func ExtFor(mt string) string {
	mt = strings.ToLower(strings.TrimSpace(strings.SplitN(mt, ";", 2)[0]))
	if e, ok := common[mt]; ok {
		return e
	}
	if exts, _ := mime.ExtensionsByType(mt); len(exts) > 0 {
		return exts[0]
	}
	return ""
}

// FixName gives a file name the everyday extension for its MIME type when its own is missing or odd.
func FixName(name, mt string) string {
	want := ExtFor(mt)
	if want == "" {
		return name
	}
	ext := strings.ToLower(filepath.Ext(name))
	if ext == want || (want == ".jpg" && ext == ".jpeg") {
		return name
	}
	if odd := map[string]bool{"": true, ".pjpeg": true, ".pjp": true, ".jfif": true, ".jpe": true, ".mpg4": true, ".mp4v": true, ".oga": true, ".opus": true, ".spx": true}; odd[ext] {
		return strings.TrimSuffix(name, filepath.Ext(name)) + want
	}
	return name
}

// MimeFor is the MIME type for a file name, never empty. Go's own table is small (no .heic, .m4v…).
func MimeFor(name string) string {
	ext := strings.ToLower(filepath.Ext(name))
	for mt, e := range common {
		if e == ext && mt != "image/jpg" && mt != "audio/x-m4a" {
			return mt
		}
	}
	switch ext {
	case ".jpeg":
		return "image/jpeg"
	case ".m4v":
		return "video/mp4"
	case ".mkv":
		return "video/x-matroska"
	case ".avi":
		return "video/x-msvideo"
	case ".tif", ".tiff":
		return "image/tiff"
	}
	if mt := mime.TypeByExtension(ext); mt != "" {
		return strings.TrimSpace(strings.SplitN(mt, ";", 2)[0])
	}
	return "application/octet-stream"
}

// IsGIF: a GIF picked in the app. WhatsApp and Signal play GIFs as silent videos named gif-*.mp4.
func IsGIF(name string) bool {
	b := strings.ToLower(filepath.Base(name))
	return strings.HasSuffix(b, ".gif") || (strings.HasPrefix(b, "gif-") && strings.HasSuffix(b, ".mp4"))
}
