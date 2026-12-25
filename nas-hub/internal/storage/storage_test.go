package storage_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/familypocket/nas-hub/internal/storage"
)

func TestCASDedupeAndHashVerification(t *testing.T) {
	cas, err := storage.NewCASStore(filepath.Join(t.TempDir(), "cas"))
	if err != nil {
		t.Fatal(err)
	}
	data := []byte("baby photo raw bytes")
	sum := sha256.Sum256(data)
	hash := hex.EncodeToString(sum[:])

	exists, size, err := cas.Put(hash, bytes.NewReader(data))
	if err != nil || exists || size != int64(len(data)) {
		t.Fatalf("first put unexpected: exists=%v size=%d err=%v", exists, size, err)
	}

	// Second put with same hash must short-circuit as AlreadyExists.
	exists, size, err = cas.Put(hash, bytes.NewReader(data))
	if err != nil || !exists || size != int64(len(data)) {
		t.Fatalf("second put expected exists=true, got exists=%v size=%d err=%v", exists, size, err)
	}

	// Corrupted payload must fail with ErrHashMismatch.
	wrongSum := sha256.Sum256([]byte("different"))
	if _, _, err := cas.Put(hex.EncodeToString(wrongSum[:]), bytes.NewReader(data)); err == nil {
		t.Fatalf("expected hash mismatch error")
	}
}

func TestColdFlushAndGFSRetention(t *testing.T) {
	dir := t.TempDir()
	store, err := storage.Open(filepath.Join(dir, "hot", "hub.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	now := time.Date(2026, 12, 25, 3, 30, 0, 0, time.UTC)
	snapPath, err := store.ColdFlush(context.Background(), filepath.Join(dir, "cold"), now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(snapPath); err != nil {
		t.Fatalf("expected snapshot at %s: %v", snapPath, err)
	}

	// Create 45 daily fake snapshots and verify GFS prunes excess.
	snapDir := filepath.Join(dir, "cold", "snapshots")
	for i := 0; i < 45; i++ {
		d := now.AddDate(0, 0, -i).Format("2006-01-02")
		p := filepath.Join(snapDir, "family_hub_"+d+".sqlite.zst")
		if _, err := os.Stat(p); os.IsNotExist(err) {
			if err := os.WriteFile(p, []byte("zst"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	removed, err := storage.PruneSnapshotsGFS(snapDir, now)
	if err != nil {
		t.Fatal(err)
	}
	if removed == 0 {
		t.Fatalf("expected GFS retention to prune excess daily snapshots")
	}
	entries, _ := os.ReadDir(snapDir)
	if len(entries) > 7+4+12 {
		t.Fatalf("retained %d snapshots, exceeds GFS bound", len(entries))
	}
}
