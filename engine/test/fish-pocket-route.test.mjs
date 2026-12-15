// The `fish-pocket` model route (plugins/fish-pocket): its own entry running
// pi-ai's OpenAI Chat Completions code against the Fish Pocket gateway, apart
// from the `llm-pi-ai` settings where the user's own providers live. Driven here
// against a local server standing in for the gateway.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { Context } from '@deepseek-ai/cordis';
import { entryListSchema } from '@deepseek-ai/cordis-plugin-include';
import * as FishPocket from '../plugins/fish-pocket/index.mjs';
import { createAssistantMessage, createToolResultMessage, createUserMessage } from '@deepseek-ai/dsh-llm';
import { admitContextTurn, contextCandidates, dispatchContextRequest, stageContextEdit } from '../runtime/freehand-context.mjs';

const require = createRequire(import.meta.url);
const yaml = require(require.resolve('js-yaml', { paths: [require.resolve('@deepseek-ai/cordis-plugin-include')] }));
const overlay = yaml.load(fs.readFileSync(fileURLToPath(new URL('../ios.patch.yml', import.meta.url)), 'utf8'), { schema: entryListSchema });
const KEY = `fpk_${'a'.repeat(43)}`;
const REF = 'FISH_POCKET_RUNTIME_KEY';

const BUNDLE = 'com.example.fishpocket';

/** Set or clear the environment variable `name`. */
const setEnv = (name, value) => {
  if (value == null) delete process.env[name];
  else process.env[name] = value;
};

/**
 * Mount the route with FISH_POCKET_API_URL set to `api`, as the app `bundle` (null: none);
 * `seen` records what it registers and emits.
 */
async function mount(api, credentials, seen = {}, data = undefined, bundle = BUNDLE) {
  const saved = process.env.FISH_POCKET_API_URL;
  const savedData = process.env.DSH_IOS_DATA;
  const savedBundle = process.env.FISH_POCKET_CLIENT_BUNDLE;
  process.env.FISH_POCKET_API_URL = api;
  setEnv('DSH_IOS_DATA', data);
  setEnv('FISH_POCKET_CLIENT_BUNDLE', bundle);
  const ctx = new Context();
  seen.updates = [];
  seen.listingErrors = [];
  ctx.logger.exporter({ export({ name, type, args }) {
    if (name === FishPocket.ROUTE && type === 'warn' && /model listing/.test(args[0])) seen.listingErrors.push(args[0]);
  } });
  ctx.on('llm/models-updated', (provider) => seen.updates.push(provider));
  let adapter;
  ctx.provide('llm');
  ctx.provide('credentials');
  ctx.set('llm', {
    registerAdapter(routes, registered) {
      assert.deepEqual(routes, ['fish-pocket']);
      adapter = registered;
      return { replace() {}, dispose() {} };
    },
    registerConfigurableProviders: (entries) => {
      seen.directory = entries;
      return { replace() {}, dispose() {} };
    },
    registerModelDiscovery: (ns) => {
      seen.discovery = ns;
      return () => {};
    },
  });
  ctx.set('credentials', {
    resolve: async (ref) => (credentials.has(ref) ? { value: credentials.get(ref), source: 'store' } : undefined),
  });
  try {
    await ctx.plugin(FishPocket);
  } finally {
    setEnv('FISH_POCKET_API_URL', saved);
    setEnv('DSH_IOS_DATA', savedData);
    setEnv('FISH_POCKET_CLIENT_BUNDLE', savedBundle);
  }
  assert.ok(adapter, 'route registered');
  return adapter;
}

const FLASH = {
  id: 'deepseek-flash', object: 'model', owned_by: 'deepseek', name: 'DeepSeek-V4.1-Flash',
  context_window: 1048576, max_output_tokens: 393216, input_modalities: ['text', 'image'], reasoning_efforts: ['off', 'high'],
};
const PRO = {
  id: 'deepseek-v4-pro', object: 'model', owned_by: 'deepseek', name: 'DeepSeek-V4-Pro',
  context_window: 1048576, max_output_tokens: 393216, input_modalities: ['text'], reasoning_efforts: ['off', 'high', 'max'],
};
/** The image model, listed after the chat models with nothing but its id. */
const SEEDREAM = { id: 'doubao-seedream-5-5-261028', object: 'model', owned_by: 'Fish Pocket' };

