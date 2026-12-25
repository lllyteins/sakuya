package storage

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
)

var sha256HexRe = regexp.MustCompile(`^[0-9a-f]{64}$`)

var (
	ErrInvalidHash  = errors.New("invalid sha256 hex")
	ErrHashMismatch = errors.New("content sha256 mismatch")
)

type CASStore struct {
	RootDir string
}

func NewCASStore(rootDir string) (*CASStore, error) {
	if err := os.MkdirAll(rootDir, 0o755); err != nil {
		return nil, fmt.Errorf("mkdir cas dir: %w", err)
	}
	return &CASStore{RootDir: rootDir}, nil
}

func (c *CASStore) Path(hash string) (string, error) {
	if !sha256HexRe.MatchString(hash) {
		return "", ErrInvalidHash
	}
	return filepath.Join(c.RootDir, hash[:2], hash), nil
}

func (c *CASStore) Exists(hash string) (bool, error) {
	p, err := c.Path(hash)
	if err != nil {
		return false, err
	}
	_, err = os.Stat(p)
	if err == nil {
		return true, nil
	}
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return false, err
}

// Put stores content under its SHA-256 digest; returns alreadyExists=true without rewriting when present.
func (c *CASStore) Put(expectedHash string, r io.Reader) (alreadyExists bool, size int64, err error) {
	dst, err := c.Path(expectedHash)
	if err != nil {
		return false, 0, err
	}
	if st, err := os.Stat(dst); err == nil {
		return true, st.Size(), nil
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return false, 0, err
	}
	tmp, err := os.CreateTemp(filepath.Dir(dst), ".cas-*.tmp")
	if err != nil {
		return false, 0, err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(tmp, h), r)
	if err != nil {
		_ = tmp.Close()
		return false, 0, err
	}
	if err := tmp.Close(); err != nil {
		return false, 0, err
	}
	actual := hex.EncodeToString(h.Sum(nil))
	if actual != expectedHash {
		return false, 0, fmt.Errorf("%w: expected %s got %s", ErrHashMismatch, expectedHash, actual)
	}
	if err := os.Rename(tmpPath, dst); err != nil {
		return false, 0, err
	}
	cleanup = false
	return false, n, nil
}

func (c *CASStore) Open(hash string) (*os.File, error) {
	p, err := c.Path(hash)
	if err != nil {
		return nil, err
	}
	return os.Open(p)
}
