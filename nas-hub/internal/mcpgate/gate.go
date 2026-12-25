package mcpgate

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/storage"
)

type Gate struct {
	store     *storage.Store
	upstreams map[string]config.MCPUpstream
	client    *http.Client
}

func New(store *storage.Store, upstreams []config.MCPUpstream, client *http.Client) *Gate {
	if client == nil {
		client = &http.Client{Timeout: 30 * time.Second}
	}
	m := make(map[string]config.MCPUpstream, len(upstreams))
	for _, u := range upstreams {
		m[u.ID] = u
	}
	return &Gate{store: store, upstreams: m, client: client}
}

// SeedDefaultCatalog registers baseline tool definitions for configured upstreams
// so phones can discover enabled tools even before the first live upstream poll.
func (g *Gate) SeedDefaultCatalog(ctx context.Context) error {
	zeroVec := make([]byte, 512*4)
	return g.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		for _, u := range g.upstreams {
			enabled := 0
			if u.Enabled {
				enabled = 1
			}
			delivery := u.DefaultDelivery
			if delivery == "" {
				delivery = "nas_queueable"
			}
			switch u.ID {
			case "agy":
				_, err := tx.ExecContext(ctx, `
					INSERT INTO mcp_tools_catalog(tool_name, server_id, delivery_mode, description, input_schema_json, embedding_f32, enabled)
					VALUES ('agy.dispatch_coding_task', 'agy', ?, 'Dispatch a coding task to NAS agy agent', '{"type":"object","properties":{"repo":{"type":"string"},"prompt":{"type":"string"}},"required":["prompt"]}', ?, ?)
					ON CONFLICT(tool_name) DO UPDATE SET enabled = excluded.enabled, delivery_mode = excluded.delivery_mode`,
					delivery, zeroVec, enabled)
				if err != nil {
					return err
				}
			case "baby_album":
				_, err := tx.ExecContext(ctx, `
					INSERT INTO mcp_tools_catalog(tool_name, server_id, delivery_mode, description, input_schema_json, embedding_f32, enabled)
					VALUES ('baby_album.record_milestone', 'baby_album', ?, 'Record a baby milestone or photo note', '{"type":"object","properties":{"note":{"type":"string"}},"required":["note"]}', ?, ?)
					ON CONFLICT(tool_name) DO UPDATE SET enabled = excluded.enabled, delivery_mode = excluded.delivery_mode`,
					delivery, zeroVec, enabled)
				if err != nil {
					return err
				}
			}
		}
		return nil
	})
}

func (g *Gate) SetUpstreamEnabled(ctx context.Context, serverID string, enabled bool) error {
	u, ok := g.upstreams[serverID]
	if ok {
		u.Enabled = enabled
		g.upstreams[serverID] = u
	}
	flag := 0
	if enabled {
		flag = 1
	}
	return g.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, `UPDATE mcp_tools_catalog SET enabled = ? WHERE server_id = ?`, flag, serverID)
		return err
	})
}

// DispatchQueued sends queued mcp_outbox jobs to their enabled upstream MCP endpoint.
func (g *Gate) DispatchQueued(ctx context.Context) (dispatched int, err error) {
	rows, err := g.store.DB.QueryContext(ctx, `
		SELECT o.job_id, o.tool_name, o.args_json, c.server_id
		FROM mcp_outbox o
		JOIN mcp_tools_catalog c ON c.tool_name = o.tool_name
		WHERE o.state = 'queued' AND c.enabled = 1
		ORDER BY o.created_at_ms ASC`)
	if err != nil {
		return 0, err
	}
	type pending struct {
		jobID, toolName, argsJSON, serverID string
	}
	var list []pending
	for rows.Next() {
		var p pending
		if err := rows.Scan(&p.jobID, &p.toolName, &p.argsJSON, &p.serverID); err != nil {
			rows.Close()
			return 0, err
		}
		list = append(list, p)
	}
	rows.Close()

	for _, p := range list {
		u, ok := g.upstreams[p.serverID]
		// DB query already enforces c.enabled = 1 so `familyctl mcp enable` takes effect live without restart.
		if !ok || u.Endpoint == "" {
			continue
		}
		state, summary := g.invokeUpstream(ctx, u.Endpoint, u.Token, p.toolName, p.argsJSON)
		nowMs := time.Now().UnixMilli()
		if err := g.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
			_, err := tx.ExecContext(ctx, `
				UPDATE mcp_outbox SET state = ?, result_summary = ?, updated_at_ms = ? WHERE job_id = ?`,
				state, summary, nowMs, p.jobID)
			return err
		}); err != nil {
			return dispatched, err
		}
		dispatched++
	}
	return dispatched, nil
}

func (g *Gate) invokeUpstream(ctx context.Context, endpoint, token, toolName, argsJSON string) (state, summary string) {
	body, _ := json.Marshal(map[string]any{
		"tool": toolName,
		"args": json.RawMessage(argsJSON),
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(endpoint, "/")+"/invoke", bytes.NewReader(body))
	if err != nil {
		return "failed", err.Error()
	}
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := g.client.Do(req)
	if err != nil {
		return "failed", err.Error()
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		var res struct {
			State   string `json:"state"`
			Summary string `json:"summary"`
		}
		if json.Unmarshal(raw, &res) == nil && res.State != "" {
			return res.State, res.Summary
		}
		return "done", string(raw)
	}
	return "failed", fmt.Sprintf("http %d: %s", resp.StatusCode, string(raw))
}