/**
 * A stand-in gateway: records requests, answers `GET /v1/models` with `listing`
 * (a body, or a status to fail with) and chat completions with one streamed turn or an error.
 */
async function gateway(status = 200, listing = { object: 'list', data: [FLASH, PRO, SEEDREAM] }) {
  const requests = [];
  const listings = [];
  /** What the tests read and steer: `refuse()` answering true makes the listing a 401. */
  const state = {};
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (chunk) => (body += chunk));
    req.on('end', () => {
      if (req.method === 'GET' && req.url === '/v1/models') {
        listings.push({ headers: req.headers });
        const failed = typeof listing === 'number' || state.refuse?.() === true;
        res.writeHead(failed ? (typeof listing === 'number' ? listing : 401) : 200, { 'content-type': 'application/json' });
        res.end(JSON.stringify(failed ? { error: { message: 'no' } } : listing));
        return;
      }
      requests.push({ url: req.url, headers: req.headers, body: JSON.parse(body) });
      const replyStatus = state.replyStatus ?? status;
      if (replyStatus !== 200) {
        res.writeHead(replyStatus, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ error: { message: 'Fish Pocket 余额不足，请充值后继续。(insufficient balance)', type: 'insufficient_balance', code: 'insufficient_balance' } }));
        return;
      }
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      const chunks = [
        { choices: [{ index: 0, delta: { role: 'assistant', reasoning_content: 'thinking…' } }] },
        { choices: [{ index: 0, delta: { content: 'hello' } }] },
        { choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] },
        { choices: [], usage: { prompt_tokens: 5, completion_tokens: 3, total_tokens: 8 } },
      ];
      res.end(chunks.map((c) => `data: ${JSON.stringify({ id: 'c1', object: 'chat.completion.chunk', model: 'deepseek-flash', ...c })}\n\n`).join('') + 'data: [DONE]\n\n');
    });
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  state.requests = requests;
  state.listings = listings;
  state.api = `http://127.0.0.1:${server.address().port}`;
  state.close = () => server.close();
  return state;
}

const turn = (reasoningEffort, model = 'deepseek-flash') => ({
  provider: 'fish-pocket',
  model,
  messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }],
  tools: [],
  ...(reasoningEffort ? { reasoningEffort } : {}),
});

async function run(adapter, options) {
  const call = await adapter.prepareCall('fish-pocket', options.model);
  const events = [];
  for await (const event of call.stream(options)) events.push(event);
  return events;
}

test('the route points at FISH_POCKET_API_URL, and nowhere without it', () => {
  assert.equal(FishPocket.profile('https://api.example.test/').baseURL, 'https://api.example.test/v1');
  assert.equal(new URL(FishPocket.profile(undefined).baseURL).hostname, 'fish-pocket.invalid');
});

// Config for llm-pi-ai in the --patch overlay overrides the user's own providers
// (they vanish from the Models page) and every write to them is refused.
test('the overlay leaves the user\'s llm-pi-ai providers alone', () => {
  assert.equal(overlay.find((item) => item.id === 'llm-pi-ai'), undefined);
  assert.ok(overlay.some((item) => item.insert?.some((entry) => entry.id === 'fish-pocket')));
});

test('the route keeps out of the Models page directory and discovery', async () => {
  const seen = {};
  await mount('https://api.example.test', new Map(), seen);
  assert.equal(seen.directory, undefined);
  assert.equal(seen.discovery, undefined);
});

// listModels returns the current snapshot, not the background refresh. Wait for
// adoption (or an expected rejection) without asking again and triggering a retry.
async function refresh(t, adapter, events) {
  const before = events.length;
  const snapshot = await adapter.listModels('fish-pocket');
  await t.waitFor(() => assert.ok(events.length > before, 'no listing outcome'), { interval: 10, timeout: 2500 });
  return snapshot;
}

