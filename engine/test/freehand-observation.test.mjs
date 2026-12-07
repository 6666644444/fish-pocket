import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import FreehandContext from '../plugins/freehand-context/index.mjs';
import { dispatchContextRequest, markContextDispatchAvailable } from '../runtime/freehand-context.mjs';
import { OBSERVATION_ROUTE } from '../runtime/freehand-observation.mjs';

test('local observation is opt-in, preserves model input, and discards revoked samples', async (t) => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-observation-'));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const previous = process.env.DSH_HOME;
  process.env.DSH_HOME = home;
  t.after(() => { if (previous === undefined) delete process.env.DSH_HOME; else process.env.DSH_HOME = previous; });
  const file = path.join(home, 'observation.json');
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
  const visit = (params) => route.fetch(new Request(`http://firefly.invalid${OBSERVATION_ROUTE}`, params === undefined
    ? {} : { method: 'POST', body: JSON.stringify(params), headers: { 'content-type': 'application/json' } }));
  const toggle = async (enabled) => {
    const res = await visit({ enabled });
    assert.equal(res.status, 200);
    assert.equal((await res.json()).enabled, enabled);
  };
  const status = async () => (await visit()).json();
  assert.deepEqual(await status(), { ok: true, available: true, enabled: false, latest: null });
  assert.equal((await visit({ enabled: 'yes' })).status, 400);

  const session = { id: 'synthetic-ordinary-chat', header: {}, surface: { contentGeneration: 0 } };
  const begin = (turn) => {
    const signal = new AbortController().signal;
    hooks.get('agent/pre-step')({ agent: { session }, messages: [{ role: 'user', source: { kind: 'user' } }],
      signal, step: 1, turn }, () => {});
    return signal;
  };
  const run = async (turn, signal) => {
    const request = { signal, provider: 'synthetic', model: 'synthetic', messages: [{ role: 'user', privateFixture: 'not exported' }] };
    for await (const _ of dispatchContextRequest(session, request, async function* (sent) {
      assert.equal(sent, request);
      yield { type: 'usage', usage: { inputTokens: 42, cacheReadTokens: 0, cacheWriteTokens: 0, outputTokens: 3 } };
      yield { type: 'finish', reason: { kind: 'stop' } };
    }, { turn, step: 1, route: null })) { /* drain */ }
    hooks.get('session/event')(session, { type: 'turn/end', data: { turn, reason: { kind: 'completed' } } });
  };
  await run(1, begin(1));
  assert.equal((await status()).latest, null);
  await toggle(true);
  await run(2, begin(2));
  const { latest } = await status();
  assert.deepEqual(latest, { attempts: 1, elapsedMs: latest.elapsedMs, promptTokens: 42 });
  assert.equal(typeof latest.elapsedMs, 'number');
  const revoked = begin(3);
  await toggle(false);
  await toggle(true);
  await run(3, revoked);
  assert.equal((await status()).latest, null);
  mount();
  assert.equal((await status()).enabled, true);
  assert.equal((await status()).latest, null, 'only the preference persists');
});
