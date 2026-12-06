import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { preparedFreehandRoute } from '../runtime/freehand-route.mjs';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

installModuleRedirects();
const { LlmRuntime, createAssistantMessage, createToolResultMessage, createUserMessage } = await import('@deepseek-ai/dsh-llm');
const { apply } = await import('@deepseek-ai/dsh-llm-pi-ai');
const { admitContextTurn, contextCandidates, dispatchContextRequest, stageContextEdit } = await import('../runtime/freehand-context.mjs');

test('DSH carries a pinned adapter route through to its own prepared call', async (t) => {
  const context = new Context();
  const fiber = context.plugin(LlmRuntime);
  t.after(() => fiber.dispose());
  await fiber;
  const llm = context.get('llm');
  apply({ inject() {}, on() {}, get() {}, fiber: {}, logger: { warn() {}, debug() {} }, llm }, { providers: { get: () => ({
    'route-fixture': { api: 'openai-responses', baseURL: 'http://127.0.0.1:1', apiKeyEnv: 'FIREFLY_UNUSED_KEY', models: [{ id: 'fixture' }] },
  }) } });
  const prepared = await llm.prepareCall({ provider: 'route-fixture', model: 'fixture' }, new AbortController().signal);
  assert.ok(preparedFreehandRoute(prepared));
  assert.equal(prepared.config.provider, 'route-fixture');
});

const protocols = [
  ['openai-responses', (body) => {
    const call = body.input.find((item) => item.type === 'function_call');
    const result = body.input.find((item) => item.type === 'function_call_output');
    return [call.call_id, result.call_id, result, 'output'];
  }],
  ['anthropic-messages', (body) => {
    const blocks = body.messages.flatMap((item) => item.content);
    const call = blocks.find((item) => item.type === 'tool_use');
    const result = blocks.find((item) => item.type === 'tool_result');
    return typeof result.content === 'string' ? [call.id, result.tool_use_id, result, 'content']
      : [call.id, result.tool_use_id, result.content.find((item) => item.type === 'text'), 'text'];
  }],
  ['google-generative-ai', (body) => {
    const parts = body.contents.flatMap((item) => item.parts);
    const call = parts.find((item) => item.functionCall).functionCall;
    const result = parts.find((item) => item.functionResponse).functionResponse;
    const field = Object.keys(result.response).find((key) => typeof result.response[key] === 'string');
    return [`${call.name}:${call.id ?? ''}`, `${result.name}:${result.id ?? ''}`, result.response, field];
  }],
];

for (const [api, locateResult] of protocols) test(`context projection preserves the tool pair on ${api} wire`, { timeout: 7000 }, async (t) => {
  const bodies = [];
  const server = http.createServer(async (req, res) => {
    let body = '';
    for await (const chunk of req) body += chunk;
    bodies.push(JSON.parse(body));
    res.writeHead(400, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: { type: 'invalid_request_error', message: 'local test rejection' } }));
  });
  t.after(() => { server.closeAllConnections(); server.close(); });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  const model = 'local-wire-fixture';
  const provider = 'protocol-trial';
  const baseURL = `http://127.0.0.1:${server.address().port}`;
  let endpoint = baseURL;
  let adapter;
  const ctx = {
    inject() {}, on() {}, get() {}, fiber: {}, logger: { warn() {}, debug() {} },
    waterfall: (_event, _request, headers) => headers,
    llm: { registerConfigurableProviders() {}, registerModelDiscovery() {}, registerAdapter(_routes, value) { adapter = value; } },
  };
  apply(ctx, { providers: { get: () => ({ [provider]: { api, baseURL: endpoint,
    apiKeyEnv: 'FIREFLY_TEST_LOOPBACK_TOKEN', models: [{ id: model }] } }) } });
  const oldEnv = process.env.FIREFLY_TEST_LOOPBACK_TOKEN;
  process.env.FIREFLY_TEST_LOOPBACK_TOKEN = 'fixture-token';
  t.after(() => { if (oldEnv === undefined) delete process.env.FIREFLY_TEST_LOOPBACK_TOKEN; else process.env.FIREFLY_TEST_LOOPBACK_TOKEN = oldEnv; });

  const signal = AbortSignal.timeout(4500);
  const text = (text) => ({ type: 'text', text });
  const user = (input) => createUserMessage({ source: { kind: 'user' }, content: [text(input)] });
  const result = createToolResultMessage({ callId: 'call_fixture', isError: false, content: [text(`${'a'.repeat(2300)}
unique-evidence
${'b'.repeat(2300)}`)] });
  const messages = [user('Read the document'), createAssistantMessage({ source: { provider, model },
    content: [{ type: 'tool-call', id: result.toolCallId, name: 'read', arguments: '{}' }] }), result,
  ...Array.from({ length: 13 }, (_, index) => user(`Follow-up ${index}`))];
  const session = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
  const request = { provider, model, messages, signal, tools: [] };
  const prepared = await adapter.prepareCall(provider, model, signal);
  const route = preparedFreehandRoute(prepared);
  assert.ok(route, 'pinned adapter binds actual prepared calls');
  const drain = async (stream) => { for await (const _ of stream) { /* collect wire requests, not fake success */ } };
  admitContextTurn(session, signal, 1);
  await drain(dispatchContextRequest(session, request, (input) => prepared.stream(input), { route }));
  assert.equal(stageContextEdit(session, { action: 'retain_excerpt', revision: contextCandidates(session).revision,
    ids: [result.id], excerpt: 'unique-evidence' }, signal).staged, true);
  await drain(dispatchContextRequest(session, request, (input) => prepared.stream(input), { route }));
  assert.equal(bodies.length, 2);
  assert.deepEqual(contextCandidates(session).shortened, []);
  const [base, changed] = bodies.map(locateResult);
  assert.ok(base[0]);
  assert.equal(base[0], base[1]);
  assert.deepEqual(base.slice(0, 2), changed.slice(0, 2));
  const original = base[2][base[3]];
  const projected = changed[2][changed[3]];
  assert.match(projected, /unique-evidence/);
  assert.ok(projected.length < original.length);
  changed[2][changed[3]] = original;
  assert.deepEqual(bodies[0], bodies[1]);

  endpoint = `${baseURL}/changed`;
  const moved = await adapter.prepareCall(provider, model, signal);
  const movedRoute = preparedFreehandRoute(moved);
  assert.ok(movedRoute);
  assert.notEqual(movedRoute.digest, route.digest);
  assert.notEqual(movedRoute.snapshot, route.snapshot);
  assert.equal(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).staged, true);
  // The route used when staging must already have been seen by this turn.
  await drain(dispatchContextRequest(session, request, (input) => moved.stream(input), { route: movedRoute }));
  assert.deepEqual(bodies[2], bodies[0]);
});