const ids = async (adapter) => (await adapter.listModels('fish-pocket')).map((m) => m.id);

test('models appear only once the runtime key is stored', async (t) => {
  const server = await gateway();
  try {
    const credentials = new Map();
    const seen = {};
    const adapter = await mount(server.api, credentials, seen);
    const reads = t.mock.method(globalThis, 'fetch');
    assert.deepEqual(await adapter.listModels('fish-pocket'), []);
    assert.equal(reads.mock.callCount(), 0, 'no listing request was started');
    reads.mock.restore();
    assert.equal(server.listings.length, 0, 'no listing is read without a key');
    credentials.set(REF, KEY);
    // Check the first snapshot but let the refresh finish before closing the gateway.
    const initial = await refresh(t, adapter, seen.updates);
    assert.deepEqual(initial.map((m) => m.id), ['deepseek-flash']);
  } finally {
    server.close();
  }
});

test('the gateway\'s model listing replaces the built-in models and tells the app', async (t) => {
  const server = await gateway();
  try {
    const seen = {};
    const adapter = await mount(server.api, new Map([[REF, KEY]]), seen);
    await refresh(t, adapter, seen.updates);
    assert.equal(server.listings[0].headers.authorization, `Bearer ${KEY}`);
    assert.deepEqual(seen.updates, ['fish-pocket']);
    const reads = t.mock.method(globalThis, 'fetch');
    const listed = await adapter.listModels('fish-pocket');
    // The image model is not a chat model.
    assert.deepEqual(listed.map((m) => [m.id, m.name, m.inputModalities]), [
      ['deepseek-flash', 'DeepSeek-V4.1-Flash', ['text', 'image']],
      ['deepseek-v4-pro', 'DeepSeek-V4-Pro', ['text']],
    ]);
    // Fresh for an hour: asking again does not read it again.
    assert.equal(reads.mock.callCount(), 0, 'no fresh listing request was started');
    reads.mock.restore();
    assert.equal(server.listings.length, 1);
    // A listed model takes requests, with the efforts the listing gave it.
    await run(adapter, turn('max', 'deepseek-v4-pro'));
    assert.equal(server.requests[0].body.model, 'deepseek-v4-pro');
    assert.deepEqual(server.requests[0].body.thinking, { type: 'enabled' });
  } finally {
    server.close();
  }
});

test('a new runtime key reads the listing at once, even right after a refused read', async (t) => {
  let accept = false;
  const server = await gateway();
  const credentials = new Map([[REF, KEY]]);
  try {
    const seen = {};
    const adapter = await mount(server.api, credentials, seen);
    // The stand-in refuses the first key, as the gateway does a key from a deleted session.
    server.refuse = () => !accept;
    await refresh(t, adapter, seen.listingErrors);
    assert.match(seen.listingErrors[0], /HTTP 401/);
    assert.deepEqual(await ids(adapter), ['deepseek-flash']);
    accept = true;
    credentials.set(REF, `fpk_${'b'.repeat(43)}`);
    await refresh(t, adapter, seen.updates);
    assert.deepEqual(await ids(adapter), ['deepseek-flash', 'deepseek-v4-pro']);
  } finally {
    server.close();
  }
});

test('a request for a model the route does not know reads the listing first', async () => {
  const server = await gateway();
  try {
    const adapter = await mount(server.api, new Map([[REF, KEY]]));
    await run(adapter, turn('high', 'deepseek-v4-pro'));
    assert.equal(server.listings.length, 1);
    assert.equal(server.requests[0].body.model, 'deepseek-v4-pro');
    // One the service no longer offers is refused here, without reading the listing
    // again on every turn.
    for (let i = 0; i < 2; i++) {
      await assert.rejects(adapter.prepareCall('fish-pocket', 'deepseek-gone'), { code: 'UNKNOWN_MODEL' });
    }
    assert.equal(server.listings.length, 1);
    assert.deepEqual(server.requests.map((r) => r.body.model), ['deepseek-v4-pro']);
  } finally {
    server.close();
  }
});

