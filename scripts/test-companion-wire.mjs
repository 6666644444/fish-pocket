import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtemp, readFile, rm, realpath, writeFile, readdir } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { setTimeout as pause } from 'node:timers/promises';
const repo = await realpath(process.argv[2] ?? '.');
// Dot's loopback provider exercises the real worker. Never inherit model credentials or user storage.
const data = await realpath(await mkdtemp(join(tmpdir(), 'firefly-wire-')));
let processBook = [];
let received = [];
let cancelled = 0;
// DSH appends extra user-role context after the original utterance. A separate
// title request quotes it inside a longer instruction and must not stall.
function isTurn(messages, label) {
  return messages?.some((m) => m.role === 'user' && m.content === label);
}
const mock = createServer(async (req, res) => {
  // Stream boundaries may split a Chinese code point in a tool description.
  req.setEncoding('utf8');
  let raw = '';
  for await (const chunk of req) raw += chunk;
  const body = JSON.parse(raw || '{}');
  const tools = (body.tools ?? [])
    .map((t) => t.function?.name ?? t.name)
    .filter(Boolean)
    .sort();
  if (process.env.FIREFLY_VERBOSE)
    console.log(
      'request',
      Date.now(),
      req.url,
      tools.length,
      body.messages?.map((m) => [m.role, JSON.stringify(m.content ?? '').length]),
      body.max_tokens,
    );
  received.push({
    at: Date.now(),
    schema: body.tools?.map((t) => t.function ?? t).sort((a, b) => a.name.localeCompare(b.name)),
    route: req.url,
    tools,
    duplicates: tools.filter((x, i) => i > 0 && tools[i - 1] === x),
    messages: body.messages,
  });
  const sse = (choice) =>
    'data: ' +
    JSON.stringify({
      id: 'fixture',
      object: 'chat.completion.chunk',
      created: 1,
      model: 'fixture-model',
      choices: [{ index: 0, ...choice }],
    }) +
    '\n\n';
  res.writeHead(200, { 'content-type': 'text/event-stream' });
  if (isTurn(body.messages, 'audit-abort-sentinel')) {
    res.write(sse({ delta: { role: 'assistant', content: 'partial' }, finish_reason: null }));
    res.on('close', () => cancelled++);
    return;
  }
  const isToolTrial = isTurn(body.messages, 'audit-tool-result');
  if (isToolTrial && !body.messages.some((x) => x.role === 'tool')) {
    res.end(
      sse({
        delta: {
          role: 'assistant',
          tool_calls: [
            {
              index: 0,
              id: 'fixture_call',
              type: 'function',
              function: { name: 'working_directory', arguments: '{}' },
            },
          ],
        },
        finish_reason: null,
      }) +
        sse({ delta: {}, finish_reason: 'tool_calls' }) +
        'data: [DONE]\n\n',
    );
    return;
  }
  res.end(
    sse({ delta: { role: 'assistant', content: 'Fixture reply.' }, finish_reason: null }) +
      sse({ delta: {}, finish_reason: 'stop' }) +
      'data: [DONE]\n\n',
  );
});
await new Promise((resolve) => mock.listen(0, '127.0.0.1', resolve));
const noBind = process.env.FIREFLY_NO_BIND === '1';
const noBundle = process.env.FIREFLY_NO_BUNDLE === '1';
const config = {
  api: 'openai-completions',
  baseURL: 'http://127.0.0.1:' + mock.address().port + '/v1',
  apiKeyEnv: 'FIREFLY_LOCAL_KEY',
  models: [{ id: 'fixture-model', name: 'Loopback fixture' }],
};
async function eventually(fn, ms = 12000) {
  const until = Date.now() + ms;
  let last;
  while (Date.now() < until) {
    try {
      const x = await fn();
      if (x) return x;
    } catch (e) {
      last = e;
    }
    await pause(150);
  }
  throw new Error('Timed out: ' + (last?.message ?? 'no result'));
}
let base, cookie, child;
async function snapshot(label) {
  if (process.platform !== 'linux') return;
  const p = '/proc/' + child.pid;
  const status = await readFile(p + '/status', 'utf8');
  console.log(
    JSON.stringify({
      label,
      fd: (await readdir(p + '/fd')).length,
      rssKiB: Number(status.match(/^VmRSS:\s+(\d+)/m)?.[1] ?? 0),
      threads: Number(status.match(/^Threads:\s+(\d+)/m)?.[1] ?? 0),
    }),
  );
}
async function start() {
  const port = process.env.FIREFLY_TEST_ENGINE_PORT ?? '23686';
  child = spawn(process.execPath, [join(repo, 'engine/main.mjs')], {
    env: {
      PATH: process.env.PATH,
      HOME: data,
      USERPROFILE: data,
      DSH_FISH_HOME: join(data, '.dsh-fish'),
      LANG: 'C.UTF-8',
      DSH_IOS_DATA: data,
      DSH_IOS_PORT: port,
      DSH_TELEMETRY_DISABLED: '1',
      DSH_IOS_DEBUG: '1',
      FIREFLY_LOCAL_KEY: 'local-test-only',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  processBook.push(child);
  for (const s of [child.stdout, child.stderr])
    s.on('data', (b) => {
      if (process.env.FIREFLY_VERBOSE) process.stderr.write(b);
    });
  const url = await eventually(async () => await readFile(join(data, 'web-url'), 'utf8'), 25000);
  base = new URL(url).origin;
  const auth = await fetch(url, { redirect: 'manual', signal: AbortSignal.timeout(4000) });
  assert.equal(auth.status, 303);
  cookie = auth.headers.get('set-cookie').split(';')[0];
  return child;
}
async function restart() {
  const id = randomUUID(),
    file = join(data, 'recovery-request.json');
  await writeFile(file, JSON.stringify({ id, action: 'restart' }), { mode: 0o600 });
  await eventually(async () => {
    const st = JSON.parse(await readFile(join(data, 'recovery-state.json'), 'utf8'));
    const url = await readFile(join(data, 'web-url'), 'utf8');
    if (st.state !== 'running' || st.action?.id !== id) return false;
    const auth = await fetch(url, { redirect: 'manual', signal: AbortSignal.timeout(4000) });
    if (auth.status !== 303) return false;
    cookie = auth.headers.get('set-cookie').split(';')[0];
    base = new URL(url).origin;
    return true;
  }, 25000);
}
async function http(route, body) {
  const resp = await fetch(base + route, {
    method: 'POST',
    headers: { cookie, 'content-type': 'application/json', origin: base },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(8000),
  });
  try {
    return await resp.json();
  } catch {
    throw Error(route + ': HTTP ' + resp.status);
  }
}
async function call(method, args = {}) {
  const r = await http('/api/' + method, {
    type: 'client-request',
    rpcId: randomUUID(),
    method,
    payload: { args },
  });
  if (!r.result?.ok) throw Error(method + ' ' + JSON.stringify(r.result?.error ?? r.error ?? r));
  return r.result.value;
}
async function bot(endpoint, payload = {}) {
  const r = await http('/api/bot', { endpoint, payload });
  if (!r.ok) throw Error(endpoint + ' ' + JSON.stringify(r.error ?? r));
  return r.value;
}
async function learning(name, payload = {}) {
  const r = await http('/api/learning/' + name, payload);
  if (!r.ok) throw Error(name + ' ' + JSON.stringify(r.error ?? r));
  return r.result;
}
async function select(sessionId) {
  return call('session/selectModel', { request: { sessionId, provider: 'audit-local', model: 'fixture-model' } });
}
async function prompt(sessionId, label) {
  await select(sessionId);
  await call('session/prompt', {
    request: {
      requestId: randomUUID(),
      sessionId,
      mode: 'queue',
      content: [{ type: 'text', text: label }],
      clientTimeZone: 'UTC',
    },
  });
  const x = await eventually(() =>
    received.find((x) => isTurn(x.messages, label)),
  ).catch(async (e) => {
    console.error(
      'captures',
      received.map((z) => ({ route: z.route, count: z.tools.length })),
    );
    throw e;
  });
  const { route, tools, duplicates } = x;
  assert.ok(tools.length, 'provider request has no tools');
  assert.deepEqual(duplicates, []);
  const checks = (x.messages ?? []).filter((m) => m.role === 'system' || m.role === 'developer');
  assert.ok(checks.length, 'missing system instructions');
  assert.equal(route, '/v1/chat/completions');
  const system = JSON.stringify(checks);
  console.log(
    JSON.stringify({
      label,
      route,
      at: x.at,
      count: tools.length,
      systemChars: system.length,
      standaloneIdentity: system.includes('眼下能碰到的就是这些'),
    }),
  );
  return x;
}
try {
  await start();
  const profile = JSON.parse(await readFile(join(data, 'dsh/profiles/web/package.json'), 'utf8'));
  assert.equal((profile.fireflyChatDefaults ?? []).length, noBundle ? 0 : 6);
  console.log(JSON.stringify({ bundle: profile.fireflyChatDefaults ?? [] }));
  await call('settings/mutate', {
    ns: 'llm-pi-ai',
    ops: [{ op: 'set', path: ['providers', 'audit-local'], value: config }],
  });
  const normal = await call('session/create', { request: { cwd: join(data, 'workspace') } });
  const ordinary = await prompt(normal.sessionId, 'audit-normal');
  await snapshot('proc-after-first-ordinary');
  const nextOrdinary = await prompt(normal.sessionId, 'audit-tool-result');
  const resultWire = await eventually(
    () => received.find((x) => x.messages?.some((m) => m.role === 'tool' && m.tool_call_id === 'fixture_call')),
    5000,
  ).catch(() => null);
  console.log(
    JSON.stringify({
      label: 'tool-result-returned',
      toolResultMatches: JSON.stringify(
        resultWire?.messages.find((m) => m.role === 'tool')?.content ?? '',
      ).includes('workspace'),
      callId: resultWire?.messages.find((m) => m.role === 'tool')?.tool_call_id,
    }),
  );
  assert.ok(
    resultWire?.messages.some(
      (m) =>
        m.role === 'tool' && m.tool_call_id === 'fixture_call' && JSON.stringify(m.content).includes('workspace'),
    ),
  );
  assert.deepEqual(ordinary.schema, nextOrdinary.schema, 'ordinary cold vs warm tool definitions');
  if (noBundle) {
    console.log('No companion bundle control completed.');
    process.exitCode = 0;
  } else {
    const fish = await eventually(async () => {
      const home = JSON.parse(await readFile(join(data, '.dsh-fish/home.json'), 'utf8'));
      return home.sessionId ? home : null;
    }, 25000);
    assert.notEqual(fish.sessionId, normal.sessionId);

    const firstFish = await prompt(fish.sessionId, 'audit-standalone-first');
    assert.ok(firstFish.tools.includes('her_recall') && !firstFish.tools.includes('workspace_document'));
    const standalone = await prompt(fish.sessionId, 'audit-standalone-stable');
    const a = await bot('create-bot', { name: 'Audit A', role: 'Fixture', model: 'audit-local/fixture-model' });
    assert.ok(a.id, JSON.stringify(a));
    a.sessionId ??= a.id;
    const botBefore = await prompt(a.sessionId, 'audit-bot-before');
    if (noBind) {
      const secondBot = await prompt(a.sessionId, 'audit-bot-control-repeat');
      assert.deepEqual(botBefore.schema, secondBot.schema);
      const after = await prompt(fish.sessionId, 'audit-standalone-no-bind-control');
      assert.deepEqual(firstFish.schema, after.schema);
      assert.deepEqual(standalone.schema, after.schema);
      console.log(
        JSON.stringify({
          noBindControl: true,
          standaloneRestored: JSON.stringify(standalone.tools) === JSON.stringify(after.tools),
        }),
      );
    } else {
      const result = await learning('companion.fishBind', {
        botId: a.id,
        sessionId: a.sessionId,
        botName: a.name,
      });
      console.log({ binding: result.runtimeState, reason: result.reason });
      assert.equal(result.bound, true);
      const bound = await prompt(a.sessionId, 'audit-bot-bound');
      await learning('companion.fishBind', {});
      await snapshot('proc-after-combination');
      assert.ok(ordinary.tools.includes('workspace_document'));
      assert.ok(!bound.tools.includes('workspace_document'));
      assert.ok(bound.tools.includes('show_view') && bound.tools.includes('deep_research'));
      assert.deepEqual(bound.tools, botBefore.tools);
      assert.ok(bound.tools.includes('her_recall') && bound.tools.includes('growth_commit'));
      assert.equal(result.liveLoaded, true);
      assert.equal(result.runtimeState, 'active');
      const unbound = await prompt(fish.sessionId, 'audit-standalone-after');
      assert.deepEqual(firstFish.schema, unbound.schema);
      assert.deepEqual(standalone.schema, unbound.schema);
      assert.ok(!unbound.tools.includes('list_connectors') && !unbound.tools.includes('show_view'));
      if (process.env.FIREFLY_STRESS === '1') {
        await learning('companion.fishBind', { botId: a.id, sessionId: a.sessionId, botName: a.name });
        for (let i = 0; i < 2; i++) {
          await restart();
          const state = await learning('companion.fishBinding');
          assert.equal(state.sessionId, a.sessionId);
          for (let j = 0; j < 5; j++) {
            const turn = await prompt(a.sessionId, 'audit-turn-' + i + '-' + j);
            assert.deepEqual(turn.schema, bound.schema, 'restart must preserve the full Bot tool definitions');
          }
          await snapshot('proc-after-restart-' + i);
        }
        const cancelledSession = await call('session/create', { request: { cwd: join(data, 'workspace') } });
        await prompt(cancelledSession.sessionId, 'audit-abort-sentinel');
        await call('session/cancel', { request: { sessionId: cancelledSession.sessionId } });
        await eventually(() => cancelled > 0, 5000);
        assert.equal(received.filter((x) => isTurn(x.messages, 'audit-abort-sentinel')).length, 1);
        console.log(JSON.stringify({ label: 'abort-closed-loopback-stream', cancelled }));
      }
      console.log(
        JSON.stringify({
          boundAdded: bound.tools.filter((n) => !botBefore.tools.includes(n)),
          boundRemoved: botBefore.tools.filter((n) => !bound.tools.includes(n)),
          standaloneRestored: JSON.stringify(standalone.tools) === JSON.stringify(unbound.tools),
        }),
      );
    }
  }
} finally {
  for (const child of processBook)
    if (child.exitCode === null) {
      child.kill('SIGTERM');
      await Promise.race([new Promise((r) => child.once('exit', r)), pause(2000)]);
      if (child.exitCode === null) child.kill('SIGKILL');
    }
  mock.closeAllConnections();
  mock.close();
  if (process.env.FIREFLY_KEEP_TEST_DATA) console.error(data);
  else await rm(data, { recursive: true, force: true, maxRetries: 5 });
}
