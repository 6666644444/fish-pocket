import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import FreehandContext from '../plugins/freehand-context/index.mjs';
import { teamFile } from '../runtime/bot-compatibility.mjs';
import { dispatchContextRequest, markContextDispatchAvailable } from '../runtime/freehand-context.mjs';
import { OBSERVATION_ROUTE } from '../runtime/freehand-observation.mjs';

test('local observation is opt-in, preserves model input, and discards revoked samples', async (t) => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-observation-'));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const previous = process.env.DSH_HOME;
  process.env.DSH_HOME = home;
  t.after(() => { if (previous === undefined) delete process.env.DSH_HOME; else process.env.DSH_HOME = previous; });
  const file = path.join(home, 'observation.json');
  fs.mkdirSync(path.dirname(teamFile(home)), { recursive: true });
  const writeTeam = (id) => fs.writeFileSync(teamFile(home), JSON.stringify({ bots: {
    [id]: { sessionId: 'synthetic-bot-chat' },
  } }));
  writeTeam('fish');
  const hooks = new Map();
  let route;
  const ctx = {
    connection: { fetch: { register: (value) => { route = value; } } },
    effect: (run) => run(),
    inject: (names, init) => {
      assert.deepEqual(names, ['connection']);
      init(ctx);
    },
    on: (name, handler) => hooks.set(name, handler),
    tools: { register: () => assert.fail('observation must not expose experimental tools') },
  };
  const mount = () => new FreehandContext(ctx, { enabled: false, nativeObservation: true, observationFile: file });
  markContextDispatchAvailable();
  mount();
  assert.equal(route.path, OBSERVATION_ROUTE);
  const visit = (params, id) => route.fetch(new Request(`http://firefly.invalid${OBSERVATION_ROUTE}${id ? `?session=${id}` : ''}`, params === undefined
    ? {} : { method: 'POST', body: JSON.stringify(params), headers: { 'content-type': 'application/json' } }));
  const toggle = async (enabled) => {
    const res = await visit({ enabled });
    assert.equal(res.status, 200);
    assert.equal((await res.json()).enabled, enabled);
  };
  const status = async () => (await visit()).json();
  assert.deepEqual(await status(), { ok: true, available: true, enabled: false, includeBots: false, latest: null });
  assert.equal((await route.fetch(new Request(`http://firefly.invalid${OBSERVATION_ROUTE}`, {
    method: 'POST', body: '{"enabled":true}',
  }))).status, 415);
  assert.equal((await visit({ enabled: 'yes' })).status, 400);
  assert.equal((await visit({ experimental: true })).status, 400);

  const session = { id: 'session-00000000-0000-4000-a000-000000000001', header: {}, surface: { contentGeneration: 0 } };
  const other = { ...session, id: 'session-00000000-0000-4000-a000-000000000002' };
  const bot = { ...session, id: 'synthetic-bot-chat' };
  const begin = (turn, chat = session, source = { kind: 'user' }) => {
    const signal = new AbortController().signal;
    hooks.get('agent/pre-step')({ agent: { session: chat }, messages: [{ role: 'user', source }],
      signal, step: 1, turn }, () => {});
    return signal;
  };
  const run = async (turn, signal, chat = session, tokens = 42) => {
    const request = { signal, provider: 'synthetic', model: 'synthetic', messages: [{ role: 'user', privateFixture: 'not exported' }] };
    for await (const _ of dispatchContextRequest(chat, request, async function* (sent) {
      assert.equal(sent, request);
      yield { type: 'usage', usage: { inputTokens: tokens, cacheReadTokens: 0, cacheWriteTokens: 0, outputTokens: 3 } };
      yield { type: 'finish', reason: { kind: 'stop' } };
    }, { turn, step: 1, route: null })) { /* drain */ }
    hooks.get('session/event')(chat, { type: 'turn/end', data: { turn, reason: { kind: 'completed' } } });
  };
  await run(1, begin(1));
  assert.equal((await status()).latest, null);
  await toggle(true);
  await run(2, begin(2));
  const { latest } = await status();
  assert.deepEqual(latest, { kind: 'conversation', attempts: 1, elapsedMs: latest.elapsedMs, promptTokens: 42 });
  assert.equal(typeof latest.elapsedMs, 'number');
  await run(1, begin(1, bot), bot);
  assert.deepEqual((await status()).latest, latest, 'Bot observation requires its own switch');
  assert.equal((await visit({ includeBots: true })).status, 200);
  await run(2, begin(2, bot, { kind: 'heartbeat' }), bot);
  assert.equal((await status()).latest, null);
  await run(3, begin(3, bot), bot);
  assert.equal((await status()).latest.kind, 'bot');
  const moved = begin(4, bot);
  writeTeam('other-bot');
  await run(4, moved, bot, 99);
  assert.equal((await status()).latest.promptTokens, 42, 'the earlier sample is preserved');
  const revoked = begin(3);
  await toggle(false);
  await toggle(true);
  await run(3, revoked);
  assert.equal((await status()).latest, null);
  assert.equal((await visit({ excluded: true })).status, 400);
  assert.equal((await visit({ enabled: true }, session.id)).status, 400);
  assert.equal((await visit(undefined, 'synthetic')).status, 400);
  assert.deepEqual(await (await visit(undefined, session.id)).json(), { ok: true, available: true, enabled: true, excluded: false });

  const peer = begin(4, other);
  const inFlight = begin(4);
  assert.equal((await visit({ excluded: true }, session.id)).status, 200);
  await run(4, inFlight, session, 78);
  assert.equal((await status()).latest, null);
  await run(4, peer, other, 43);
  assert.equal((await status()).latest.promptTokens, 43, 'session exclusion does not discard another admitted turn');
  await run(5, begin(5), session, 79);
  assert.equal((await status()).latest.promptTokens, 43);
  const onDisk = fs.readFileSync(file, 'utf8');
  assert.equal(onDisk.includes(session.id), false);
  assert.equal(JSON.parse(onDisk).excludedSessions.length, 1);
  mount();
  assert.equal((await status()).enabled, true);
  assert.equal((await status()).includeBots, true);
  assert.equal((await status()).latest, null, 'only the preference persists');
  assert.equal((await (await visit(undefined, session.id)).json()).excluded, true);
  await run(6, begin(6), session, 80);
  assert.equal((await status()).latest, null, 'the exclusion survives restart');
  assert.equal((await visit({ excluded: false }, session.id)).status, 200);
  await run(7, begin(7), session, 81);
  assert.equal((await status()).latest.promptTokens, 81);
  assert.equal((await visit({ excluded: true }, session.id)).status, 200);
  assert.equal((await status()).latest, null, 'excluding the sampled conversation clears its sample');
  fs.writeFileSync(teamFile(home), JSON.stringify({ bots: { fish: { sessionId: session.id } } }));
  assert.equal((await visit(undefined, session.id)).status, 409, 'Bot ownership excludes ordinary preference API');
});
