package mailfmt

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
)

// SaveAvatar stores a small profile picture under <dataDir>/avatars and returns its path.
func SaveAvatar(dataDir, key string, data []byte) (string, error) {
	sum := sha256.Sum256([]byte(key))
	d := filepath.Join(dataDir, "avatars")
	if err := os.MkdirAll(d, 0o700); err != nil {
		return "", err
	}
	p := filepath.Join(d, hex.EncodeToString(sum[:12])+".jpg")
	return p, os.WriteFile(p, data, 0o600)
}
