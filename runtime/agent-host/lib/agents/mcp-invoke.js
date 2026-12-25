// NAS MCP gateway -> real agent sessions. A queued phone job arrives as
// POST /mcp/:backend/invoke {tool, args}; this starts/resumes a session on the
// local AgentHub, submits the prompt and reports the real turn outcome instead
// of echoing a fabricated "done".
import { randomUUID } from 'node:crypto';
import { mkdir } from 'node:fs/promises';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';

const SAFE_REPO = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;

/** Map a NAS upstream id (`agy`) to the hub backend id (`acp:agy`). */
export function normalizeMcpBackend(backend) {
  const raw = typeof backend === 'string' ? backend.trim() : '';
  if (!raw) return '';
  if (raw === 'claude' || raw === 'codex' || raw.startsWith('acp:')) return raw;
  return `acp:${raw}`;
}

function expandHome(path) {
  if (path === '~') return homedir();
  if (path.startsWith('~/')) return join(homedir(), path.slice(2));
  return path;
}

/** Resolve the agent working directory from args.cwd or args.repo. */
export async function resolveMcpCwd(args = {}, { workspaceRoot = process.env.DSH_AGENT_HOST_WORKSPACE_ROOT || join(homedir(), 'dsh-go-work') } = {}) {
  if (typeof args.cwd === 'string' && args.cwd.trim()) {
    const cwd = expandHome(args.cwd.trim());
    if (!isAbsolute(cwd)) throw new Error('cwd must be an absolute path');
    await mkdir(cwd, { recursive: true });
    return cwd;
  }
  const root = expandHome(workspaceRoot);
  const repo = typeof args.repo === 'string' ? args.repo.trim() : '';
  if (repo && !SAFE_REPO.test(repo)) throw new Error('repo must be a safe directory name');
  const cwd = repo ? join(root, repo) : root;
  await mkdir(cwd, { recursive: true });
  return cwd;
}

/** The user prompt sent to the agent (args.prompt, else the JSON arguments). */
export function mcpPrompt(tool, args = {}) {
  if (typeof args.prompt === 'string' && args.prompt.trim()) return args.prompt.trim();
  const encoded = JSON.stringify(args);
  return encoded && encoded !== '{}' ? encoded : `Run ${tool}`;
}

function eventText(event) {
  if (event?.type !== 'assistant.message') return '';
  const blocks = Array.isArray(event.blocks) ? event.blocks : [];
  const text = blocks
    .filter(block => block?.type === 'text' && typeof block.text === 'string')
    .map(block => block.text)
    .join('');
  return text || (typeof event.text === 'string' ? event.text : '');
}

function describeDecision(event) {
  const request = event.request ?? {};
  const what = request.title ?? request.description ?? request.question ?? request.tool ?? request.name ?? event.question ?? '';
  const kind = String(event.type ?? 'decision.request').replace('.request', '');
  return `Agent needs a decision (${kind})${what ? `: ${String(what).slice(0, 200)}` : ''}`;
}

/**
 * Start a session for [backend] on [hub], submit [tool]/[args] as one turn and
 * wait up to [waitMs] for a terminal event. Returns:
 *   { state: 'done' | 'need_decision' | 'running' | 'failed', summary, sessionKey, backend, backendId }
 */
export async function invokeMcpTool({ hub, backend, tool, args = {}, waitMs = 20_000, locale = 'zh', logger } = {}) {
  const rawBackend = typeof backend === 'string' ? backend.trim() : '';
  const backendId = normalizeMcpBackend(rawBackend);
  const fail = summary => ({ state: 'failed', backend: rawBackend, backendId, summary });
  if (!backendId) return fail('backend is required');
  if (!hub || typeof hub.start !== 'function' || typeof hub.attach !== 'function' || typeof hub.submit !== 'function') {
    return fail('agent hub is unavailable');
  }
  let cwd;
  try {
    cwd = await resolveMcpCwd(args);
  } catch (error) {
    return fail(`invalid target: ${error?.message ?? error}`);
  }
  let sessionKey;
  try {
    sessionKey = await hub.start({
      backendId,
      target: { kind: 'create', cwd },
      locale,
    });
  } catch (error) {
    return fail(String(error?.message ?? error));
  }
  if (typeof sessionKey !== 'string' || !sessionKey) return fail('agent hub returned no session key');

  const prompt = mcpPrompt(tool, args);
  const clientMessageId = `mcp-${tool}-${randomUUID()}`;
  const assistantMessages = [];
  let armed = false;
  let timer;

  const outcome = await new Promise(resolve => {
    let settled = false;
    let detach = () => {};
    const finish = value => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      try { detach(); } catch { /* listener already gone */ }
      resolve(value);
    };

    try {
      const attachment = hub.attach(sessionKey, message => {
        if (!message || typeof message !== 'object' || settled) return;
        if (message.op === 'closed') {
          finish(fail(`agent session closed: ${message.reason ?? 'closed'}`));
          return;
        }
        if (message.op !== 'events') return;
        const events = Array.isArray(message.events) ? message.events : [];
        for (const event of events) {
          if (!armed) continue;
          if (event?.type === 'permission.request' || event?.type === 'question.request') {
            finish({
              state: 'need_decision',
              backend: rawBackend,
              backendId,
              summary: describeDecision(event),
              pendingEvent: event.type,
            });
            return;
          }
          if (event?.type === 'assistant.message' && event.parentCallId === undefined) {
            const text = eventText(event).trim();
            if (text) assistantMessages.push(text);
            continue;
          }
          if (event?.type === 'turn.end' && event.parentCallId === undefined) {
            const kind = event.reason?.kind;
            const completed = kind === undefined || kind === 'completed';
            const summary = assistantMessages.join('\n').trim()
              || (completed ? `Agent ${tool} completed on ${rawBackend}` : `Agent ${tool} ended (${kind ?? 'unknown'})`);
            finish({
              state: completed ? 'done' : 'failed',
              backend: rawBackend,
              backendId,
              summary,
              reason: kind,
            });
            return;
          }
        }
      });
      detach = () => attachment?.detach?.();
    } catch (error) {
      finish(fail(String(error?.message ?? error)));
      return;
    }

    timer = setTimeout(() => {
      const partial = assistantMessages.join('\n').trim();
      finish({
        state: 'running',
        backend: rawBackend,
        backendId,
        summary: partial || `Agent ${tool} is still running on ${rawBackend}`,
      });
    }, Math.max(1, waitMs));

    armed = true;
    Promise.resolve()
      .then(() => hub.submit(sessionKey, { text: prompt, clientMessageId }, 'turn'))
      .then(receipt => {
        if (receipt && receipt.accepted === false) {
          finish(fail(`agent refused input: ${receipt.reason ?? 'refused'}`));
        }
      }, error => {
        finish(fail(String(error?.message ?? error)));
      });
  });

  if (outcome.state === 'failed' && logger?.warn) {
    logger.warn(`mcp invoke ${tool} on ${backendId} failed: ${outcome.summary}`);
  }
  return { ...outcome, sessionKey, promptLength: prompt.length };
}
