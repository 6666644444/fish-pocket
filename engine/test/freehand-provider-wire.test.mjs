import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { preparedFreehandRoute } from '../runtime/freehand-route.mjs';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

installModuleRedirects();
const { BlockAssembler, LlmRuntime, createAssistantMessage, createToolResultMessage, createUserMessage } = await import('@deepseek-ai/dsh-llm');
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

test('Responses stream replays phases and tool identity through a JSON round trip', { timeout: 7000 }, async (t) => {
  const provider = 'wire-replay', model = 'fixture', baseURL = 'http://127.0.0.1:1/v1';
  const oldEnv = process.env.FIREFLY_TEST_LOOPBACK_TOKEN;
  process.env.FIREFLY_TEST_LOOPBACK_TOKEN = 'fixture-token';
  t.after(() => { if (oldEnv === undefined) delete process.env.FIREFLY_TEST_LOOPBACK_TOKEN; else process.env.FIREFLY_TEST_LOOPBACK_TOKEN = oldEnv; });
  const context = new Context();
  const fiber = context.plugin(LlmRuntime);
  t.after(() => fiber.dispose());
  await fiber;
  const llm = context.get('llm');
  apply({
    inject() {}, on() {}, get() {}, fiber: {}, logger: { warn() {}, debug() {} }, llm,
    waterfall: (_event, _request, headers) => headers,
  }, { providers: { get: () => ({ [provider]: { api: 'openai-responses', baseURL,
    apiKeyEnv: 'FIREFLY_TEST_LOOPBACK_TOKEN', models: [{ id: model, reasoningEfforts: { high: 'high' } }] } }) } });

  const message = (id, phase, text) => ({ id, type: 'message', role: 'assistant', phase, status: 'completed',
    content: [{ type: 'output_text', text, annotations: [] }] });
  const call = { type: 'function_call', id: 'fc_doc', call_id: 'call_doc', name: 'read', arguments: '{"p":"x"}', status: 'completed' };
  const bodies = [];
  // Only the transport is synthetic. Keep the production SSE parser, adapter and block assembler.
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const body = JSON.parse(init?.body ?? await url.text());
    bodies.push({ url: String(url.url ?? url), body });
    const id = 'resp_' + bodies.length;
    const output = bodies.length === 1 ? [message('msg_note', 'commentary', '先查资料'), call]
      : [message('msg_answer', 'final_answer', '已找到')];
    const events = [{ type: 'response.created', response: { id, model, status: 'in_progress', output: [] } }];
    for (const [output_index, item] of output.entries()) {
      const slot = { output_index, item_id: item.id };
      const isText = item.type === 'message';
      events.push({ type: 'response.output_item.added', output_index, item: { ...item, status: 'in_progress',
        ...(isText ? { content: [] } : { arguments: '' }) } });
      if (isText) events.push({ type: 'response.content_part.added', ...slot, content_index: 0,
        part: { type: 'output_text', text: '', annotations: [] } });
      const value = isText ? item.content[0].text : item.arguments;
      for (const delta of [value.slice(0, 1), value.slice(1)]) events.push(isText
        ? { type: 'response.output_text.delta', ...slot, content_index: 0, delta }
        : { type: 'response.function_call_arguments.delta', ...slot, delta });
      events.push({ type: 'response.output_item.done', output_index, item });
    }
    events.push({ type: 'response.completed', response: { id, model, status: 'completed', output } });
    return new Response(events.map((event, sequence_number) =>
      'event: ' + event.type + '\ndata: ' + JSON.stringify({ ...event, sequence_number }) + '\n\n').join(''),
    { headers: { 'content-type': 'text/event-stream' } });
  });

  const signal = AbortSignal.timeout(4500);
  const tools = [{ name: 'read', description: 'Read a test document',
    parameters: { type: 'object', properties: { p: { type: 'string' } }, required: ['p'] } }];
  const run = async (history, finish) => {
    const messages = JSON.parse(JSON.stringify(history));
    const session = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
    admitContextTurn(session, signal, 1);
    const prepared = await llm.prepareCall({ provider, model, reasoningEffort: 'high' }, signal);
    const route = preparedFreehandRoute(prepared);
    assert.ok(route);
    const request = { ...prepared.config, messages, signal, tools };
    const assembler = new BlockAssembler();
    let streamed = '';
    for await (const chunk of dispatchContextRequest(session, request, (input) => prepared.stream(input), { route })) {
      assembler.push(chunk);
      if (chunk.type === 'text-delta') streamed += chunk.text;
    }
    assert.equal(assembler.finish.kind, finish);
    assert.ok(assembler.replayState);
    assert.equal(streamed, finish === 'tool-calls' ? '先查资料' : '已找到');
    return assembler.message({ provider, model, replayState: assembler.replayState });
  };
  const user = (text) => createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text }] });
  const first = user('请查资料');
  const note = await run([first], 'tool-calls');
  const tool = note.content.find((part) => part.type === 'tool-call');
  assert.equal(tool.name, call.name);
  assert.deepEqual(JSON.parse(tool.arguments), JSON.parse(call.arguments));
  const result = createToolResultMessage({ callId: tool.id, isError: false, content: [{ type: 'text', text: '资料' }] });
  const answer = await run([first, note, result], 'stop');
  await run([first, note, result, answer, user('再讲')], 'stop');
  // Neutral history lacks native replay metadata. Do not invent a phase from identical visible text.
  await run([first, createAssistantMessage({ source: { provider, model }, content: note.content }), result], 'stop');

  // Compare ordered wire content, not independent lists of phases and tool pairs.
  // Native message IDs may be regenerated; only the linked call IDs are part of this contract.
  const semantic = (item) => {
    if (item.type === 'function_call') return [item.type, item.name, JSON.parse(item.arguments)];
    if (item.type === 'function_call_output') return [item.type, item.output];
    return [item.type ?? 'message', item.role, item.phase, item.content.map((part) => [part.type, part.text])];
  };
  const prompt = ['message', 'user', undefined, [['input_text', '请查资料']]];
  const withTool = (phase) => [prompt, ['message', 'assistant', phase, [['output_text', '先查资料']]],
    ['function_call', 'read', { p: 'x' }], ['function_call_output', '资料']];
  const expected = [[prompt], withTool('commentary'),
    [...withTool('commentary'), ['message', 'assistant', 'final_answer', [['output_text', '已找到']]],
      ['message', 'user', undefined, [['input_text', '再讲']]]],
    withTool(undefined)];
  assert.equal(bodies.length, expected.length);
  for (const [index, { url, body }] of bodies.entries()) {
    assert.equal(url, baseURL + '/responses');
    assert.equal(body.model, model);
    assert.equal(body.stream, true);
    assert.equal(body.reasoning.effort, 'high');
    assert.ok(body.tools.some((item) => item.type === 'function' && item.name === call.name));
    assert.deepEqual(body.input.map(semantic), expected[index], 'ordered Responses input #' + (index + 1));
    if (index === 0) continue;
    const [, , invoke, reply] = body.input;
    assert.ok(invoke.call_id);
    assert.equal(invoke.call_id, reply.call_id);
    if (index < 3) assert.equal(invoke.call_id, call.call_id);
  }
});
