package mcpgate

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

func openGateStore(t *testing.T) *storage.Store {
	t.Helper()
	store, err := storage.Open(filepath.Join(t.TempDir(), "hub.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store
}

func TestDispatchQueuedPersistsSessionKeyAndPollsRunningJob(t *testing.T) {
	var invokeCount, pollCount atomic.Int32
	var mu sync.Mutex
	var gotAuth, gotPollReqURI string
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		if r.Method == http.MethodPost {
			gotAuth = r.Header.Get("Authorization")
		}
		if r.Method == http.MethodGet {
			gotPollReqURI = r.RequestURI
		}
		mu.Unlock()
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/mcp/agy/invoke":
			invokeCount.Add(1)
			_, _ = io.WriteString(w, `{"state":"running","summary":"working","sessionKey":"acp:agy/sess/1"}`)
		case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/mcp/agy/jobs/"):
			pollCount.Add(1)
			if r.URL.Path != "/mcp/agy/jobs/acp:agy/sess/1" {
				http.Error(w, "bad job key", http.StatusNotFound)
				return
			}
			_, _ = io.WriteString(w, `{"state":"done","summary":"fixed tests","sessionKey":"acp:agy/sess/1"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()

	store := openGateStore(t)
	gate := New(store, []config.MCPUpstream{{
		ID:              "agy",
		Endpoint:        upstream.URL + "/mcp/agy",
		Token:           "mcp-secret",
		DefaultDelivery: "nas_queueable",
		Enabled:         true,
	}}, nil)
	ctx := context.Background()
	if err := gate.SeedDefaultCatalog(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := store.DB.ExecContext(ctx, `
		INSERT INTO mcp_outbox(job_id, tool_name, args_json, state, created_at_ms, updated_at_ms)
		VALUES ('job-1', 'agy.dispatch_coding_task', '{"prompt":"fix tests"}', 'queued', 1, 1)`); err != nil {
		t.Fatal(err)
	}

	dispatched, err := gate.DispatchQueued(ctx)
	if err != nil || dispatched != 1 {
		t.Fatalf("first dispatch: dispatched=%d err=%v", dispatched, err)
	}
	var state, summary, sessionKey string
	if err := store.DB.QueryRowContext(ctx, `
		SELECT state, COALESCE(result_summary, ''), session_key FROM mcp_outbox WHERE job_id = 'job-1'`).
		Scan(&state, &summary, &sessionKey); err != nil {
		t.Fatal(err)
	}
	if state != "running" || summary != "working" || sessionKey != "acp:agy/sess/1" {
		t.Fatalf("after invoke: state=%q summary=%q session_key=%q", state, summary, sessionKey)
	}
	if invokeCount.Load() != 1 {
		t.Fatalf("invoke count=%d", invokeCount.Load())
	}
	mu.Lock()
	auth := gotAuth
	mu.Unlock()
	if auth != "Bearer mcp-secret" {
		t.Fatalf("invoke auth=%q", auth)
	}

	dispatched, err = gate.DispatchQueued(ctx)
	if err != nil || dispatched != 1 {
		t.Fatalf("poll dispatch: dispatched=%d err=%v", dispatched, err)
	}
	if err := store.DB.QueryRowContext(ctx, `
		SELECT state, COALESCE(result_summary, ''), session_key FROM mcp_outbox WHERE job_id = 'job-1'`).
		Scan(&state, &summary, &sessionKey); err != nil {
		t.Fatal(err)
	}
	if state != "done" || summary != "fixed tests" || sessionKey != "acp:agy/sess/1" {
		t.Fatalf("after poll: state=%q summary=%q session_key=%q", state, summary, sessionKey)
	}
	if invokeCount.Load() != 1 || pollCount.Load() != 1 {
		t.Fatalf("counts: invoke=%d poll=%d", invokeCount.Load(), pollCount.Load())
	}
	mu.Lock()
	reqURI := gotPollReqURI
	mu.Unlock()
	if !strings.Contains(reqURI, "%2F") && !strings.Contains(reqURI, "%2f") {
		t.Fatalf("session key slash must be URL-escaped in job request URI, got %q", reqURI)
	}

	// Terminal job must not be dispatched or polled again.
	dispatched, err = gate.DispatchQueued(ctx)
	if err != nil || dispatched != 0 || pollCount.Load() != 1 {
		t.Fatalf("terminal job re-dispatched: dispatched=%d poll=%d err=%v", dispatched, pollCount.Load(), err)
	}
}

func TestDispatchQueuedMarksRunningWithoutSessionKeyFailed(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"state":"running","summary":"working"}`)
	}))
	defer upstream.Close()

	store := openGateStore(t)
	gate := New(store, []config.MCPUpstream{{
		ID: "agy", Endpoint: upstream.URL + "/mcp/agy", Enabled: true,
	}}, nil)
	ctx := context.Background()
	if err := gate.SeedDefaultCatalog(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := store.DB.ExecContext(ctx, `
		INSERT INTO mcp_outbox(job_id, tool_name, args_json, state, created_at_ms, updated_at_ms)
		VALUES ('job-no-key', 'agy.dispatch_coding_task', '{}', 'queued', 1, 1)`); err != nil {
		t.Fatal(err)
	}
	if _, err := gate.DispatchQueued(ctx); err != nil {
		t.Fatal(err)
	}
	var state, summary string
	if err := store.DB.QueryRowContext(ctx, `
		SELECT state, COALESCE(result_summary, '') FROM mcp_outbox WHERE job_id = 'job-no-key'`).
		Scan(&state, &summary); err != nil {
		t.Fatal(err)
	}
	if state != "failed" || !strings.Contains(summary, "without session_key") {
		t.Fatalf("state=%q summary=%q", state, summary)
	}
}

func TestNewClientTimeoutTracksMcpWaitEnv(t *testing.T) {
	t.Setenv("DSH_AGENT_HOST_MCP_WAIT_MS", "60000")
	gate := New(nil, nil, nil)
	if want := 70 * time.Second; gate.client.Timeout != want {
		t.Fatalf("client timeout = %v, want %v", gate.client.Timeout, want)
	}
}

func TestSetUpstreamEnabledBumpsKBRevisionForHandshake(t *testing.T) {
	store := openGateStore(t)
	gate := New(store, []config.MCPUpstream{{
		ID: "agy", Endpoint: "http://127.0.0.1:1/mcp/agy", Enabled: true,
	}}, nil)
	ctx := context.Background()
	if err := gate.SeedDefaultCatalog(ctx); err != nil {
		t.Fatal(err)
	}
	feed := syncfeed.NewService(store)
	before, err := feed.Handshake(ctx, syncfeed.HandshakeRequest{DeviceID: "dev_husband"})
	if err != nil {
		t.Fatal(err)
	}
	if err := gate.SetUpstreamEnabled(ctx, "agy", false); err != nil {
		t.Fatal(err)
	}
	after, err := feed.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:   "dev_husband",
		KBRevision: before.KBRevision,
	})
	if err != nil {
		t.Fatal(err)
	}
	if after.KBRevision <= before.KBRevision || !after.NeedsPull {
		t.Fatalf("after toggle: before_rev=%d after_rev=%d needs_pull=%v",
			before.KBRevision, after.KBRevision, after.NeedsPull)
	}
	var enabled int
	if err := store.DB.QueryRowContext(ctx,
		`SELECT enabled FROM mcp_tools_catalog WHERE server_id = 'agy'`).Scan(&enabled); err != nil {
		t.Fatal(err)
	}
	if enabled != 0 {
		t.Fatalf("enabled=%d, want 0", enabled)
	}
}
