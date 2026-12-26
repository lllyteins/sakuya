package mcpgate

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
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

func defaultClientTimeout() time.Duration {
	waitMs := 20_000
	if raw := strings.TrimSpace(os.Getenv("DSH_AGENT_HOST_MCP_WAIT_MS")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			waitMs = n
		}
	}
	if waitMs > 300_000 {
		waitMs = 300_000
	}
	// The upstream holds POST /invoke for up to waitMs; allow setup/serialization overhead.
	return time.Duration(waitMs)*time.Millisecond + 10*time.Second
}

func New(store *storage.Store, upstreams []config.MCPUpstream, client *http.Client) *Gate {
	if client == nil {
		client = &http.Client{Timeout: defaultClientTimeout()}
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
		if _, err := tx.ExecContext(ctx, `UPDATE mcp_tools_catalog SET enabled = ? WHERE server_id = ?`, flag, serverID); err != nil {
			return err
		}
		_, err := g.store.BumpKBRevisionTx(ctx, tx)
		return err
	})
}

type upstreamResult struct {
	state      string
	summary    string
	sessionKey string
}

// DispatchQueued sends queued mcp_outbox jobs to their enabled upstream MCP endpoint
// and polls running jobs (which carry a session_key) until they reach a terminal state.
func (g *Gate) DispatchQueued(ctx context.Context) (dispatched int, err error) {
	rows, err := g.store.DB.QueryContext(ctx, `
		SELECT o.job_id, o.tool_name, o.args_json, c.server_id, o.session_key, o.state
		FROM mcp_outbox o
		JOIN mcp_tools_catalog c ON c.tool_name = o.tool_name
		WHERE c.enabled = 1
		  AND (o.state = 'queued' OR (o.state = 'running' AND o.session_key IS NOT NULL AND o.session_key <> ''))
		ORDER BY o.created_at_ms ASC`)
	if err != nil {
		return 0, err
	}
	type pending struct {
		jobID, toolName, argsJSON, serverID, sessionKey, state string
	}
	var list []pending
	for rows.Next() {
		var p pending
		if err := rows.Scan(&p.jobID, &p.toolName, &p.argsJSON, &p.serverID, &p.sessionKey, &p.state); err != nil {
			rows.Close()
			return 0, err
		}
		list = append(list, p)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 0, err
	}

	var firstErr error
	for _, p := range list {
		u, ok := g.upstreams[p.serverID]
		// DB query already enforces c.enabled = 1 so `familyctl mcp enable` takes effect live without restart.
		if !ok || u.Endpoint == "" {
			continue
		}
		var result upstreamResult
		if p.state == "running" {
			result, err = g.pollUpstream(ctx, u.Endpoint, u.Token, p.sessionKey)
			if err != nil {
				if firstErr == nil {
					firstErr = err
				}
				continue
			}
		} else {
			result = g.invokeUpstream(ctx, u.Endpoint, u.Token, p.toolName, p.argsJSON)
			if result.state == "running" && result.sessionKey == "" {
				result.state = "failed"
				result.summary = "upstream returned running without session_key"
			}
			if result.sessionKey == "" {
				result.sessionKey = p.sessionKey
			}
		}
		nowMs := time.Now().UnixMilli()
		if err := g.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
			_, err := tx.ExecContext(ctx, `
				UPDATE mcp_outbox SET state = ?, result_summary = ?, session_key = ?, updated_at_ms = ? WHERE job_id = ?`,
				result.state, result.summary, result.sessionKey, nowMs, p.jobID)
			return err
		}); err != nil {
			return dispatched, err
		}
		dispatched++
	}
	return dispatched, firstErr
}

const maxUpstreamRespBytes = 1 << 20

func (g *Gate) invokeUpstream(ctx context.Context, endpoint, token, toolName, argsJSON string) upstreamResult {
	rawArgs := strings.TrimSpace(argsJSON)
	if rawArgs == "" || !json.Valid([]byte(rawArgs)) {
		rawArgs = "{}"
	}
	body, _ := json.Marshal(map[string]any{
		"tool": toolName,
		"args": json.RawMessage(rawArgs),
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(endpoint, "/")+"/invoke", bytes.NewReader(body))
	if err != nil {
		return upstreamResult{state: "failed", summary: err.Error()}
	}
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := g.client.Do(req)
	if err != nil {
		return upstreamResult{state: "failed", summary: err.Error()}
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, maxUpstreamRespBytes))
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		var res struct {
			State           string `json:"state"`
			Summary         string `json:"summary"`
			SessionKey      string `json:"sessionKey"`
			SessionKeySnake string `json:"session_key"`
		}
		if json.Unmarshal(raw, &res) == nil && res.State != "" {
			key := res.SessionKey
			if key == "" {
				key = res.SessionKeySnake
			}
			return upstreamResult{state: res.State, summary: res.Summary, sessionKey: key}
		}
		return upstreamResult{state: "done", summary: string(raw)}
	}
	return upstreamResult{state: "failed", summary: fmt.Sprintf("http %d: %s", resp.StatusCode, string(raw))}
}

func (g *Gate) pollUpstream(ctx context.Context, endpoint, token, sessionKey string) (upstreamResult, error) {
	reqURL := strings.TrimRight(endpoint, "/") + "/jobs/" + url.PathEscape(sessionKey)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL, nil)
	if err != nil {
		return upstreamResult{}, err
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := g.client.Do(req)
	if err != nil {
		return upstreamResult{}, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, maxUpstreamRespBytes))
	if resp.StatusCode == http.StatusNotFound {
		return upstreamResult{
			state:      "failed",
			summary:    "upstream job not found: " + strings.TrimSpace(string(raw)),
			sessionKey: sessionKey,
		}, nil
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return upstreamResult{}, fmt.Errorf("poll job http %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var res struct {
		State           string `json:"state"`
		Summary         string `json:"summary"`
		SessionKey      string `json:"sessionKey"`
		SessionKeySnake string `json:"session_key"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return upstreamResult{}, fmt.Errorf("poll job decode: %w", err)
	}
	state := res.State
	if state == "" {
		state = "running"
	}
	key := res.SessionKey
	if key == "" {
		key = res.SessionKeySnake
	}
	if key == "" {
		key = sessionKey
	}
	return upstreamResult{state: state, summary: res.Summary, sessionKey: key}, nil
}
