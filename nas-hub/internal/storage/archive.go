package storage

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/klauspost/compress/zstd"
)

// RecordError deduplicates internal error logs by fingerprint hash.
func (s *Store) RecordError(ctx context.Context, category, msg string, nowMs int64) error {
	sum := sha256.Sum256([]byte(category + ":" + msg))
	fp := hex.EncodeToString(sum[:16])
	return s.WithWriteTx(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, `
			INSERT INTO error_fingerprints(fingerprint, sample_msg, count, first_seen_ms, last_seen_ms)
			VALUES (?, ?, 1, ?, ?)
			ON CONFLICT(fingerprint) DO UPDATE SET
				count = count + 1,
				last_seen_ms = excluded.last_seen_ms`,
			fp, msg, nowMs, nowMs)
		return err
	})
}

// FoldBillingOlderThan30Days aggregates billing_logs older than 30 days into billing_monthly and deletes raw rows.
func (s *Store) FoldBillingOlderThan30Days(ctx context.Context, now time.Time) (int64, error) {
	cutoffMs := now.AddDate(0, 0, -30).UnixMilli()
	var deleted int64
	err := s.WithWriteTx(ctx, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO billing_monthly(month_ym, model, input_tokens, output_tokens, cost_usd)
			SELECT strftime('%Y-%m', created_at_ms / 1000, 'unixepoch'),
			       model,
			       SUM(input_tokens),
			       SUM(output_tokens),
			       SUM(cost_usd)
			FROM billing_logs
			WHERE created_at_ms < ?
			GROUP BY 1, 2
			ON CONFLICT(month_ym, model) DO UPDATE SET
				input_tokens = billing_monthly.input_tokens + excluded.input_tokens,
				output_tokens = billing_monthly.output_tokens + excluded.output_tokens,
				cost_usd = billing_monthly.cost_usd + excluded.cost_usd`, cutoffMs); err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx, `DELETE FROM billing_logs WHERE created_at_ms < ?`, cutoffMs)
		if err != nil {
			return err
		}
		deleted, err = res.RowsAffected()
		return err
	})
	return deleted, err
}

// ColdFlush creates a consistent SQLite snapshot compressed with zstd into coldDir/snapshots
// and exports human-readable Markdown cards into coldDir/markdown.
func (s *Store) ColdFlush(ctx context.Context, coldDir string, now time.Time) (string, error) {
	snapDir := filepath.Join(coldDir, "snapshots")
	mdDir := filepath.Join(coldDir, "markdown")
	if err := os.MkdirAll(snapDir, 0o755); err != nil {
		return "", err
	}
	if err := os.MkdirAll(mdDir, 0o755); err != nil {
		return "", err
	}

	tmpDB := filepath.Join(snapDir, fmt.Sprintf(".snap-%d.sqlite", now.UnixNano()))
	defer func() { _ = os.Remove(tmpDB) }()

	// VACUUM INTO produces a clean, self-contained online snapshot without blocking readers.
	s.writeMu.Lock()
	_, err := s.DB.ExecContext(ctx, fmt.Sprintf("VACUUM INTO '%s'", strings.ReplaceAll(tmpDB, "'", "''")))
	s.writeMu.Unlock()
	if err != nil {
		return "", fmt.Errorf("vacuum into: %w", err)
	}

	outPath := filepath.Join(snapDir, fmt.Sprintf("family_hub_%s.sqlite.zst", now.UTC().Format("2006-01-02")))
	if err := compressZstd(tmpDB, outPath); err != nil {
		return "", err
	}
	if err := s.exportMarkdown(ctx, filepath.Join(mdDir, fmt.Sprintf("kb_%s.md", now.UTC().Format("2006-01-02")))); err != nil {
		return "", err
	}
	return outPath, nil
}

func compressZstd(srcPath, dstPath string) error {
	in, err := os.Open(srcPath)
	if err != nil {
		return err
	}
	defer in.Close()

	tmpDst := dstPath + ".tmp"
	out, err := os.Create(tmpDst)
	if err != nil {
		return err
	}
	enc, err := zstd.NewWriter(out)
	if err != nil {
		_ = out.Close()
		_ = os.Remove(tmpDst)
		return err
	}
	if _, err := io.Copy(enc, in); err != nil {
		_ = enc.Close()
		_ = out.Close()
		_ = os.Remove(tmpDst)
		return err
	}
	if err := enc.Close(); err != nil {
		_ = out.Close()
		_ = os.Remove(tmpDst)
		return err
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(tmpDst)
		return err
	}
	return os.Rename(tmpDst, dstPath)
}

func (s *Store) exportMarkdown(ctx context.Context, path string) error {
	rows, err := s.DB.QueryContext(ctx, `
		SELECT scope, title, body_text, status
		FROM memory_cards
		WHERE status = 'current'
		ORDER BY scope, updated_at_ms DESC`)
	if err != nil {
		return err
	}
	defer rows.Close()

	var b strings.Builder
	b.WriteString("# FamilyPocket Knowledge Archive\n\n")
	for rows.Next() {
		var scope, title, body, status string
		if err := rows.Scan(&scope, &title, &body, &status); err != nil {
			return err
		}
		fmt.Fprintf(&b, "## [%s] %s\n\n%s\n\n", scope, title, body)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	return os.WriteFile(path, []byte(b.String()), 0o644)
}

// PruneSnapshotsGFS enforces Grandfather-Father-Son retention:
// keep last 7 daily, 4 weekly (ISO week), and 12 monthly snapshots.
func PruneSnapshotsGFS(snapDir string, now time.Time) (int, error) {
	entries, err := os.ReadDir(snapDir)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	type snap struct {
		name string
		day  time.Time
	}
	var snaps []snap
	for _, e := range entries {
		if e.IsDir() || !strings.HasPrefix(e.Name(), "family_hub_") || !strings.HasSuffix(e.Name(), ".sqlite.zst") {
			continue
		}
		dateStr := strings.TrimSuffix(strings.TrimPrefix(e.Name(), "family_hub_"), ".sqlite.zst")
		t, err := time.Parse("2006-01-02", dateStr)
		if err != nil {
			continue
		}
		snaps = append(snaps, snap{name: e.Name(), day: t})
	}
	// Sort newest first so the latest snapshot in each bucket is retained.
	sort.Slice(snaps, func(i, j int) bool { return snaps[i].day.After(snaps[j].day) })

	keep := map[string]bool{}
	dailyCount := 0
	weeks := map[string]bool{}
	months := map[string]bool{}

	for _, sn := range snaps {
		if sn.day.After(now.UTC().AddDate(0, 0, 1)) {
			keep[sn.name] = true
			continue
		}
		if dailyCount < 7 {
			keep[sn.name] = true
			dailyCount++
			continue
		}
		y, w := sn.day.ISOWeek()
		wkKey := fmt.Sprintf("%04d-W%02d", y, w)
		if len(weeks) < 4 && !weeks[wkKey] {
			weeks[wkKey] = true
			keep[sn.name] = true
			continue
		}
		moKey := sn.day.Format("2006-01")
		if len(months) < 12 && !months[moKey] {
			months[moKey] = true
			keep[sn.name] = true
			continue
		}
	}

	removed := 0
	for _, sn := range snaps {
		if !keep[sn.name] {
			if err := os.Remove(filepath.Join(snapDir, sn.name)); err == nil {
				removed++
			}
		}
	}
	return removed, nil
}
