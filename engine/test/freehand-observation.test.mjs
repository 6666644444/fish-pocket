import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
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
  const window = (await status()).displayWindow;
  assert.equal(typeof window, 'string');
  await run(2, begin(2, bot, { kind: 'heartbeat' }), bot);
  assert.equal((await status()).latest, null);
  await run(3, begin(3, bot), bot);
  assert.equal((await status()).latest.kind, 'bot');
  // Simulate a slow card without a live model, clock sleeps or real messages.
  const signal = begin(30, bot);
  const turnFrame = (type, data) => hooks.get('session/event')(bot, { type, data: { turn: 30, step: 1, ...data } });
  const chunks = [
    { type: 'reasoning-delta', index: 0, text: 'private-thought' },
    { type: 'tool-call-delta', index: 1, name: 'show_view', argumentsDelta: 'private-markup' },
    { type: 'finish', reason: { kind: 'tool-calls' } },
  ];
  const stream = async (step, frames) => {
    let index = 0;
    for await (const item of dispatchContextRequest(bot, { signal, provider: 'synthetic', model: 'synthetic' },
      async function* () { yield* frames; }, { turn: 30, step })) assert.equal(item, frames[index++]);
    assert.equal(index, frames.length);
  };
  await stream(1, chunks);
  const call = (id, name) => turnFrame('tool/call', { callId: id, name, arguments: 'private-args' });
  const result = (id, text, turn = 30) => turnFrame('tool/result', { turn, message: {
    toolCallId: id, content: [{ type: 'text', text }], isError: false,
  } });
  const receipt = 'The view is on screen.';
  for (const step of [undefined, -1, '1']) {
    turnFrame('tool/call', { callId: 'bad-step', name: 'show_view', step });
    turnFrame('tool/result', { step, message: { toolCallId: 'bad-step', content: [{ type: 'text', text: receipt }] } });
  }
  call('private-first', 'show_view');
  result('private-first', receipt, 29);
  result('private-first', 'The view is 9500 bytes; the limit is 8192.');
  call('private-other', 'mcp__other__show_view');
  result('private-other', receipt);
  end(30, bot);
  const before = (await status()).latest;
  assert.equal(before.timing.viewCalls, 1);
  assert.equal(before.timing.viewOverLimit, 1);
  assert.equal(before.timing.firstTextMs, undefined);
  assert.equal(before.timing.viewReceiptMs, undefined);
  assert.equal((await status()).displayMatch, undefined, 'no successful view');
  assert.ok(before.timing.requestStartMs <= before.timing.firstOutputMs);
  assert.ok(before.timing.firstOutputMs <= before.timing.viewStreamMs);
  assert.ok(before.timing.viewStreamMs <= before.timing.viewCallMs);
  assert.doesNotMatch(JSON.stringify(before), /private-|synthetic-bot-chat|9500/);
  const next = begin(301, bot);
  await attempt(301, next, bot);
  const event = (type, data) => turnFrame(type, { ...data, turn: 301 });
  event('tool/call', { callId: 'private-ok', name: 'show_view' });
  event('tool/result', { step: 2, message: { toolCallId: 'private-ok', content: [{ type: 'text', text: 'The view is 9222 bytes; the limit is 8192.' }] } });
  result('private-ok', receipt, 301);
  for (const [id, text, isError] of [
    ['private-size', 'The view is 8192 bytes; the limit is 8192.'],
    ['private-prefix', 'The view is 09500 bytes; the limit is 8192.'],
    ['private-error', 'The view is 9500 bytes; the limit is 8192.', true],
    ['private-failure', receipt, true],
  ]) {
    event('tool/call', { callId: id, name: 'show_view' });
    event('tool/result', { isError, message: { toolCallId: id, content: [{ type: 'text', text }] } });
  }
  event('assistant/message', { message: { content: [{ type: 'text', text: 'private-answer' }] } });
  end(301, bot);
  const after = (await status()).latest;
  assert.ok(after.timing.viewCallMs <= after.timing.acceptedViewCallMs);
  assert.ok(after.timing.acceptedViewCallMs <= after.timing.viewReceiptMs);
  assert.ok(after.timing.viewReceiptMs <= after.timing.turnMs);
  assert.equal(after.timing.viewsAccepted, 1);
  assert.equal(after.timing.viewOverLimit, undefined);
  assert.equal(after.timing.limitedViewResultMs, undefined);
  assert.equal(after.timing.limitedViewReasoningMs, undefined);
  assert.equal(after.timing.acceptedViewReasoningMs, undefined);
  assert.equal(after.timing.callsAfterLimit, undefined);
  assert.equal(after.timing.viewStreamMs, undefined);
  assert.equal(after.timing.firstTextMs, undefined);
  assert.doesNotMatch(JSON.stringify(after), /private-|synthetic-bot-chat/);
  const match = turn => createHash('sha256').update([window, bot.id, String(turn)].join('\0')).digest('base64');
  assert.equal((await status()).displayMatch, match(301));
  assert.doesNotMatch(JSON.stringify(after.timing), /displayMatch|displayWindow/);
  const retry = begin(303, bot);
  await attempt(303, retry, bot);
  for (const [step, text] of [[1, 'The view is 9222 bytes; the limit is 8192.'], [2, receipt], [3, receipt]]) {
    const callId = 'private-' + step;
    turnFrame('tool/call', { turn: 303, step, name: 'show_view', callId });
    turnFrame('tool/result', { turn: 303, step, message: { toolCallId: callId, content: [{ type: 'text', text }] } });
  }
  end(303, bot);
  const mixed = (await status()).latest.timing;
  assert.equal(mixed.viewCalls, 3);
  assert.equal(mixed.viewOverLimit, 1);
  assert.equal(mixed.viewsAccepted, 2);
  assert.ok(mixed.viewCallMs <= mixed.acceptedViewCallMs && mixed.acceptedViewCallMs <= mixed.viewReceiptMs);
  assert.doesNotMatch(JSON.stringify(mixed), /private-|The view|9222/);
  assert.equal(mixed.acceptedViewStreamMs, undefined);
  const retries = begin(304, bot);
  // Unrelated streams, a retried step, a failed oversize view and a second
  // accepted card must never move the bounds of the first accepted pair.
  const replay = async (step, ids) => {
    const frames = ids.flatMap((id, index) => [
      { type: 'tool-call-delta', index, id, name: 'show_view', argumentsDelta: '' },
      { type: 'tool-call-delta', index, argumentsDelta: 'private-markup' },
    ]);
    frames.unshift({ type: 'reasoning-delta', text: 'private-reasoning' }, { type: 'reasoning-delta', text: 'private-end' });
    frames.push({ type: 'finish', reason: { kind: 'tool-calls' } });
    for await (const _ of dispatchContextRequest(bot, { signal: retries, provider: 'synthetic', model: 'synthetic' },
      async function* () { yield* frames; }, { turn: 304, step })) {}
  };
  const show = (step, id, text) => {
    turnFrame('tool/call', { turn: 304, step, name: 'show_view', callId: id });
    turnFrame('tool/result', { turn: 304, step, message: { toolCallId: id, content: [{ type: 'text', text }] } });
  };
  await replay(1, ['private-slow']);
  show(1, 'private-slow', 'The view is 9222 bytes; the limit is 8192.');
  turnFrame('tool/call', { turn: 303, step: 3, name: 'other', callId: 'earlier-turn' });
  turnFrame('tool/call', { turn: 304, step: 1, name: 'other', callId: 'same-step' });
  turnFrame('tool/call', { turn: 304, step: 2, name: 'other', callId: 'later-step' });
  await replay(2, ['private-ignored']);
  await replay(2, ['private-paired', 'private-later']);
  show(2, 'private-paired', receipt);
  show(2, 'private-later', receipt);
  end(304, bot);
  const paired = (await status()).latest.timing;
  assert.equal(paired.viewsAccepted, 2);
  assert.ok(paired.limitedViewRequestMs <= paired.limitedViewStreamMs);
  assert.ok(paired.limitedViewStreamMs <= paired.limitedViewLastDeltaMs);
  assert.ok(paired.limitedViewLastDeltaMs <= paired.limitedViewResultMs);
  assert.ok(paired.limitedViewResultMs <= paired.acceptedViewRequestMs);
  assert.ok(paired.acceptedViewRequestMs <= paired.acceptedViewStreamMs);
  assert.ok(paired.acceptedViewReasoningMs >= 0);
  assert.ok(paired.limitedViewReasoningMs >= 0);
  assert.equal(paired.callsAfterLimit, 3);
  assert.ok(paired.viewCallMs <= paired.acceptedViewStreamMs);
  assert.ok(paired.acceptedViewStreamMs <= paired.acceptedViewLastDeltaMs);
  assert.ok(paired.acceptedViewLastDeltaMs <= paired.acceptedViewCallMs);
  assert.doesNotMatch(JSON.stringify(paired), /private|markup|9222/);
  const inline = begin(302, bot);
  const text = 'intro\n```firefly-view\n{}\n```';
  const intro = [{ type: 'text-delta', index: 0, text }, { type: 'finish', reason: { kind: 'stop' } }];
  for await (const _ of dispatchContextRequest(bot, { signal: inline, provider: 'synthetic', model: 'synthetic' },
    async function* () { yield* intro; }, { turn: 302, step: 1 })) {}
  turnFrame('assistant/message', { turn: 302, message: { content: [{ type: 'text', text }] } });
  end(302, bot);
  const card = await status();
  assert.equal(card.displayMatch, match(302));
  assert.ok(card.latest.timing.firstTextMs <= card.latest.timing.inlineMarkerMs);
  assert.ok(card.latest.timing.inlineMarkerMs <= card.latest.timing.turnMs);
  assert.doesNotMatch(JSON.stringify(card), /firefly-view|intro|synthetic-bot-chat/);
  assert.ok(!fs.readFileSync(file, 'utf8').includes(window));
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
  assert.deepEqual(timing, { turnMs: timing.turnMs, modelMs: timing.modelMs, toolMs: timing.toolMs, requestStartMs: timing.requestStartMs,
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
  assert.equal((await status()).displayWindow, undefined);
  assert.equal((await status()).displayMatch, undefined);
  await toggle(true);
  assert.notEqual((await status()).displayWindow, window);
  await run(3, revoked);
  assert.equal((await status()).latest, null);
  assert.equal((await visit({ excluded: true })).status, 400);
  assert.equal((await visit({ enabled: true }, session.id)).status, 400);
  assert.equal((await visit(undefined, 'synthetic')).status, 400);
  assert.deepEqual(await (await visit(undefined, session.id)).json(), { ok: true, available: true, enabled: true, excluded: false });

  const peer = begin(4, other);
  const inFlight = begin(4);
  assert.equal((await visit({ excluded: true }, session.id)).status, 200);
  assert.equal((await status()).displayWindow, undefined, 'disable the display join when any exclusion exists');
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