test('every request names the app, so the service offers its edition\'s models', async (t) => {
  const server = await gateway();
  try {
    const seen = {};
    const adapter = await mount(server.api, new Map([[REF, KEY]]), seen);
    await refresh(t, adapter, seen.updates);
    await run(adapter, turn('high'));
    assert.equal(server.listings[0].headers['x-client-bundle'], BUNDLE);
    assert.equal(server.requests[0].headers['x-client-bundle'], BUNDLE);
  } finally {
    server.close();
  }
  // An app that does not say sends no header.
  const quiet = await gateway();
  try {
    const seen = {};
    const adapter = await mount(quiet.api, new Map([[REF, KEY]]), seen, undefined, null);
    await refresh(t, adapter, seen.updates);
    await run(adapter, turn('high'));
    assert.ok(!('x-client-bundle' in quiet.listings[0].headers));
    assert.ok(!('x-client-bundle' in quiet.requests[0].headers));
  } finally {
    quiet.close();
  }
});

test('an unusable or failed listing keeps the models the route has', async (t) => {
  const broken = { object: 'list', data: [{ id: 'deepseek-next', name: 'Next' }, { ...PRO, input_modalities: ['image'] }] };
  for (const listing of [503, broken, { models: [] }]) {
    const server = await gateway(200, listing);
    try {
      const seen = {};
      const adapter = await mount(server.api, new Map([[REF, KEY]]), seen);
      await refresh(t, adapter, seen.listingErrors);
      assert.equal(server.listings.length, 1);
      assert.deepEqual(seen.updates, []);
      assert.deepEqual(await ids(adapter), ['deepseek-flash']);
    } finally {
      server.close();
    }
  }
});

test('a model of another family is spoken to the way its entry says', async () => {
  const GPT = {
    id: 'gpt-x', object: 'model', owned_by: 'openai', name: 'GPT-X', context_window: 400000, max_output_tokens: 128000,
    input_modalities: ['text', 'image'], reasoning_efforts: { low: 'low', high: 'high', max: 'xhigh' },
    compat: { thinkingFormat: 'openai', maxTokensField: 'max_completion_tokens' },
  };
  const PLAIN = { id: 'plain', object: 'model', name: 'Plain', context_window: 32000, max_output_tokens: 8000, input_modalities: ['text'] };
  const server = await gateway(200, { object: 'list', data: [FLASH, GPT, PLAIN] });
  try {
    const adapter = await mount(server.api, new Map([[REF, KEY]]));
    await run(adapter, turn('max', 'gpt-x'));
    const [gpt] = server.requests;
    assert.equal(gpt.body.model, 'gpt-x');
    assert.equal(gpt.body.reasoning_effort, 'xhigh');
    assert.ok(!('thinking' in gpt.body), 'no DeepSeek thinking switch');
    assert.ok('max_completion_tokens' in gpt.body && !('max_tokens' in gpt.body));
    // The DeepSeek models keep their dialect beside it.
    await run(adapter, turn('high'));
    assert.deepEqual(server.requests[1].body.thinking, { type: 'enabled' });
    // A model that does not think offers no efforts.
    const plain = (await adapter.listModels('fish-pocket')).find((m) => m.id === 'plain');
    assert.ok(plain, 'listed');
    await run(adapter, turn(undefined, 'plain'));
    assert.equal(server.requests[2].body.model, 'plain');
  } finally {
    server.close();
  }
});

