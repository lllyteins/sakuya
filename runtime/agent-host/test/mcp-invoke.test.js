import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { startAgentHost } from '../lib/server.js';
import { invokeMcpTool, McpJobStore } from '../lib/agents/mcp-invoke.js';

function fakeHub({ start, attach, submit } = {}) {
  const calls = { start: [], attach: [], submit: [], detached: 0 };
  return {
    calls,
    async start(options) {
      calls.start.push(options);
      if (start) return start(options);
      return 'acp:agy/session-1';
    },
    attach(key, listener) {
      calls.attach.push(key);
      if (attach) attach(key, listener, calls);
      return {
        key,
        detach() { calls.detached += 1; },
      };
    },
    async submit(key, input, placement) {
      calls.submit.push({ key, input, placement });
      if (submit) return submit(key, input, placement, calls);
      return { accepted: true };
    },
  };
}

test('POST /mcp/agy/invoke enforces DSH_AGENT_HOST_MCP_TOKEN and forwards to the dispatcher', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agent-host-mcp-'));
  const invocations = [];
  const host = await startAgentHost({
    host: '127.0.0.1',
    port: 0,
    dataRoot: dir,
    mcpToken: 'mcp-secret-token',
    mcpInvoke: async request => {
      invocations.push(request);
      return { state: 'done', backend: request.backend, summary: `Ran ${request.tool}` };
    },
  });
  const base = new URL(host.url).origin;
  try {
    const unauth = await fetch(`${base}/mcp/agy/invoke`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ tool: 'agy.dispatch_coding_task', args: { prompt: 'fix tests' } }),
    });
    assert.equal(unauth.status, 401);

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
    assert.match(body.summary, /Ran agy\.dispatch_coding_task/);
    assert.equal(invocations.length, 1);
    assert.equal(invocations[0].tool, 'agy.dispatch_coding_task');
    assert.deepEqual(invocations[0].args, { prompt: 'fix tests' });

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

