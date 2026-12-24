import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import FreehandContext from '../plugins/freehand-context/index.mjs';
import { teamFile } from '../runtime/bot-compatibility.mjs';
import { dispatchContextRequest, markContextDispatchAvailable, measureContextToolBatch } from '../runtime/freehand-context.mjs';
import { OBSERVATION_ROUTE } from '../runtime/freehand-observation.mjs';
import { bindFreehandRoute, preparedFreehandRoute } from '../runtime/freehand-route.mjs';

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
  const attempt = async (turn, signal, chat = session, tokens = 42, route = null, cache = 0) => {
    const request = { signal, provider: 'synthetic', model: 'synthetic', messages: [{ role: 'user', privateFixture: 'not exported' }] };
    let attempts = 0;
    for await (const _ of dispatchContextRequest(chat, request, async function* (sent) {
      attempts++;
      assert.equal(sent, request);
      yield { type: 'usage', usage: { inputTokens: tokens, cacheReadTokens: cache, cacheWriteTokens: 0, outputTokens: 3 } };
      yield { type: 'finish', reason: { kind: 'stop' } };
    }, { turn, step: 1, route })) { /* drain */ }
    assert.equal(attempts, 1, 'the settings cannot skip or repeat provider dispatch');
  };
  const end = (turn, chat) => {
    hooks.get('session/event')(chat, { type: 'turn/end', data: { turn, reason: { kind: 'completed' } } });
  };
  const run = async (turn, signal, chat = session, tokens = 42, route = null) => {
    await attempt(turn, signal, chat, tokens, route);
    end(turn, chat);
  };
  await run(1, begin(1));
  assert.equal((await status()).latest, null);
  await toggle(true);
  await run(2, begin(2));
  const { latest } = await status();
  assert.deepEqual(latest, { kind: 'conversation', attempts: 1, elapsedMs: latest.elapsedMs, promptTokens: 42, cacheReadTokens: 0, cacheHitPercent: 0, timing: latest.timing });
  assert.equal(latest.timing.modelMs, latest.elapsedMs);
  assert.equal(latest.timing.outputTokens, 3);
  assert.equal(latest.timing.inputTokens, 42);
  assert.equal(typeof latest.elapsedMs, 'number');
  await attempt(21, begin(21), session, 10, null, 30);
  end(21, session);
  assert.equal((await status()).latest.cacheHitPercent, 75);
  await attempt(22, begin(22), session, 10, null, null);
  end(22, session);
  assert.equal((await status()).latest.cacheReadTokens, null);
  assert.equal((await status()).latest.cacheHitPercent, undefined);
  await run(23, begin(23));
  const prior = (await status()).latest;
  await run(1, begin(1, bot), bot);
  assert.deepEqual((await status()).latest, prior, 'Bot observation requires its own switch');
  assert.equal((await visit({ includeBots: true })).status, 200);
  await run(2, begin(2, bot, { kind: 'heartbeat' }), bot);
  assert.equal((await status()).latest, null);
  await run(3, begin(3, bot), bot);
  assert.equal((await status()).latest.kind, 'bot');
  const multi = begin(31, bot);
  await attempt(31, multi, bot);
  await measureContextToolBatch(bot, multi, 2, async () => 'private tool result');
  const send = async function* () {
    yield { type: 'finish', reason: { kind: 'error', failure: { code: 'TRANSPORT', message: 'private relay detail' } } };
  };
  for (let i = 0; i < 2; i++) {
    for await (const _ of dispatchContextRequest(bot, { signal: multi, provider: 'synthetic', model: 'synthetic' }, send, { turn: 31, step: 2 })) {}
  }
  hooks.get('session/event')(bot, { type: 'turn/end', data: { turn: 31, reason: { kind: 'error' } } });
  const { timing } = (await status()).latest;
  assert.deepEqual(timing, { turnMs: timing.turnMs, modelMs: timing.modelMs, toolMs: timing.toolMs,
    attempts: 3, repeated: 1, failed: 2, batches: 1, toolsRequested: 2,
    inputTokens: null, outputTokens: null });
  assert.ok([timing.turnMs, timing.modelMs, timing.toolMs].every(n => Number.isSafeInteger(n) && n >= 0));
  assert.doesNotMatch(JSON.stringify(timing), /private|synthetic|relay|tokenKey|session|route/);
  await run(32, begin(32, bot), bot);
  const moved = begin(4, bot);
  writeTeam('other-bot');
  await run(4, moved, bot, 99);
  assert.equal((await status()).latest.promptTokens, 42, 'the earlier sample is preserved');
  writeTeam('fish');
  const returned = begin(5, bot);
  await attempt(5, returned, bot, 73);
  writeTeam('other-bot');
  hooks.get('session/event')(bot, { type: 'user/message', data: { source: { kind: 'user' } } });
  writeTeam('fish');
  end(5, bot);
  assert.equal((await status()).latest.promptTokens, 42, 'an observed ownership change invalidates the sample even if the owner returns');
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

  const binding = (baseUrl) => preparedFreehandRoute(bindFreehandRoute({}, {}, {
    provider: 'synthetic', id: 'synthetic', api: 'openai-responses', baseUrl,
  }, 'fixture-1'));
  const alpha = binding('https://alpha.invalid/v1');
  const beta = binding('https://beta.invalid/v1');
  await run(8, begin(8, other), other, 84, alpha);
  const first = (await status()).latest;
  assert.deepEqual(first.route, { id: first.route.id, provider: 'synthetic', model: 'synthetic' });
  assert.equal(JSON.stringify(first).includes(alpha.digest), false);
  const submitted = begin(9, other);
  await attempt(9, submitted, other, 85, alpha);
  assert.equal((await visit({ excludeRoute: first.route.id })).status, 200);
  end(9, other);
  assert.equal((await status()).latest, null, 'exclusion also revokes the in-flight sample');
  assert.deepEqual((await status()).excludedRoutes, [first.route]);

  await run(10, begin(10, other), other, 86, alpha);
  await run(11, begin(11, other), other, 87);
  assert.equal((await status()).latest, null, 'excluded and unidentifiable routes both stay unobserved');
  await run(12, begin(12, other), other, 88, beta);
  const sample = (await status()).latest;
  assert.equal(sample.promptTokens, 88, 'same model at a different endpoint still follows the global preference');
  assert.equal((await visit({ excludeRoute: first.route.id })).status, 409, 'an outdated selection cannot exclude a new route');
  const combined = begin(13, other);
  await attempt(13, combined, other, 89, beta);
  await attempt(13, combined, other, 90, alpha);
  end(13, other);
  assert.equal((await status()).latest.promptTokens, 88, 'a mixed turn cannot publish a partial sample');
  mount();
  assert.deepEqual((await status()).excludedRoutes, [first.route]);
  assert.equal((await visit({ includeRoute: first.route.id })).status, 200);
  await run(14, begin(14, other), other, 91, alpha);
  assert.equal((await status()).latest.promptTokens, 91);
  const reconfigured = begin(15, other);
  await attempt(15, reconfigured, other, 92, alpha);
  await attempt(15, reconfigured, other, 93, binding('https://alpha.invalid/v1'));
  end(15, other);
  assert.equal((await status()).latest.attempts, 2);
  assert.equal((await status()).latest.route, undefined, 'a turn spanning two adapter snapshots does not offer a route selection');
});