test('a model whose switches this build does not take stays out, and the others keep working', async (t) => {
  const odd = { ...PRO, id: 'odd-switch', compat: { notAPiAiSwitch: true } };
  const refused = { ...PRO, id: 'bad-value', compat: { thinkingFormat: 'nope' } };
  // PRO guarantees a changed listing even when both probe models are rejected.
  const server = await gateway(200, { object: 'list', data: [FLASH, PRO, odd, refused] });
  try {
    const seen = {};
    const adapter = await mount(server.api, new Map([[REF, KEY]]), seen);
    await refresh(t, adapter, seen.updates);
    const listed = await ids(adapter);
    assert.ok(listed.includes(PRO.id));
    assert.ok(!listed.includes('bad-value'));
    await run(adapter, turn('high'));
    assert.equal(server.requests.at(-1).body.model, 'deepseek-flash');
    if (listed.includes('odd-switch')) {
      await run(adapter, turn('high', 'odd-switch'));
      assert.equal(server.requests.at(-1).body.model, 'odd-switch');
    }
  } finally {
    server.close();
  }
});

test('entries missing a fact are left out of the listing', () => {
  const { context_window: _, ...noContext } = PRO;
  assert.deepEqual(FishPocket.modelsFromListing({ data: [FLASH, noContext, FLASH, SEEDREAM] }).map((m) => m.id), ['deepseek-flash']);
  assert.equal(FishPocket.modelsFromListing({ data: [SEEDREAM] }), undefined);
  assert.deepEqual(FishPocket.modelsFromListing({ data: [{ ...FLASH, name: '' }] })[0].name, 'deepseek-flash');
  assert.deepEqual(FishPocket.modelsFromListing({ data: [PRO] })[0].reasoningEfforts, { off: 'off', high: 'high', max: 'max' });
  assert.deepEqual(FishPocket.modelsFromListing({ data: [PRO] })[0].compat, FishPocket.DEEPSEEK_COMPAT);
  assert.equal(FishPocket.modelsFromListing({ data: [{ ...FLASH, reasoning_efforts: ['turbo'] }] }), undefined);
  assert.equal(FishPocket.modelsFromListing({ data: [{ ...FLASH, reasoning_efforts: { high: 3 } }] }), undefined);
  assert.equal(FishPocket.modelsFromListing({ data: [{ ...FLASH, compat: ['openai'] }] }), undefined);
  assert.equal(FishPocket.modelsFromListing(null), undefined);
});

test('the last listing serves from the next start, for the same service only', async (t) => {
  const data = fs.mkdtempSync(path.join(os.tmpdir(), 'fish-pocket-'));
  const server = await gateway();
  try {
    const seen = {};
    const first = await mount(server.api, new Map([[REF, KEY]]), seen, data);
    await refresh(t, first, seen.updates);
    server.close();
    // Restarted with the gateway unreachable: the kept listing serves.
    const again = await mount(server.api, new Map([[REF, KEY]]), {}, data);
    assert.deepEqual(await ids(again), ['deepseek-flash', 'deepseek-v4-pro']);
    // Another service's build does not take it.
    const other = await mount('http://127.0.0.1:0', new Map([[REF, KEY]]), {}, data);
    assert.deepEqual(await ids(other), ['deepseek-flash']);
  } finally {
    server.close();
    fs.rmSync(data, { recursive: true, force: true });
  }
});

test('chat completions go to the gateway with the runtime key and DeepSeek thinking switches', async () => {
  const server = await gateway();
  try {
    const adapter = await mount(server.api, new Map([[REF, KEY]]));
    const events = await run(adapter, turn('high'));
    await run(adapter, turn('off'));
    const [thinking, plain] = server.requests;
    assert.equal(thinking.url, '/v1/chat/completions');
    assert.equal(thinking.headers.authorization, `Bearer ${KEY}`);
    assert.equal(thinking.body.model, 'deepseek-flash');
    assert.equal(thinking.body.stream, true);
    assert.deepEqual(thinking.body.stream_options, { include_usage: true });
    assert.deepEqual(thinking.body.thinking, { type: 'enabled' });
    assert.ok('max_tokens' in thinking.body && !('max_completion_tokens' in thinking.body));
    assert.ok(!('store' in thinking.body));
    assert.deepEqual(plain.body.thinking, { type: 'disabled' });
    assert.ok(JSON.stringify(events).includes('hello'), 'answer reaches the harness');
  } finally {
    server.close();
  }
});

