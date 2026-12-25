import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { startAgentHost } from '../lib/server.js';

test('POST /mcp/agy/invoke enforces DSH_AGENT_HOST_MCP_TOKEN and dispatches tool payload', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agent-host-mcp-'));
  const host = await startAgentHost({
    host: '127.0.0.1',
    port: 0,
    dataRoot: dir,
    mcpToken: 'mcp-secret-token',
  });
  const base = new URL(host.url).origin;
  try {
    // Unauthorized -> 401
    const unauth = await fetch(`${base}/mcp/agy/invoke`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ tool: 'agy.dispatch_coding_task', args: { prompt: 'fix tests' } }),
    });
    assert.equal(unauth.status, 401);

    // Valid MCP Bearer token -> 200 done
    const ok = await fetch(`${base}/mcp/agy/invoke`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        authorization: 'Bearer mcp-secret-token',
      },
      body: JSON.stringify({ tool: 'agy.dispatch_coding_task', args: { prompt: 'fix tests' } }),
    });
    assert.equal(ok.status, 200);
    const body = await ok.json();
    assert.equal(body.state, 'done');
    assert.equal(body.backend, 'agy');
    assert.equal(body.tool, 'agy.dispatch_coding_task');
    assert.match(body.summary, /fix tests/);

    // Missing tool -> 400
    const bad = await fetch(`${base}/mcp/agy/invoke`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        authorization: 'Bearer mcp-secret-token',
      },
      body: JSON.stringify({ args: {} }),
    });
    assert.equal(bad.status, 400);
  } finally {
    await host.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
