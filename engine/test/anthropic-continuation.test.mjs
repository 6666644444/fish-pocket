import assert from 'node:assert/strict';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { preparedFreehandRoute } from '../runtime/freehand-route.mjs';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

installModuleRedirects();
const { BlockAssembler, LlmRuntime, createToolResultMessage, createUserMessage } = await import('@deepseek-ai/dsh-llm');
const { apply } = await import('@deepseek-ai/dsh-llm-pi-ai');
const { admitContextTurn, dispatchContextRequest } = await import('../runtime/freehand-context.mjs');

test('Anthropic Messages binds signed replay to the model and prefix without losing the tool pair', { timeout: 7000 }, async (t) => {
  const provider = 'wire-anthropic', model = 'fixture-a', other = 'fixture-b', baseURL = 'http://127.0.0.1:1';
  const profile = { api: 'anthropic-messages', baseURL, apiKeyEnv: 'FIXTURE_ONLY', compat: { forceAdaptiveThinking: true },
    models: [model, other].map((id) => ({ id, reasoningEfforts: { high: 'high' } })) };
  const profiles = { [provider]: profile, alternate: { ...profile, baseURL: baseURL + '/alternate' } };
  const context = new Context();
  const fiber = context.plugin(LlmRuntime);
  t.after(() => fiber.dispose());
  await fiber;
  const llm = context.get('llm');
  apply({
    inject() {}, on() {}, fiber: {}, logger: { warn() {}, debug() {} }, llm,
    get: (key) => key === 'credentials' ? { resolve: () => ({ value: 'fixture-token' }) } : undefined,
    waterfall: (_event, _request, headers) => headers,
  }, { providers: { get: () => profiles } });

  // The signature is an opaque fixture. Exercise the actual SDK, SSE parser and DSH replay state.
  const signed = { type: 'thinking', thinking: 'fixture-only', signature: 'ABcd+/01==' };
  const call = { type: 'tool_use', id: 'toolu_fixture', name: 'read', input: { p: 'x' } };
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const body = JSON.parse(init?.body ?? await url.text());
    requests.push({ url: new URL(url.url ?? url), body });
    const first = requests.length === 1;
    const events = [{ type: 'message_start', message: { id: 'msg_' + requests.length, type: 'message',
      role: 'assistant', model: body.model, content: [], stop_reason: null, usage: { input_tokens: 8, output_tokens: 0 } } }];
    const block = (index, content_block, ...deltas) => {
      events.push({ type: 'content_block_start', index, content_block },
        ...deltas.map((delta) => ({ type: 'content_block_delta', index, delta })),
        { type: 'content_block_stop', index });
    };
    if (first) {
      block(0, { type: 'thinking', thinking: '' }, { type: 'thinking_delta', thinking: signed.thinking },
        { type: 'signature_delta', signature: signed.signature.slice(0, 4) },
        { type: 'signature_delta', signature: signed.signature.slice(4) });
      block(1, { ...call, input: {} }, { type: 'input_json_delta', partial_json: JSON.stringify(call.input) });
    } else {
      block(0, { type: 'text', text: '' }, { type: 'text_delta', text: 'done' });
    }
    events.push({ type: 'message_delta', delta: { stop_reason: first ? 'tool_use' : 'end_turn', stop_sequence: null },
      usage: { output_tokens: 4 } }, { type: 'message_stop' });
    return new Response(events.map((event) => 'event: ' + event.type + '\ndata: ' + JSON.stringify(event) + '\n\n').join(''),
      { headers: { 'content-type': 'text/event-stream' } });
  });

  const signal = AbortSignal.any([t.signal, AbortSignal.timeout(4500)]);
  const tools = [{ name: call.name, description: 'Read a fixture',
    parameters: { type: 'object', properties: { p: { type: 'string' } }, required: ['p'] } }];
  const run = async (history, { routeName = provider, id = model, expected } = {}) => {
    const messages = JSON.parse(JSON.stringify(history));
    const session = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
    admitContextTurn(session, signal, 1);
    const prepared = await llm.prepareCall({ provider: routeName, model: id, reasoningEffort: 'high' }, signal);
    const route = preparedFreehandRoute(prepared);
    assert.ok(route);
    const request = { ...prepared.config, messages, signal, tools };
    const index = requests.length;
    const assembler = new BlockAssembler();
    for await (const chunk of dispatchContextRequest(session, request, (input) => prepared.stream(input), { route })) {
      assembler.push(chunk);
    }
    assert.equal(assembler.finish.kind, expected ? 'stop' : 'tool-calls');
    const reply = assembler.message({ provider: routeName, model: id, replayState: assembler.replayState });
    assert.equal(requests.length, index + 1);
    const { url, body } = requests[index];
    assert.equal(url.origin + url.pathname, profiles[routeName].baseURL + '/v1/messages');
    assert.equal(body.model, id);
    assert.equal(body.stream, true);
    assert.equal(body.thinking.type, 'adaptive');
    assert.equal(body.output_config.effort, 'high');
    assert.deepEqual(body.tools.map((item) => item.name), [call.name]);
    assert.deepEqual(body.messages.map((m) => m.role), expected ? ['user', 'assistant', 'user'] : ['user']);
    const input = body.messages[0].content;
    assert.deepEqual(Array.isArray(input) ? input.map((item) => item.text) : [input], [history[0].content[0].text]);
    if (!expected) return reply;
    assert.deepEqual(body.messages[1].content, expected);
    if (!expected.includes(signed)) {
      assert.ok(!JSON.stringify(body).includes(signed.signature));
      assert.ok(!JSON.stringify(body).includes(signed.thinking));
    }
    const [result] = body.messages[2].content;
    assert.equal(body.messages[2].content.length, 1);
    assert.deepEqual([result.type, result.tool_use_id, result.content, result.is_error], ['tool_result', call.id, 'x data', false]);
    assert.deepEqual(reply.content, [{ type: 'text', text: 'done' }]);
  };

  const user = (text) => createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text }] });
  const prompt = user('read x');
  const note = await run([prompt]);
  const tool = note.content.find((part) => part.type === 'tool-call');
  const result = createToolResultMessage({ callId: tool.id, isError: false, content: [{ type: 'text', text: 'x data' }] });
  await run([prompt, note, result], { expected: [signed, call] });
  // Adaptive thinking is prefix-bound. Foreign models/providers must not receive it as text either.
  await run([user('edited'), note, result], { expected: [call] });
  await run([prompt, note, result], { id: other, expected: [call] });
  await run([prompt, note, result], { routeName: 'alternate', expected: [call] });
});