test('a 402 from the gateway ends the turn with QUOTA', async () => {
  const server = await gateway(402);
  try {
    const adapter = await mount(server.api, new Map([[REF, KEY]]));
    const finish = (await run(adapter, turn('off'))).find((event) => event.type === 'finish');
    assert.equal(finish.reason.kind, 'error');
    assert.equal(finish.reason.failure.code, 'QUOTA');
    // The app tells Fish Pocket's refusals apart by this name in the message.
    assert.match(finish.reason.failure.message, /Fish Pocket/);
  } finally {
    server.close();
  }
});

test('a projected request keeps tool-pair IDs and user turns on the actual Fish Pocket adapter wire', async () => {
  const server = await gateway();
  try {
    const adapter = await mount(server.api, new Map([[REF, KEY]]));
    const route = turn('off');
    const prepared = await adapter.prepareCall(route.provider, route.model);
    const text = (text) => ({ type: 'text', text });
    const user = (body) => createUserMessage({ source: { kind: 'user' }, content: [text(body)] });
    const result = createToolResultMessage({ callId: 'call_wire', isError: false,
      content: [text(`${'a'.repeat(2300)}\nExact evidence 296\n${'b'.repeat(2300)}`)] });
    const messages = [user('Read the report'), createAssistantMessage({ source: { provider: route.provider, model: route.model },
      content: [{ type: 'tool-call', id: result.toolCallId, name: 'read', arguments: '{}' }] }), result,
    ...Array.from({ length: 13 }, (_, i) => user(`Steering ${i}`))];
    const session = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
    const signal = new AbortController().signal;
    const request = { ...route, messages, signal };
    const collect = async (stream) => { for await (const _ of stream) { /* Drain SSE. */ } };
    await collect(prepared.stream(request));
    admitContextTurn(session, signal, 1);
    assert.ok(stageContextEdit(session, { action: 'retain_excerpt', revision: contextCandidates(session).revision,
      ids: [result.id], excerpt: 'Exact evidence 296' }, signal).staged);
    server.replyStatus = 402;
    await collect(dispatchContextRequest(session, request, (input) => prepared.stream(input), { turn: 1, step: 1 }));
    assert.deepEqual(contextCandidates(session).shortened, []);
    assert.equal(contextCandidates(session).pending, false);
    server.replyStatus = 200;
    const recoverySignal = new AbortController().signal;
    const recoveryRequest = { ...request, signal: recoverySignal };
    admitContextTurn(session, recoverySignal, 2);
    await collect(dispatchContextRequest(session, recoveryRequest, (input) => prepared.stream(input), { turn: 2, step: 1 }));
    assert.deepEqual(server.requests.at(-1).body, server.requests.at(-3).body, 'rejected edit never becomes a recovery point');
    assert.ok(stageContextEdit(session, { action: 'retain_excerpt', revision: contextCandidates(session).revision,
      ids: [result.id], excerpt: 'Exact evidence 296' }, recoverySignal).staged);
    await collect(dispatchContextRequest(session, recoveryRequest, (input) => prepared.stream(input), { turn: 2, step: 2 }));
    assert.deepEqual(contextCandidates(session).shortened, [result.id]);
    const [base, changed] = server.requests.slice(-2).map(({ body }) => body);
    assert.equal(base.messages.length, changed.messages.length);
    const tool = changed.messages.findIndex(({ role }) => role === 'tool');
    assert.ok(tool >= 0);
    assert.equal(changed.messages[tool].tool_call_id, base.messages[tool].tool_call_id);
    assert.equal(changed.messages[tool].tool_call_id, changed.messages[tool - 1].tool_calls[0].id);
    const shortened = JSON.stringify(changed.messages[tool].content);
    assert.match(shortened, /Exact evidence 296/);
    assert.ok(shortened.length < JSON.stringify(base.messages[tool].content).length);
    const remaining = ({ messages, ...body }) => ({ ...body, messages: messages.filter((_, i) => i !== tool) });
    assert.deepEqual(remaining(base), remaining(changed));
  } finally { server.close(); }
});
