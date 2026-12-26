package main

import (
	"context"
	"database/sql"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/storage"
)

var (
	titleStyle = lipgloss.NewStyle().Bold(true).Foreground(lipgloss.Color("86"))
	boxStyle   = lipgloss.NewStyle().Border(lipgloss.RoundedBorder()).BorderForeground(lipgloss.Color("63")).Padding(0, 1)
	okStyle    = lipgloss.NewStyle().Foreground(lipgloss.Color("42"))
	warnStyle  = lipgloss.NewStyle().Foreground(lipgloss.Color("214"))
)

func main() {
	cfgPath := flag.String("config", os.Getenv("FAMILY_HUB_CONFIG"), "path to config.yaml")
	flag.Parse()

	cfg, err := config.Load(*cfgPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "load config: %v\n", err)
		os.Exit(1)
	}
	store, err := storage.Open(cfg.HotDBPath())
	if err != nil {
		fmt.Fprintf(os.Stderr, "open db: %v\n", err)
		os.Exit(1)
	}
	defer store.Close()

	args := flag.Args()
	if len(args) == 0 {
		runInteractiveTUI(cfg, store)
		return
	}

	ctx := context.Background()
	switch args[0] {
	case "status", "doctor":
		prune := len(args) > 1 && args[1] == "--prune"
		fmt.Println(renderDoctorPanel(ctx, cfg, store, prune))
	case "kb":
		handleKB(ctx, store, args[1:])
	case "lexicon":
		handleLexicon(ctx, store, args[1:])
	case "mcp":
		handleMCP(ctx, store, args[1:])
	case "dist":
		handleDist(ctx, store, args[1:])
	default:
		fmt.Fprintf(os.Stderr, "usage: familyctl [status|doctor [--prune]|kb|lexicon|mcp|dist]\n")
		os.Exit(2)
	}
}

func renderDoctorPanel(ctx context.Context, cfg *config.Config, store *storage.Store, prune bool) string {
	var rawCount, cardCount, lexCount, faceCount, outboxQueued, errCount int
	_ = store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM raw_events`).Scan(&rawCount)
	_ = store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM memory_cards WHERE status = 'current'`).Scan(&cardCount)
	_ = store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM lexicon_entries`).Scan(&lexCount)
	_ = store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM face_anchors WHERE active = 1`).Scan(&faceCount)
	_ = store.DB.QueryRowContext(ctx, `SELECT COUNT(*) FROM mcp_outbox WHERE state = 'queued'`).Scan(&outboxQueued)
	_ = store.DB.QueryRowContext(ctx, `SELECT COALESCE(SUM(count), 0) FROM error_fingerprints`).Scan(&errCount)
	kbRev, _ := store.KBRevision(ctx)

	var monthCost float64
	ym := time.Now().UTC().Format("2006-01")
	_ = store.DB.QueryRowContext(ctx, `
		SELECT COALESCE(SUM(cost_usd), 0) FROM billing_logs WHERE strftime('%Y-%m', created_at_ms/1000, 'unixepoch') = ?`, ym).Scan(&monthCost)

	hotBytes := dirSize(cfg.Storage.HotSSDDir)
	coldBytes := dirSize(cfg.Storage.ColdHDDDir)
	prunedMsg := ""
	if prune {
		_ = store.CheckpointAndVacuum(ctx)
		n, _ := storage.PruneSnapshotsGFS(filepath.Join(cfg.Storage.ColdHDDDir, "snapshots"), time.Now())
		prunedMsg = fmt.Sprintf("\nPrune: WAL checkpointed + %d expired snapshots removed", n)
	}

	var cursors []string
	rows, err := store.DB.QueryContext(ctx, `SELECT peer_id, last_pulled_seq, kb_revision FROM sync_cursors ORDER BY peer_id`)
	if err == nil {
		for rows.Next() {
			var peer string
			var seq, rev int64
			if rows.Scan(&peer, &seq, &rev) == nil {
				cursors = append(cursors, fmt.Sprintf("  - %s: seq=%d kb_rev=%d", peer, seq, rev))
			}
		}
		rows.Close()
	}
	cursorText := "  (no synced peers yet)"
	if len(cursors) > 0 {
		cursorText = strings.Join(cursors, "\n")
	}

	statusBadge := okStyle.Render("HEALTHY")
	if errCount > 0 {
		statusBadge = warnStyle.Render(fmt.Sprintf("WARN (%d errors)", errCount))
	}

	body := fmt.Sprintf(
		"%s  [%s]\n"+
			"DB: %s (kb_rev=%d)\n"+
			"Storage: hot=%.2f MB (%s) | cold=%.2f MB (%s)\n"+
			"Counts: raw_events=%d | active_cards=%d | lexicon=%d | faces=%d | mcp_queued=%d\n"+
			"DeepSeek (%s): $%.4f\n"+
			"Sync Cursors:\n%s%s",
		titleStyle.Render("FamilyPocket NAS Doctor"),
		statusBadge,
		cfg.HotDBPath(), kbRev,
		float64(hotBytes)/(1024*1024), cfg.Storage.HotSSDDir,
		float64(coldBytes)/(1024*1024), cfg.Storage.ColdHDDDir,
		rawCount, cardCount, lexCount, faceCount, outboxQueued,
		ym, monthCost,
		cursorText,
		prunedMsg,
	)
	return boxStyle.Render(body)
}

