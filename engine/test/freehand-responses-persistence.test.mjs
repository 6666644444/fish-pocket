import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

// Install the app's request path before loading the agent or adapter.
installModuleRedirects();
const { default: AgentLoop } = await import('@deepseek-ai/dsh-agent-loop');
const { default: AgentService } = await import('@deepseek-ai/dsh-agent');
const { default: SessionService } = await import('@deepseek-ai/dsh-session');
const { default: SessionProjection } = await import('@deepseek-ai/dsh-session-projection');
const persistence = await import('@deepseek-ai/dsh-session-persistence-jsonl');
const { default: SystemPrompt } = await import('@deepseek-ai/dsh-system-prompt');
const { default: ToolsService, defineTool } = await import('@deepseek-ai/dsh-tools');
const nativeExecutor = await import('@deepseek-ai/dsh-tool-executor-native');
const { LlmRuntime, createUserMessage, expandAssistantStream, BlockAssembler } = await import('@deepseek-ai/dsh-llm');
const pi = await import('@deepseek-ai/dsh-llm-pi-ai');

const provider = 'persisted-responses', baseURL = 'http://127.0.0.1:1/v1';
const original = { provider, model: 'fixture-a', reasoningEffort: 'high' };
const alternate = { ...original, model: 'fixture-b' };
const text = (text) => ({ type: 'text', text });

function response(issued, model) {
  const index = issued.length + 1;
  const id = 'resp_' + index;
  const output = [{ id: 'msg_' + index, type: 'message', role: 'assistant', status: 'completed',
    phase: index === 1 ? 'commentary' : 'final_answer',
    content: [{ type: 'output_text', text: ['查书', '找到', '解释', '补充', '继续'][index - 1], annotations: [] }] }];
  if (index === 1) output.push({ type: 'function_call', id: 'fc_lookup', call_id: 'call_lookup',
    name: 'lookup', arguments: '{}', status: 'completed' });
  issued.push({ model, id, itemIds: output.map((item) => item.id) });
  const events = [{ type: 'response.created', response: { id, model, status: 'in_progress', output: [] } }];
  for (const [output_index, item] of output.entries()) {
    const isText = item.type === 'message';
    events.push({ type: 'response.output_item.added', output_index, item: { ...item, status: 'in_progress',
      ...(isText ? { content: [] } : { arguments: '' }) } });
    const slot = { output_index, item_id: item.id };
    if (isText) events.push({ type: 'response.content_part.added', ...slot, content_index: 0,
      part: { type: 'output_text', text: '', annotations: [] } });
    events.push(isText ? { type: 'response.output_text.delta', ...slot, content_index: 0, delta: item.content[0].text }
      : { type: 'response.function_call_arguments.delta', ...slot, delta: item.arguments });
    events.push({ type: 'response.output_item.done', output_index, item });
  }
  events.push({ type: 'response.completed', response: { id, model, status: 'completed', output } });
  return new Response(events.map((event, sequence_number) => 'event: ' + event.type + '\ndata: ' +
    JSON.stringify({ ...event, sequence_number }) + '\n\n').join(''), { headers: { 'content-type': 'text/event-stream' } });
}