test('invokeMcpTool starts a real hub session, submits the prompt and returns the real turn result', async () => {
  const cwd = mkdtempSync(join(tmpdir(), 'mcp-work-'));
  try {
    const hub = fakeHub({
      submit(key, input, placement, calls) {
        queueMicrotask(() => {
          const listener = calls.listener;
          listener({
            op: 'events',
            events: [
              { type: 'user.message', id: input.clientMessageId },
              { type: 'turn.start', turn: 1 },
              { type: 'assistant.message', blocks: [{ type: 'text', text: 'tests fixed' }] },
              { type: 'turn.end', turn: 1, reason: { kind: 'completed' } },
            ],
          });
        });
        return { accepted: true };
      },
      attach(_key, listener, calls) { calls.listener = listener; },
    });
    const result = await invokeMcpTool({
      hub,
      backend: 'agy',
      tool: 'agy.dispatch_coding_task',
      args: { prompt: 'fix tests', cwd },
      waitMs: 1000,
    });
    assert.equal(result.state, 'done');
    assert.equal(result.backendId, 'acp:agy');
    assert.equal(result.sessionKey, 'acp:agy/session-1');
    assert.equal(result.summary, 'tests fixed');
    assert.equal(hub.calls.start[0].backendId, 'acp:agy');
    assert.equal(hub.calls.start[0].target.kind, 'create');
    assert.equal(hub.calls.start[0].target.cwd, cwd);
    assert.equal(hub.calls.submit[0].input.text, 'fix tests');
    assert.equal(hub.calls.submit[0].placement, 'turn');
    assert.equal(hub.calls.detached, 1);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
});

test('invokeMcpTool reports need_decision and running instead of faking done', async () => {
  const cwd = mkdtempSync(join(tmpdir(), 'mcp-work-'));
  try {
    const decisionHub = fakeHub({
      submit(_key, _input, _placement, calls) {
        queueMicrotask(() => calls.listener({
          op: 'events',
          events: [{ type: 'permission.request', request: { title: 'Run shell command?' } }],
        }));
        return { accepted: true };
      },
      attach(_key, listener, calls) { calls.listener = listener; },
    });
    const decision = await invokeMcpTool({
      hub: decisionHub,
      backend: 'agy',
      tool: 'agy.dispatch_coding_task',
      args: { prompt: 'fix tests', cwd },
      waitMs: 1000,
    });
    assert.equal(decision.state, 'need_decision');
    assert.match(decision.summary, /Run shell command/);

    const jobs = new McpJobStore();
    const runningHub = fakeHub({
      attach(_key, listener, calls) { calls.listener = listener; },
    });
    const running = await invokeMcpTool({
      hub: runningHub,
      backend: 'agy',
      tool: 'agy.dispatch_coding_task',
      args: { prompt: 'long task', cwd },
      waitMs: 25,
      jobs,
    });
    assert.equal(running.state, 'running');
    assert.match(running.summary, /still running/);
    // The listener stays attached so a long turn can still be completed via polling.
    assert.equal(runningHub.calls.detached, 0);
    assert.equal(jobs.get(running.sessionKey).state, 'running');

    runningHub.calls.listener({
      op: 'events',
      events: [
        { type: 'assistant.message', blocks: [{ type: 'text', text: 'finished later' }] },
        { type: 'turn.end', turn: 1, reason: { kind: 'completed' } },
      ],
    });
    assert.equal(jobs.get(running.sessionKey).state, 'done');
    assert.equal(jobs.get(running.sessionKey).summary, 'finished later');
    assert.equal(runningHub.calls.detached, 1);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
});

test('POST /mcp/agy/invoke returns a running job and GET /mcp/agy/jobs/:sessionKey tracks it', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agent-host-mcp-jobs-'));
  const jobs = new McpJobStore();
  const sessionKey = 'acp:agy/session-1';
  const host = await startAgentHost({
    host: '127.0.0.1',
    port: 0,
    dataRoot: dir,
    mcpToken: 'mcp-secret-token',
    mcpJobs: jobs,
    mcpInvoke: async ({ backend, tool, jobs: jobStore }) => {
      jobStore.put(sessionKey, {
        sessionKey,
        backend,
        backendId: 'acp:agy',
        tool,
        state: 'running',
        summary: 'working',
        startedAt: Date.now(),
        updatedAt: Date.now(),
      });
      return { state: 'running', backend, backendId: 'acp:agy', summary: 'working', sessionKey };
    },
  });
  const base = new URL(host.url).origin;
  const jobUrl = `${base}/mcp/agy/jobs/${encodeURIComponent(sessionKey)}`;
  try {
    const unauth = await fetch(jobUrl);
    assert.equal(unauth.status, 401);

    const invoke = await fetch(`${base}/mcp/agy/invoke`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        authorization: 'Bearer mcp-secret-token',
      },
      body: JSON.stringify({ tool: 'agy.dispatch_coding_task', args: { prompt: 'long task' } }),
    });
    assert.equal(invoke.status, 200);
    const invoked = await invoke.json();
    assert.equal(invoked.state, 'running');
    assert.equal(invoked.sessionKey, sessionKey);

    const running = await fetch(jobUrl, { headers: { authorization: 'Bearer mcp-secret-token' } });
    assert.equal(running.status, 200);
    const runningBody = await running.json();
    assert.equal(runningBody.state, 'running');
    assert.equal(runningBody.summary, 'working');

    jobs.update(sessionKey, { state: 'done', summary: 'all done' });
    const done = await fetch(jobUrl, { headers: { authorization: 'Bearer mcp-secret-token' } });
    assert.equal(done.status, 200);
    const doneBody = await done.json();
    assert.equal(doneBody.state, 'done');
    assert.equal(doneBody.summary, 'all done');

    const wrongBackend = await fetch(
      `${base}/mcp/other/jobs/${encodeURIComponent(sessionKey)}`,
      { headers: { authorization: 'Bearer mcp-secret-token' } },
    );
    assert.equal(wrongBackend.status, 404);
  } finally {
    await host.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('invokeMcpTool reports failed when the backend cannot start or refuses input', async () => {
  const cwd = mkdtempSync(join(tmpdir(), 'mcp-work-'));
  try {
    const missing = fakeHub({ start() { throw new Error('unknown backend acp:agy'); } });
    const failedStart = await invokeMcpTool({
      hub: missing,
      backend: 'agy',
      tool: 'agy.dispatch_coding_task',
      args: { prompt: 'fix tests', cwd },
    });
    assert.equal(failedStart.state, 'failed');
    assert.match(failedStart.summary, /unknown backend/);

    const refusing = fakeHub({
      submit() { return { accepted: false, reason: 'busy' }; },
    });
    const refused = await invokeMcpTool({
      hub: refusing,
      backend: 'agy',
      tool: 'agy.dispatch_coding_task',
      args: { prompt: 'fix tests', cwd },
      waitMs: 1000,
    });
    assert.equal(refused.state, 'failed');
    assert.match(refused.summary, /refused input: busy/);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
});