func handleKB(ctx context.Context, store *storage.Store, args []string) {
	rows, err := store.DB.QueryContext(ctx, `SELECT card_id, scope, status, title FROM memory_cards ORDER BY updated_at_ms DESC LIMIT 50`)
	if err != nil {
		fmt.Fprintf(os.Stderr, "kb query: %v\n", err)
		return
	}
	defer rows.Close()
	for rows.Next() {
		var id, scope, status, title string
		if rows.Scan(&id, &scope, &status, &title) == nil {
			fmt.Printf("[%s] %-14s %-8s %s\n", id, scope, status, title)
		}
	}
}

func handleLexicon(ctx context.Context, store *storage.Store, args []string) {
	if len(args) >= 3 && args[0] == "add" {
		term, pinyin := args[1], args[2]
		_ = store.WithWriteTx(ctx, func(tx *sql.Tx) error {
			_, err := tx.ExecContext(ctx, `
				INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
				VALUES (?, 'real:family', 'custom', ?, '[]', 2.0, 1, ?)
				ON CONFLICT(term) DO UPDATE SET pinyin_norm = excluded.pinyin_norm, updated_at_ms = excluded.updated_at_ms`,
				term, pinyin, time.Now().UnixMilli())
			return err
		})
		fmt.Printf("added lexicon term %q (%s)\n", term, pinyin)
		return
	}
	rows, err := store.DB.QueryContext(ctx, `SELECT term, scope, pinyin_norm, hit_count FROM lexicon_entries ORDER BY hit_count DESC LIMIT 50`)
	if err != nil {
		return
	}
	defer rows.Close()
	for rows.Next() {
		var term, scope, pinyin string
		var hits int
		if rows.Scan(&term, &scope, &pinyin, &hits) == nil {
			fmt.Printf("%-20s %-14s %-16s hits=%d\n", term, scope, pinyin, hits)
		}
	}
}

func handleMCP(ctx context.Context, store *storage.Store, args []string) {
	if len(args) >= 2 && (args[0] == "enable" || args[0] == "disable") {
		flagVal := 0
		if args[0] == "enable" {
			flagVal = 1
		}
		if err := store.WithWriteTx(ctx, func(tx *sql.Tx) error {
			if _, err := tx.ExecContext(ctx, `UPDATE mcp_tools_catalog SET enabled = ? WHERE server_id = ?`, flagVal, args[1]); err != nil {
				return err
			}
			_, err := store.BumpKBRevisionTx(ctx, tx)
			return err
		}); err != nil {
			fmt.Fprintf(os.Stderr, "update mcp server %s failed: %v\n", args[1], err)
			return
		}
		fmt.Printf("mcp server %s enabled=%d\n", args[1], flagVal)
		return
	}
	rows, err := store.DB.QueryContext(ctx, `SELECT tool_name, server_id, delivery_mode, enabled FROM mcp_tools_catalog ORDER BY tool_name`)
	if err != nil {
		return
	}
	defer rows.Close()
	for rows.Next() {
		var name, srv, mode string
		var en int
		if rows.Scan(&name, &srv, &mode, &en) == nil {
			fmt.Printf("%-32s server=%-12s mode=%-14s enabled=%d\n", name, srv, mode, en)
		}
	}
}

func handleDist(ctx context.Context, store *storage.Store, args []string) {
	if len(args) >= 4 && args[0] == "set" {
		assetID, deviceID, on := args[1], args[2], args[3] == "on"
		flagVal := 0
		if on {
			flagVal = 1
		}
		_ = store.WithWriteTx(ctx, func(tx *sql.Tx) error {
			_, err := tx.ExecContext(ctx, `
				INSERT INTO dist_targets(asset_id, asset_kind, device_id, auto_sync, updated_at_ms)
				VALUES (?, 'model', ?, ?, ?)
				ON CONFLICT(asset_id, device_id) DO UPDATE SET auto_sync = excluded.auto_sync, updated_at_ms = excluded.updated_at_ms`,
				assetID, deviceID, flagVal, time.Now().UnixMilli())
			return err
		})
		fmt.Printf("dist %s -> %s auto_sync=%d\n", assetID, deviceID, flagVal)
		return
	}
	rows, err := store.DB.QueryContext(ctx, `SELECT asset_id, device_id, auto_sync FROM dist_targets ORDER BY asset_id, device_id`)
	if err != nil {
		return
	}
	defer rows.Close()
	for rows.Next() {
		var a, d string
		var on int
		if rows.Scan(&a, &d, &on) == nil {
			fmt.Printf("%-28s device=%-14s auto_sync=%d\n", a, d, on)
		}
	}
}