test('Responses retains native history and tool pairing across disk resume and explicit model changes', { timeout: 12000 }, async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'firefly-responses-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const oldEnv = process.env.FIREFLY_TEST_LOOPBACK_TOKEN;
  process.env.FIREFLY_TEST_LOOPBACK_TOKEN = 'fixture-token';
  t.after(() => { if (oldEnv === undefined) delete process.env.FIREFLY_TEST_LOOPBACK_TOKEN; else process.env.FIREFLY_TEST_LOOPBACK_TOKEN = oldEnv; });
  // Only the provider transport and lookup payload are fixtures. DSH drives the loop and executes the tool.
  const requests = [], issued = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const body = JSON.parse(init?.body ?? await url.text());
    requests.push({ url: String(url.url ?? url), body });
    return response(issued, body.model);
  });

  let calls = 0;
  async function withSession(resume, run) {
    const ctx = new Context();
    const mounted = [];
    const mount = async (plugin, config) => {
      const fiber = ctx.plugin(plugin, config);
      mounted.push(fiber);
      await fiber;
    };
    try {
      await mount(persistence, { root, compression: 'zstd' });
      for (const plugin of [SessionProjection, SessionService, AgentService, SystemPrompt, ToolsService,
        nativeExecutor, LlmRuntime]) await mount(plugin);
      await mount(pi, { providers: { [provider]: { api: 'openai-responses', baseURL, apiKeyEnv: 'FIREFLY_TEST_LOOPBACK_TOKEN',
        models: [original, alternate].map(({ model: id }) => ({ id, reasoningEfforts: { high: 'high' } })) } } });
      await mount(AgentLoop, { agents: [] });
      ctx.get('tools').register(defineTool({ name: 'lookup', description: 'Table lookup', parameters: {},
        output: { schema: { type: 'string' }, render: (_args, value) => [text(value)] },
        async execute() { calls++; return '查得的资料'; },
      }));
      const loop = ctx.get('agentLoop'), id = 'responses-persistence';
      const agent = resume ? (await loop.resume(ctx, { resumeSessionId: id, agentOptions: original })).agent
        : await loop.create(id, original, { cwd: root });
      await run(agent);
    } finally { for (const fiber of mounted.reverse()) await fiber.dispose(); }
  }
  const follow = async (agent, input) => {
    agent.followup(createUserMessage({ source: { kind: 'user' }, content: [text(input)] }));
    await agent.whenIdle();
    const last = agent.session.snapshotEvents().at(-1);
    assert.equal(last.type, 'turn/end');
    assert.equal(last.data.reason.kind, 'completed');
  };

  await withSession(false, (agent) => follow(agent, '请查书'));
  await withSession(true, async (agent) => {
    const restored = agent.session.snapshotEvents().filter(({ type }) => type === 'assistant/message');
    assert.equal(restored.length, 2);
    for (const { data } of restored) {
      const assembler = new BlockAssembler();
      for (const { chunk } of expandAssistantStream(data.stream)) assembler.push(chunk);
      assert.ok(assembler.replayState);
      assert.deepEqual(assembler.replayState, data.message.source.replayState);
      assert.deepEqual(assembler.blocks(), data.message.content);
    }
    await follow(agent, '请解释');
    // A deliberate, pending selection must survive closing before the next request.
    agent.model.select(alternate);
  });
  await withSession(true, async (agent) => {
    assert.deepEqual(agent.model.current(), alternate);
    await follow(agent, '请补充');
    agent.model.select(original);
  });
  await withSession(true, async (agent) => {
    assert.deepEqual(agent.model.current(), original);
    await follow(agent, '请继续');
  });

  assert.equal(calls, 1, 'replaying a tool result must not execute the tool again');
  assert.deepEqual(requests.map(({ body }) => body.model),
    [original.model, original.model, original.model, alternate.model, original.model]);
  for (const [index, { url, body }] of requests.entries()) {
    assert.equal(url, baseURL + '/responses');
    assert.equal(body.stream, true);
    assert.equal(body.reasoning.effort, 'high');
    // Native item IDs and response pointers are model-bound. Don't constrain
    // portable phase labels or how a compatible adapter maps linked call_ids.
    for (const prior of issued.slice(0, index)) {
      if (prior.model === body.model) continue;
      assert.notEqual(body.previous_response_id, prior.id, 'foreign response pointer: ' + prior.id);
      for (const item of body.input) {
        assert.ok(!prior.itemIds.includes(item.id), 'foreign response item: ' + item.id);
      }
    }
    if (index < 2) continue;
    const input = body.input.filter((item) => !['developer', 'system'].includes(item.role));
    // Compatible models can remap IDs and strip model-bound signatures. Returning to
    // the original model must recover its native phases, not overwrite them on disk.
    const [, note, call, result, answer] = input;
    assert.deepEqual(input.map((item) => item.role ? [item.role, item.content[0].text] : [item.type, item.name ?? item.output]), [
      ['user', '请查书'], ['assistant', '查书'], ['function_call', 'lookup'], ['function_call_output', '查得的资料'],
      ['assistant', '找到'], ['user', '请解释'], ['assistant', '解释'], ['user', '请补充'], ['assistant', '补充'], ['user', '请继续'],
    ].slice(0, 2 * index + 2));
    assert.deepEqual(JSON.parse(call.arguments), {});
    assert.ok(call.call_id);
    assert.equal(call.call_id, result.call_id);
    if (body.model === original.model) {
      assert.equal(call.call_id, 'call_lookup');
      assert.equal(note.phase, 'commentary');
      assert.equal(answer.phase, 'final_answer');
      if (index === 4) assert.equal(input[6].phase, 'final_answer');
    }
  }
});