type tuiModel struct {
	cfg   *config.Config
	store *storage.Store
	tab   int
}

var tabs = []string{"doctor", "kb", "lexicon", "mcp", "dist"}

func (m tuiModel) Init() tea.Cmd { return nil }

func (m tuiModel) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.KeyMsg:
		switch msg.String() {
		case "q", "ctrl+c":
			return m, tea.Quit
		case "right", "l", "tab":
			m.tab = (m.tab + 1) % len(tabs)
		case "left", "h":
			m.tab = (m.tab + len(tabs) - 1) % len(tabs)
		}
	}
	return m, nil
}

func (m tuiModel) View() string {
	ctx := context.Background()
	var tabBar []string
	for i, name := range tabs {
		if i == m.tab {
			tabBar = append(tabBar, okStyle.Render("["+name+"]"))
		} else {
			tabBar = append(tabBar, name)
		}
	}
	header := titleStyle.Render("familyctl") + "  " + strings.Join(tabBar, " | ") + "  (←/→ switch, q quit)\n\n"
	var body string
	switch tabs[m.tab] {
	case "doctor":
		body = renderDoctorPanel(ctx, m.cfg, m.store, false)
	case "kb":
		body = boxStyle.Render(renderKBList(ctx, m.store))
	case "lexicon":
		body = boxStyle.Render(renderLexiconList(ctx, m.store))
	case "mcp":
		body = boxStyle.Render(renderMCPList(ctx, m.store))
	case "dist":
		body = boxStyle.Render(renderDistList(ctx, m.store))
	}
	return header + body + "\n"
}

func renderKBList(ctx context.Context, store *storage.Store) string {
	rows, err := store.DB.QueryContext(ctx, `SELECT card_id, scope, status, title FROM memory_cards ORDER BY updated_at_ms DESC LIMIT 20`)
	if err != nil {
		return "kb query error"
	}
	defer rows.Close()
	var lines []string
	for rows.Next() {
		var id, scope, status, title string
		if rows.Scan(&id, &scope, &status, &title) == nil {
			lines = append(lines, fmt.Sprintf("[%s] %-12s %-7s %s", id, scope, status, title))
		}
	}
	if len(lines) == 0 {
		return "Knowledge Base: (empty)"
	}
	return strings.Join(lines, "\n")
}

func renderLexiconList(ctx context.Context, store *storage.Store) string {
	rows, err := store.DB.QueryContext(ctx, `SELECT term, scope, pinyin_norm, hit_count FROM lexicon_entries ORDER BY hit_count DESC LIMIT 20`)
	if err != nil {
		return "lexicon query error"
	}
	defer rows.Close()
	var lines []string
	for rows.Next() {
		var term, scope, pinyin string
		var hits int
		if rows.Scan(&term, &scope, &pinyin, &hits) == nil {
			lines = append(lines, fmt.Sprintf("%-18s %-12s %-14s hits=%d", term, scope, pinyin, hits))
		}
	}
	if len(lines) == 0 {
		return "Lexicon: (empty)"
	}
	return strings.Join(lines, "\n")
}

func renderMCPList(ctx context.Context, store *storage.Store) string {
	rows, err := store.DB.QueryContext(ctx, `SELECT tool_name, server_id, delivery_mode, enabled FROM mcp_tools_catalog ORDER BY tool_name`)
	if err != nil {
		return "mcp query error"
	}
	defer rows.Close()
	var lines []string
	for rows.Next() {
		var name, srv, mode string
		var en int
		if rows.Scan(&name, &srv, &mode, &en) == nil {
			lines = append(lines, fmt.Sprintf("%-30s %-10s %-14s enabled=%d", name, srv, mode, en))
		}
	}
	if len(lines) == 0 {
		return "MCP Catalog: (empty)"
	}
	return strings.Join(lines, "\n")
}

func renderDistList(ctx context.Context, store *storage.Store) string {
	rows, err := store.DB.QueryContext(ctx, `SELECT asset_id, device_id, auto_sync FROM dist_targets ORDER BY asset_id, device_id`)
	if err != nil {
		return "dist query error"
	}
	defer rows.Close()
	var lines []string
	for rows.Next() {
		var a, d string
		var on int
		if rows.Scan(&a, &d, &on) == nil {
			lines = append(lines, fmt.Sprintf("%-26s %-12s auto_sync=%d", a, d, on))
		}
	}
	if len(lines) == 0 {
		return "Dist Targets: (empty)"
	}
	return strings.Join(lines, "\n")
}

func runInteractiveTUI(cfg *config.Config, store *storage.Store) {
	p := tea.NewProgram(tuiModel{cfg: cfg, store: store})
	if _, err := p.Run(); err != nil {
		fmt.Println(renderDoctorPanel(context.Background(), cfg, store, false))
	}
}

func dirSize(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if info, err := d.Info(); err == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}
