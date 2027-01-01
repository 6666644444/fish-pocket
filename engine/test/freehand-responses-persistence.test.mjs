import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { LAYOUT_GUIDE } from '../plugins/learning/layout-guide.mjs';
import { execFile } from 'node:child_process';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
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
const { default: TokenMeter } = await import('@deepseek-ai/dsh-token-meter');
const { default: Compaction } = await import('@deepseek-ai/dsh-compaction-basic');
const { default: ToolsService, defineTool } = await import('@deepseek-ai/dsh-tools');
const nativeExecutor = await import('@deepseek-ai/dsh-tool-executor-native');
const { LlmRuntime, createUserMessage, expandAssistantStream, BlockAssembler, isAgentLoopRequest } = await import('@deepseek-ai/dsh-llm');
const pi = await import('@deepseek-ai/dsh-llm-pi-ai');

const sessionId = 'responses-persistence';
const provider = 'persisted-responses', baseURL = 'http://127.0.0.1:1/v1';
const original = { provider, model: 'fixture-a', reasoningEffort: 'high' };
const alternate = { ...original, model: 'fixture-b' };
const text = (text) => ({ type: 'text', text });

function response(issued, model, { compact, switchTo, editOutput, editEvents, directReply } = {}) {
  const index = issued.length + 1;
  const id = 'resp_' + index;
  const output = [{ id: 'msg_' + index, type: 'message', role: 'assistant', status: 'completed',
    phase: index === 1 && directReply === undefined ? 'commentary' : 'final_answer',
    content: [{ type: 'output_text', text: directReply ?? (compact ? '待续事项：请继续查书' : ['查书', '找到', '解释', '补充', '继续'][index - 1] ?? '继续'), annotations: [] }] }];
  if (index === 1 && directReply === undefined) output.push({ type: 'function_call', id: 'fc_lookup', call_id: 'call_lookup',
    name: switchTo ? 'learning_mode' : 'lookup',
    arguments: switchTo ? JSON.stringify({ mode: switchTo }) : '{}', status: 'completed' });
  if (index === 1) editOutput?.(output);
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
  if (index === 1) editEvents?.(events, output);
  return new Response(events.map((event, sequence_number) => 'event: ' + event.type + '\ndata: ' +
    JSON.stringify({ ...event, sequence_number: event.sequence_number ?? sequence_number }) + '\n\n').join(''), { headers: { 'content-type': 'text/event-stream' } });
}

// Exercise the shipping account adapter offline. Fragments split the Markdown
// fence and card body, without requiring an account, a token or a live model.
function accountReply(reply) {
  const events = [
    { type: 'message_start', message: { usage: { input_tokens: 1, output_tokens: 0 } } },
    { type: 'content_block_start', index: 0, content_block: text('') },
    ...reply.match(/[\s\S]{1,17}/gu).map(chunk => ({
      type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: chunk },
    })),
    { type: 'content_block_stop', index: 0 },
    { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { output_tokens: 1 } },
    { type: 'message_stop' },
  ];
  return new Response(events.map(e => 'event: ' + e.type + '\ndata: ' + JSON.stringify(e) + '\n\n').join(''),
    { headers: { 'content-type': 'text/event-stream' } });
}

async function persistedFixture(t, { learning = false, compaction = false, switchTo, onLookup, editOutput, editEvents, directReply, cardTool, privateBot, account } = {}) {
  const selection = account ? { provider: 'deepseek-account', model: 'deepseek-flash', reasoningEffort: 'high' } : original;
  const root = await mkdtemp(join(tmpdir(), 'firefly-responses-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  if (learning) {
    const home = process.env.DSH_HOME;
    process.env.DSH_HOME = root;
    t.after(() => { if (home === undefined) delete process.env.DSH_HOME; else process.env.DSH_HOME = home; });
  }
  if (switchTo || privateBot || cardTool) {
    const { teamFile } = await import('../runtime/bot-compatibility.mjs');
    await mkdir(join(root, 'bot'));
    await writeFile(teamFile(root), JSON.stringify({ version: 9, bots: {
      fixture: { id: 'fixture', name: 'Fixture', sessionId },
    }, rooms: {} }));
  }
  const oldEnv = process.env.FIREFLY_TEST_LOOPBACK_TOKEN;
  process.env.FIREFLY_TEST_LOOPBACK_TOKEN = 'fixture-token';
  t.after(() => { if (oldEnv === undefined) delete process.env.FIREFLY_TEST_LOOPBACK_TOKEN; else process.env.FIREFLY_TEST_LOOPBACK_TOKEN = oldEnv; });
  // Only the provider transport and lookup payload are fixtures. DSH drives the loop and executes the tool.
  const requests = [], issued = [], kinds = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    if (account) {
      const target = new URL(url.url ?? url);
      assert.equal(target.origin, new URL(baseURL).origin);
      if (target.pathname.endsWith('/models')) return Response.json({ data: [{
        id: selection.model, context_window: 1048576, max_output_tokens: 393216, input_modalities: ['text', 'image'],
        api_capabilities: { anthropic_messages: { system_prompt_update: 'in-history', tool_update: 'addition-only' } },
      }] });
      assert.ok(target.pathname.endsWith('/messages'));
    }
    const body = JSON.parse(init?.body ?? await url.text());
    requests.push({ url: String(url.url ?? url), body });
    if (account) return accountReply(directReply);
    return response(issued, body.model, {
      compact: JSON.stringify(body.input).includes('You are now acting as a compaction engine'), switchTo, editOutput, editEvents, directReply,
    });
  });

  const routes = new Map();
  async function post(method, params) {
    const path = '/api/learning/' + method;
    const response = await routes.get(path).fetch(new Request('http://localhost' + path, {
      method: 'POST', body: JSON.stringify(params ?? {}),
    }));
    assert.equal(response.status, 200, method);
    return (await response.json()).result;
  }
  let calls = 0;
  async function withSession(resume, run, id = sessionId) {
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
      if (account) {
        ctx.provide('deepseekAccount');
        ctx.set('deepseekAccount', { resolveToken: async () => 'offline-fixture' });
        await mount(await import('@deepseek-ai/dsh-llm-deepseek-account'), { baseURL });
      } else await mount(pi, { providers: { [provider]: { api: 'openai-responses', baseURL, apiKeyEnv: 'FIREFLY_TEST_LOOPBACK_TOKEN',
        models: [original, alternate].map(({ model: id }) => ({ id, reasoningEfforts: { high: 'high' } })) } } });
      if (learning) {
        if (privateBot) {
          // Include DSH's actual skill catalog and loader. Never discover the
          // developer's own skills or watch folders outside this fixture.
          ctx.provide('workingDirectory');
          ctx.set('workingDirectory', { ensure: async () => root });
          await mount((await import('@deepseek-ai/dsh-skill')).default);
          await mount(await import('@deepseek-ai/dsh-skill-filesystem'), {
            includeDefaultRoots: false, watch: false,
            bundledSkillDir: fileURLToPath(new URL('../skills/', import.meta.url)),
          });
          await mount(await import('@deepseek-ai/dsh-tool-skill'));
        }
        // Only the local HTTP route registry is a stand-in; exercise the real
        // handlers, SQLite store, pre-step admission and app dispatch boundary.
        ctx.provide('connection');
        ctx.set('connection', { fetch: { register(route) {
          routes.set(route.path, route);
          return () => routes.delete(route.path);
        } } });
        const { default: Freehand } = await import('../plugins/freehand-context/index.mjs');
        const { default: Learning } = await import('../plugins/learning/index.mjs');
        await mount(Freehand, { nativeObservation: true });
        await mount(Learning, { file: join(root, 'learning', 'learning.db'), embedder: null });
      }
      if (compaction) {
        await mount(TokenMeter);
        await mount(Compaction, { auto: false });
      }
      await mount(AgentLoop, { agents: [] });
      ctx.on('llm/stream', (options, next) => {
        kinds.push([options.purpose ?? 'conversation', isAgentLoopRequest(options)]);
        return next();
      });
      ctx.get('tools').register(defineTool({ name: 'lookup', description: 'Table lookup', parameters: {},
        output: { schema: { type: 'string' }, render: (_args, value) => [text(value)] },
        async execute() { calls++; await onLookup?.(post); return '查得的资料'; },
      }));
      if (cardTool) ctx.get('tools').register(cardTool);
      const loop = ctx.get('agentLoop');
      const agent = resume ? (await loop.resume(ctx, { resumeSessionId: id, agentOptions: selection })).agent
        : await loop.create(id, selection, { cwd: root });
      await run(agent, compaction ? ctx.get('compaction') : undefined);
    } finally { for (const fiber of mounted.reverse()) await fiber.dispose(); }
  }
  const follow = async (agent, input, source = { kind: 'user' }) => {
    agent.followup(createUserMessage({ source, content: [text(input)] }));
    await agent.whenIdle();
    const last = agent.session.snapshotEvents().at(-1);
    assert.equal(last.type, 'turn/end');
    assert.equal(last.data.reason.kind, 'completed');
  };

  return { withSession, follow, requests, issued, kinds, post, routes, get calls() { return calls; } };
}

for (const account of [false, true]) test('private Bot can persist a draggable plot and quiz in one QA response without a tool round trip: '
  + (account ? 'DeepSeek account' : 'Responses'), async t => {
  const { OBSERVATION_ROUTE } = await import('../runtime/freehand-observation.mjs');
  const card = { version: 1, fallback: '初始时水平线与曲线有四个交点。', root: { type: 'stack', children: [
    { type: 'slider', id: 'h', label: '高度', min: 0, max: 2, step: 0.1, value: 0.5 },
    { type: 'plot', min: -2, max: 2, series: [
      { name: '曲线', y: { '=': 'abs(x*x-1)' } }, { name: '直线', y: { '=': 'h' } },
    ] },
    { type: 'metric', label: '交点数', value: { '=': 'h==0?2:h<1?4:h==1?3:2' } },
    { type: 'tabs', id: 'guess', options: [
      { label: '自测', value: 'ask', children: [text('高度为 1 时有几个交点？')] },
      { label: '三个', value: 'three', children: [text('对，中间两点在顶点合为一点。')] },
      { label: '四个', value: 'four', children: [text('把直线拖到顶点，再数一下。')] },
    ] },
  ] } };
  const directReply = '拖动直线观察。\n\n```firefly-view\n' + JSON.stringify(card) + '\n```';
  const fixture = await persistedFixture(t, { learning: true, privateBot: true, directReply, account });
  await fixture.withSession(false, async agent => {
    // A private Bot reads its owner's mode, not sessions.setMode.
    await fixture.post('owners.set', { kind: 'bot', id: 'fixture', mode: 'qa' });
    const observe = body => fixture.routes.get(OBSERVATION_ROUTE).fetch(new Request('http://localhost' + OBSERVATION_ROUTE,
      body ? { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) } : {}));
    assert.equal((await observe({ enabled: true, includeBots: true })).status, 200);
    const question = '用交互式教学解释 |x²−1|=h 的根数，直接拖动水平线看交点，最后点选随堂自测。';
    await fixture.follow(agent, question, { kind: 'user', rpcId: randomUUID() });
    const { body } = fixture.requests[0];
    const input = JSON.stringify(account ? body.messages : body.input);
    assert.equal(body.model, account ? 'deepseek-flash' : original.model);
    assert.equal(body.stream, true);
    assert.ok(input.includes(question));
    assert.match(input, /<available_skills>.*learning-quiz.*Exclude an inline self-check.*<\/available_skills>/);
    assert.ok(fixture.requests[0].body.tools.some(tool => tool.name === 'skill'));
    assert.match(input, /This is a learning session in the mode .*learning-qa/);
    assert.equal(input.split('skill_content name=').length, 2);
    assert.match(input, /<skill_instructions>.*# Learning mode: Ask.*<\/skill_instructions>/);
    assert.ok(input.includes('You keep your own character, voice and memory'));
    assert.doesNotMatch(input, /Call .learning_visualize. when an interactive diagram/);
    assert.ok(fixture.requests[0].body.tools.some(tool => tool.name === 'learning_visualize'));
    const snapshot = await (await observe()).json();
    const m = snapshot.latest.timing;
    assert.equal(snapshot.latest.kind, 'bot');
    assert.equal(fixture.requests.length, 1);
    assert.equal(m.attempts, 1);
    assert.equal(m.toolsRequested, 0);
    assert.ok(m.firstTextMs <= m.inlineMarkerMs && m.inlineMarkerMs <= m.turnMs);
    assert.ok(snapshot.displayMatch);
    assert.equal(m.viewReceiptMs, undefined);
    assert.equal(JSON.stringify(fixture.requests[0].body).split(JSON.stringify(LAYOUT_GUIDE).slice(1, -1)).length, 2);
  });
  await fixture.withSession(true, async agent => {
    const assistant = agent.session.deriveMessages().filter(m => m.role === 'assistant');
    assert.equal(assistant.length, 1);
    assert.equal(assistant[0].content.filter(p => p.type === 'text').map(p => p.text).join(''), directReply);
  });
  assert.equal(fixture.requests.length, 1, 'opening the saved card must not ask for it again');
});

test('visual teaching modes distinguish chat cards from saved work without bypassing quizzes', async () => {
  const { modeInstructions } = await import('../plugins/learning/modes.mjs');
  for (const mode of ['qa', 'solve', 'mastery', 'socratic']) {
    const instructions = modeInstructions(mode);
    assert.match(instructions, /inline card guide.*learning_visualize.*sav/i, mode);
  }
  assert.match(modeInstructions('quiz'), /learning_quiz.*explore/);
  assert.match(modeInstructions('quiz'), /save.*BEFORE presenting/);
  assert.match(modeInstructions('mastery'), /Verify before mastering/);
  assert.match(modeInstructions('solve'), /Verify with Python/);
  assert.match(modeInstructions('socratic'), /Never state the final answer/);
});

test('Fish validates show_view cards without a byte quota and still validates components and answers', async () => {
  const { checkShownView, VIEW_BYTE_LIMIT, viewBytes, viewCardText, viewReply, readViewReply, showViewDescription, showViewParameters } =
    await import('deep-view/core');
  assert.equal(VIEW_BYTE_LIMIT, Infinity);
  assert.doesNotMatch(showViewDescription(), /8\s*Ki?B|8192|8,192/i);
  assert.match(showViewDescription(), /Never collect a key, token or password/);
  assert.match(showViewParameters.view.description, /key: non-empty string, label: string/);
  const table = key => ({ type: 'table', columns: [{ key, label: '列' }], rows: [[42]] });
  assert.match(checkShownView('', table('')).error, /key: expected a non-empty string/);
  assert.deepEqual(checkShownView('', table('n')).view, table('n'));
  const title = '示意图';
  const template = { type: 'html', summary: '可拖动', html: '<input type="range">读数 📊' };
  for (const bytes of [8191, 8192, 8193, 10797, 12 * 1024 + 1, 65537, 1024 * 1024 + 1]) {
    const view = { ...template, html: template.html + '.'.repeat(bytes - Buffer.byteLength(JSON.stringify(template) + title)) };
    assert.equal(viewBytes(title, view), bytes);
    const checked = checkShownView(title, view);
    assert.equal(checked.error, undefined);
    assert.deepEqual(checked.view, view);
    assert.equal(checked.interactive, false);
    assert.match(viewCardText(JSON.stringify({ title, view })), /可拖动/);
    assert.equal(viewCardText({ title, view, await_reply: true }), '');
  }
  const big = { ...template, html: template.html + '中文'.repeat(4096) };
  const view = { type: 'stack', children: [big, { type: 'confirm', id: 'consent' }] };
  assert.equal(checkShownView(title, view).interactive, true);
  assert.equal(viewCardText({ view, await_reply: false }), '');
  const record = { id: 'v', title, view };
  const reply = viewReply(record, 'consent', { confirmed: true });
  const restored = readViewReply(reply.text);
  assert.deepEqual(restored.views[0].view, view);
  assert.equal(restored.answers[0].values.confirmed, true);
  assert.equal(viewReply(record, 'consent', { confirmed: 'yes' }), undefined);
  assert.equal(viewReply(record, 'unknown', { confirmed: true }), undefined);
  assert.match(checkShownView(2, big).error, /title/);
  assert.match(checkShownView('', { ...big, summary: '' }).error, /summary/);
  assert.match(checkShownView('', { ...big, height: -1 }).error, /height/);
  assert.match(checkShownView('', { ...big, extraneous: true }).error, /extraneous/);
  const cyclic = { ...big };
  cyclic.self = cyclic;
  assert.match(checkShownView('', cyclic).error, /JSON data/);
  let tooDeep = big;
  for (let n = 0; n < 9; n++) tooDeep = { type: 'stack', children: [tooDeep] };
  assert.ok(checkShownView('', tooDeep).error);
});

test('private Bot reports a custom web card across the Responses stream, tool and final prose', async t => {
  const { checkShownView, showViewParameters } = await import('deep-view/core');
  const { OBSERVATION_ROUTE } = await import('../runtime/freehand-observation.mjs');
  const view = { type: 'html', summary: '示意', html: '<input type="range" oninput="n.value=this.value"><output id="n">50</output>' };
  view.html += '示例'.repeat(2100);
  assert.ok(Buffer.byteLength(JSON.stringify(view)) > 12 * 1024);
  let calls = 0;
  const fixture = await persistedFixture(t, {
    learning: true,
    editOutput(items) {
      items.shift(); // no visible words before the card
      Object.assign(items[0], { name: 'show_view', arguments: JSON.stringify({ view }) });
    },
    // Reuse the shipping tool schema and validator. The model and the UI
    // receipt are fixtures; DSH executes the tool and persists its result.
    cardTool: defineTool({
      name: 'show_view', description: 'Offline card replay', parameters: showViewParameters,
      output: { schema: { type: 'string' }, render: (_args, value) => [text(value)] },
      execute(args) {
        calls++;
        const checked = checkShownView(args.title, args.view);
        assert.deepEqual(checked.view, view);
        assert.equal(checked.interactive, false);
        return 'The view is on screen.';
      },
    }),
  });
  await fixture.withSession(false, async agent => {
    const observe = body => fixture.routes.get(OBSERVATION_ROUTE).fetch(new Request('http://localhost' + OBSERVATION_ROUTE,
      body ? { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) } : {}));
    assert.equal((await observe({ enabled: true, includeBots: true })).status, 200);
    await fixture.follow(agent, '请在聊天里画一个可拖动的交互卡片', { kind: 'user', rpcId: randomUUID() });
    const snapshot = await (await observe()).json();
    assert.equal(snapshot.latest?.kind, 'bot');
    const m = snapshot.latest.timing;
    assert.equal(m.attempts, 2);
    assert.equal(m.viewCalls, 1);
    assert.equal(m.toolsRequested, 1);
    assert.equal(calls, 1);
    assert.equal(fixture.requests.length, 2);
    assert.ok(m.firstOutputMs <= m.viewStreamMs && m.viewStreamMs <= m.viewCallMs);
    assert.ok(m.firstOutputWaitMs >= 0 && m.firstOutputWaitMs <= m.firstOutputMs);
    assert.equal(m.acceptedViewStreamMs, m.viewStreamMs);
    assert.ok(m.acceptedViewStreamMs <= m.acceptedViewLastDeltaMs && m.acceptedViewLastDeltaMs <= m.acceptedViewCallMs);
    assert.ok(m.viewCallMs <= m.viewReceiptMs && m.viewReceiptMs <= m.firstTextMs && m.firstTextMs <= m.turnMs);
    assert.ok(snapshot.displayMatch);
    assert.equal(m.viewsAccepted, 1);
    assert.equal(m.viewOverLimit, undefined);
    assert.doesNotMatch(JSON.stringify(m), /oninput|示意|fixture|show_view|private|session|drag|call_lookup/);
  });
  await fixture.withSession(true, async agent => {
    const records = agent.session.snapshotEvents();
    const shown = records.filter(r => r.type === 'tool/call' && r.data.name === 'show_view');
    assert.equal(shown.length, 1);
    const payload = JSON.parse(shown[0].data.arguments);
    assert.deepEqual(payload.view, view);
    assert.deepEqual(checkShownView(payload.title, payload.view).view, view);
    const answer = records.find(r => r.type === 'tool/result' && r.data.message.toolCallId === shown[0].data.callId);
    assert.equal(answer.data.message.content[0].text, 'The view is on screen.');
  });
});

for (const [name, editEvents, editOutput] of [
  ['call id contains the adapter separator', null, output => { output[1].call_id = 'call_lookup|foreign'; }],
  ['item id contains the adapter separator', null, output => { output[1].id = 'fc_lookup|foreign'; }],
  ['conflicting terminal error', events => { events.at(-1).response.error = { message: 'FF-QA-private' }; }],
  ['incomplete details on a completed tool', events => {
    events.at(-1).response.incomplete_details = { reason: 'max_output_tokens' };
  }],
  ['terminal changes tool position', events => { events.at(-1).response.output.reverse(); }],
  ['incomplete without status', events => {
    events.at(-1).type = 'response.incomplete';
    delete events.at(-1).response.status;
  }],
  ['non-finite JSON number', null, output => { output[1].arguments = '{"value":1e999}'; }],
  ['missing terminal output', events => { delete events.at(-1).response.output; }],
  ['non-array terminal output', events => { events.at(-1).response.output = {}; }],
  ['terminal from another response', events => { events.at(-1).response.id = 'resp_mixed'; }],
  ['delta from another response', events => { events.at(-3).response_id = 'resp_mixed'; }],
  ['conflicting terminal status', events => { events.at(-1).response.status = 'in_progress'; }],
  ['incomplete event with completed status', events => { events.at(-1).type = 'response.incomplete'; }],
  ['orphan argument slot', events => {
    events.splice(-1, 0, { type: 'response.function_call_arguments.delta', output_index: 9, item_id: 'fc_extra', delta: '{}' });
  }],
  ['message claims tool slot', events => {
    events.splice(-4, 0, { type: 'response.output_item.added', output_index: 1, item: { type: 'message', id: 'msg_other' } });
  }],
  ['missing item arguments allow a different delta', events => {
    events.at(-3).delta = '{"which":"FF-QA-private"}';
    events.at(-2).item = { ...events.at(-2).item };
    delete events.at(-2).item.arguments;
  }],
  ['missing terminal arguments', (events, output) => {
    events.at(-1).response.output = [output[0], { ...output[1], arguments: undefined }];
  }],
  ['array arguments', null, output => { output[1].arguments = '[]'; }],
  ['null arguments', null, output => { output[1].arguments = 'null'; }],
  ['text after terminal', events => { events.push({ ...events[3] }); }],
  ['duplicate terminal', events => { events.push(events.at(-1)); }],
  ['byte-identical replay', events => {
    const done = events.at(-2);
    done.sequence_number = events.length - 2;
    events.splice(-1, 0, done);
  }],
  ['terminal drops the tool', (events, output) => { events.at(-1).response.output = [output[0]]; }],
  ['added missing id but done and terminal disagree', events => {
    delete events.at(-4).item.id;
    const response = events.at(-1).response;
    response.output = [response.output[0], { ...events.at(-2).item, id: 'fc_other' }];
  }],
  ['added missing id but delta and done disagree', events => {
    delete events.at(-4).item.id;
    events.at(-3).item_id = 'fc_other';
  }],
  ['repeated id after sparse added', events => { delete events.at(-7).item.id; },
    output => output.push({ ...output[1], call_id: 'call_other' })],
  ['known argument id in an unrelated slot', events => { events.at(-3).output_index = 42; }],
  ['reused message id', null, output => { output[1].id = output[0].id; }],
  ['terminal arguments disagree', (events, output) => {
    events.at(-1).response.output = [output[0], { ...output[1], arguments: '{"which":"B"}' }];
  }],
  ['argument completion disagrees with the item', events => {
    events.splice(-2, 0, { type: 'response.function_call_arguments.done', output_index: 1,
      item_id: 'fc_lookup', arguments: '{"which":"B"}' });
  }],
  ['argument completion conflicts without an added frame', events => {
    events.splice(-4, 2, { type: 'response.function_call_arguments.done', output_index: 1,
      item_id: 'fc_lookup', arguments: '{"which":"B"}' });
  }],
  ['argument delta after completed arguments', events => {
    events.splice(-2, 0,
      { type: 'response.function_call_arguments.done', output_index: 1, item_id: 'fc_lookup', arguments: '{}' },
      { type: 'response.function_call_arguments.delta', output_index: 1, item_id: 'fc_lookup', delta: 'FF-QA-private' });
  }],
  ['repeated argument completion', events => {
    const done = { type: 'response.function_call_arguments.done', output_index: 1, item_id: 'fc_lookup', arguments: '{}' };
    events.splice(-2, 0, done, done);
  }],
  ['changed tool namespace at item completion', events => {
    events.at(-4).item.namespace = 'books';
    events.at(-2).item = { ...events.at(-2).item, namespace: 'other' };
  }],
  ['changed tool namespace at response completion', (events, output) => {
    events.at(-4).item.namespace = 'books';
    events.at(-1).response.output = [output[0], { ...output[1], namespace: 'FF-QA-private' }];
  }],
  ['invalid namespace on the terminal tool', (events, output) => {
    events.at(-1).response.output = [output[0], { ...output[1], namespace: { name: 'FF-QA-private' } }];
  }],
  ['argument completion names another tool', events => {
    events.splice(-2, 0, { type: 'response.function_call_arguments.done', output_index: 1,
      item_id: 'fc_lookup', arguments: '{}', name: 'other' });
  }],
  ['custom input in a function slot', events => {
    events.splice(-2, 0, { type: 'response.custom_tool_call_input.done', output_index: 1,
      item_id: 'fc_lookup', input: '{}' });
  }],
  ['conflict in the second call of a batch', events => {
    events.splice(-2, 0, { type: 'response.function_call_arguments.done', output_index: 2,
      item_id: 'fc_other', arguments: '{"which":"B"}' });
  }, output => output.push({ ...output[1], id: 'fc_other', call_id: 'call_other' })],
  ['extra tool arriving after response completion', (events, output) => {
    events.push({ type: 'response.output_item.done', output_index: 2,
      item: { ...output[1], id: 'fc_other', call_id: 'call_other' } });
  }],
  ['duplicate done', events => events.splice(-1, 0, events.at(-2))],
  ['malformed final arguments', events => {
    events.splice(-2, 0, { type: 'response.function_call_arguments.done', output_index: 1,
      item_id: 'fc_lookup', arguments: { which: 'B' } });
  }],
  ['incomplete tool item', null, output => { output[1].status = 'incomplete'; }],
  ['truncated JSON on a completed call', null, output => { output[1].arguments = '{"which":"FF-QA-private"'; }],
  ['truncated JSON in a batch', null, output => output.push({
    ...output[1], id: 'fc_other', call_id: 'call_other', arguments: '{"which":"FF-QA-private"',
  })],
  ['incomplete tool only in final output', (events, output) => {
    events.at(-1).response.output = [output[0], { ...output[1], status: 'incomplete' }];
  }],
  ['incomplete tool only in item done', events => {
    events.at(-2).item = { ...events.at(-2).item, status: 'incomplete' };
  }],
  ['repeated call id', null, output => output.push({ ...output[1], id: 'fc_other' })],
  ['repeated item id', null, output => output.push({ ...output[1], call_id: 'call_other' })],
  ['missing call id', null, output => { delete output[1].call_id; }],
  ['changed call id', events => { events.at(-2).item = { ...events.at(-2).item, call_id: 'other' }; }],
  ['changed name', events => { events.at(-2).item = { ...events.at(-2).item, name: 'other' }; }],
  ['crossed argument ids', events => { events.at(-3).item_id = 'fc_other'; }],
  ['terminal mismatch', (events, output) => { events.at(-1).response.output = [output[0], { ...output[1], call_id: 'other' }]; }],
]) {
  test('ambiguous Responses calls never execute or damage resumable history: ' + name, { timeout: 12000 }, async t => {
  const fixture = await persistedFixture(t, { editEvents, editOutput });
    await fixture.withSession(false, async agent => {
      agent.followup(createUserMessage({ source: { kind: 'user' }, content: [text('查书')] }));
      await agent.whenIdle();
      assert.equal(fixture.calls, 0, 'no action from an ambiguous stream');
      assert.equal(fixture.requests.length, 1, 'ambiguous streams are not retried as network failures');
      const last = agent.session.snapshotEvents().at(-1);
      assert.equal(last.type, 'turn/end');
      assert.equal(last.data.reason.kind, 'error');
      assert.doesNotMatch(last.data.reason.error.message, /FF-QA-private/);
      assert.match(last.data.reason.error.message, /OpenAI Responses.*工具.*未执行/);
      assert.equal(fixture.requests[0].url, baseURL + '/responses');
    });
    await fixture.withSession(true, agent => fixture.follow(agent, '继续'));
    assert.equal(fixture.calls, 0);
    assert.ok(!fixture.requests.at(-1).body.input.some(item => item.type === 'function_call'));
  });
}

test('text-only Responses streams reject repeated or late frames without recording their payload', async () => {
  const { createResponsesContract } = await import('../runtime/responses-contract.mjs');
  const end = { type: 'response.completed', response: { id: 'r1', status: 'completed', output: [] } };
  for (const late of [end, { type: 'response.output_text.delta', delta: 'FF-QA-private' },
    { type: 'response.output_item.done', output_index: 0, item: { id: 'm', type: 'message' } }]) {
    const { observe } = createResponsesContract();
    observe(end);
    assert.throws(() => observe(late), error => {
      assert.match(error.message, /OpenAI Responses/);
      assert.doesNotMatch(error.message, /FF-QA-private/);
      return true;
    });
  }
});

test('custom tool input cannot be appended or closed twice after input.done', async () => {
  const { createResponsesContract } = await import('../runtime/responses-contract.mjs');
  const done = { type: 'response.custom_tool_call_input.done', output_index: 0, item_id: 'ctc_1', input: 'x' };
  for (const event of [done, { ...done, type: 'response.custom_tool_call_input.delta', delta: 'y' }]) {
    const { observe } = createResponsesContract();
    observe(done);
    assert.throws(() => observe(event), /OpenAI Responses.*未执行/);
  }
});

test('only unresolved tool ends wait for a terminal identity, even when the consumer runs first', async () => {
  const { createResponsesContract } = await import('../runtime/responses-contract.mjs');
  const { observe, project } = createResponsesContract();
  const a = { type: 'custom_tool_call', call_id: 'a', name: 'custom', input: '中文' };
  const b = { type: 'function_call', call_id: 'b', id: 'fc_b', name: 'lookup', arguments: '{}' };
  const end = (index, id, name) => ({ type: 'block-end', index, block: { type: 'tool-call', id, name, arguments: '{}' } });
  observe({ type: 'response.output_item.done', output_index: 0, item: a });
  const pending = end(0, 'a|undefined', a.name);
  assert.deepEqual([...project(pending)], []);
  const textChunk = { type: 'text-delta', index: 2, text: '继续' };
  assert.deepEqual([...project(textChunk)], [textChunk]);
  observe({ type: 'response.output_item.done', output_index: 1, item: b });
  const known = end(1, 'b|fc_b', b.name);
  assert.deepEqual([...project(known)], [known]);
  observe({ type: 'response.completed', response: { status: 'completed', output: [
    { ...a, id: 'ctc_a', namespace: 'tools' }, b,
  ] } });
  const usage = { type: 'usage', usage: {} };
  assert.deepEqual([...project(usage)], [end(0, 'a|ctc_a', a.name), usage]);
  const finish = { type: 'finish', replayState: { blocks: [{ type: 'tool-call' }, { type: 'tool-call' }] } };
  const projected = [...project(finish)];
  assert.equal(projected.length, 1);
  assert.deepEqual(projected[0].replayState.blocks, [{ type: 'tool-call', namespace: 'tools' }, { type: 'tool-call' }]);
  assert.equal(pending.block.id, 'a|undefined');
  assert.equal(finish.replayState.blocks[0].namespace, undefined);
});

test('consistent custom input and Unicode argument objects survive a sparse stream', async () => {
  const { createResponsesContract } = await import('../runtime/responses-contract.mjs');
  const { observe } = createResponsesContract();
  const output = [
    { type: 'custom_tool_call', id: 'ctc_1', call_id: 'c1', name: 'custom', input: 'a + b\n中文🧮' },
    { type: 'function_call', id: 'fc_2', call_id: 'c2', name: 'lookup', arguments: '{"式":"∑","nested":[{"b":2,"a":1}]}' },
  ];
  observe({ type: 'response.created', response: { id: 'resp_1' } });
  observe({ type: 'response.custom_tool_call_input.done', output_index: 0, item_id: 'ctc_1', input: output[0].input });
  observe({ type: 'response.output_item.done', output_index: 1, item: output[1], response_id: 'resp_1' });
  observe({ type: 'response.output_item.done', output_index: 0, item: output[0] });
  observe({ type: 'response.completed', response: { id: 'resp_1', status: 'completed', output: [
    output[0], { ...output[1], arguments: '{ "nested": [ { "a": 1, "b": 2 } ], "式": "∑" }' },
  ] } });
});

test('Responses token exhaustion retains the length stop and executes no partial tool', async t => {
  const fixture = await persistedFixture(t, { editOutput: output => { output[1].arguments = '{"which":'; }, editEvents: events => {
    events.at(-2).item.status = 'incomplete';
    events.at(-1).type = 'response.incomplete';
    events.at(-1).response.status = 'incomplete';
    events.at(-1).response.incomplete_details = { reason: 'max_output_tokens' };
  } });
  await fixture.withSession(false, async agent => {
    agent.followup(createUserMessage({ source: { kind: 'user' }, content: [text('查书')] }));
    await agent.whenIdle();
    assert.equal(fixture.calls, 0);
    assert.equal(fixture.requests.length, 1);
    assert.equal(agent.session.snapshotEvents().at(-1).data.reason.kind, 'max-tokens');
  });
});

test('two distinct Responses calls to the same tool run once each, including done-only items', async t => {
  const fixture = await persistedFixture(t, {
    editOutput: output => output.push({ ...output[1], id: 'fc_other', call_id: 'call_other' }),
    editEvents: events => {
      for (let i = events.length - 1; i >= 0; --i) {
        if (events[i].output_index === 2 && events[i].type !== 'response.output_item.done') events.splice(i, 1);
      }
    },
  });
  await fixture.withSession(false, agent => fixture.follow(agent, '查两次'));
  await fixture.withSession(true, agent => fixture.follow(agent, '继续'));
  assert.equal(fixture.calls, 2);
  for (const request of fixture.requests.slice(1)) {
    const ids = type => request.body.input.filter(item => item.type === type).map(item => item.call_id).sort();
    assert.deepEqual(ids('function_call'), ['call_lookup', 'call_other']);
    assert.deepEqual(ids('function_call_output'), ids('function_call'));
  }
});

test('Responses accepts matching final arguments without an added frame', async t => {
  const fixture = await persistedFixture(t, { editEvents: events => {
    events.splice(-4, 2, { type: 'response.function_call_arguments.done', output_index: 1,
      item_id: 'fc_lookup', arguments: '{}' });
  } });
  await fixture.withSession(false, agent => fixture.follow(agent, '查书'));
  assert.equal(fixture.calls, 1);
});

test('Responses accepts a late item id and equivalent terminal arguments', { timeout: 12000 }, async t => {
  const fixture = await persistedFixture(t, {
    editOutput: output => { output[1].arguments = '{"a":1,"b":{"c":3,"d":4}}'; },
    editEvents: (events, output) => {
      delete events.at(-4).item.id;
      events.splice(-2, 0, { type: 'response.function_call_arguments.done', output_index: 1,
        item_id: 'fc_lookup', arguments: '{"b":{"d":4, "c":3},"a":1}' });
      events.at(-1).response.output = [output[0], {
        ...output[1], arguments: '{ "b": { "d":4, "c":3 }, "a":1 }',
      }];
    },
  });
  await fixture.withSession(false, agent => fixture.follow(agent, '查书'));
  await fixture.withSession(true, agent => fixture.follow(agent, '继续'));
  assert.equal(fixture.calls, 1);
  for (const { body } of fixture.requests.slice(1)) {
    assert.equal(body.input.find(i => i.type === 'function_call').id, 'fc_lookup');
    assert.equal(body.input.find(i => i.type === 'function_call_output').call_id, 'call_lookup');
  }
});

for (const itemId of ['fc_lookup', undefined]) {
  test('Responses persists a clean tool identity when an item id is ' + (itemId ? 'terminal-only' : 'absent'), async t => {
    const fixture = await persistedFixture(t, { editEvents: (events, output) => {
      delete events.at(-4).item.id;
      delete events.at(-3).item_id;
      events.at(-2).item = { ...output[1], id: undefined };
      events.at(-1).response.output = [output[0], { ...output[1], id: itemId, namespace: 'books' }];
    } });
    await fixture.withSession(false, agent => fixture.follow(agent, '查书'));
    await fixture.withSession(true, async agent => {
      const { data } = agent.session.snapshotEvents().find(e => e.type === 'assistant/message');
      const assembler = new BlockAssembler();
      for (const { chunk } of expandAssistantStream(data.stream)) {
        if (chunk.type === 'tool-call-delta') assert.doesNotMatch(chunk.id, /\|(undefined|null)$/);
        assembler.push(chunk);
      }
      assert.deepEqual(assembler.blocks(), data.message.content);
      assert.deepEqual(assembler.replayState, data.message.source.replayState);
      assert.equal(data.message.content.find(i => i.type === 'tool-call').id, itemId ? 'call_lookup|fc_lookup' : 'call_lookup');
      await fixture.follow(agent, '继续');
    });
    assert.equal(fixture.calls, 1);
    for (const { body } of fixture.requests.slice(1)) {
      const call = body.input.find(i => i.type === 'function_call');
      assert.deepEqual([call.call_id, call.id, call.namespace], ['call_lookup', itemId, 'books']);
      assert.equal(body.input.find(i => i.type === 'function_call_output').call_id, 'call_lookup');
    }
  });
}

test('Responses replays terminal identities by call id when tools start in reverse order', async t => {
  const fixture = await persistedFixture(t, {
    editOutput: output => output.push({ ...output[1], id: 'fc_other', call_id: 'call_other' }),
    editEvents: (events, output) => {
      const offset = events.findIndex(e => e.output_index === 1);
      const [openA, deltaA, doneA, openB, deltaB, doneB] = events.splice(offset, 6);
      delete openA.item.id;
      delete deltaA.item_id;
      doneA.item = { ...doneA.item, id: undefined };
      events.splice(offset, 0, openB, openA, deltaA, deltaB, doneA, doneB);
      events.at(-1).response.output = [output[0], { ...output[1], namespace: 'books' }, { ...output[2], namespace: 'papers' }];
    },
  });
  await fixture.withSession(false, agent => fixture.follow(agent, '查两次'));
  await fixture.withSession(true, agent => fixture.follow(agent, '继续'));
  assert.equal(fixture.calls, 2);
  for (const { body } of fixture.requests.slice(1)) {
    const calls = body.input.filter(i => i.type === 'function_call').map(i => [i.call_id, i.id, i.namespace]);
    assert.deepEqual(calls.sort(), [['call_lookup', 'fc_lookup', 'books'], ['call_other', 'fc_other', 'papers']]);
  }
});

test('two distinct Responses calls may interleave and finish in reverse order', { timeout: 12000 }, async t => {
  const fixture = await persistedFixture(t, {
    editOutput: output => output.push({ ...output[1], id: 'fc_other', call_id: 'call_other' }),
    editEvents: events => {
      const offset = events.findIndex(e => e.output_index === 1);
      const [openA, deltaA, doneA, openB, deltaB, doneB] = events.splice(offset, 6);
      events.splice(offset, 0, openA, openB, deltaA, deltaB, doneB, doneA);
    },
  });
  await fixture.withSession(false, agent => fixture.follow(agent, '同时查两次'));
  await fixture.withSession(true, agent => fixture.follow(agent, '继续'));
  assert.equal(fixture.calls, 2);
  for (const { url, body } of fixture.requests) {
    assert.equal(url, baseURL + '/responses');
    assert.equal(body.stream, true);
    assert.equal(body.reasoning.effort, 'high');
  }
  for (const { body } of fixture.requests.slice(1)) {
    const ids = type => body.input.filter(item => item.type === type).map(item => item.call_id).sort();
    assert.deepEqual(ids('function_call'), ['call_lookup', 'call_other']);
    assert.deepEqual(ids('function_call_output'), ids('function_call'));
  }
});

test('Responses phase survives sparse native events by message id only', async t => {
  for (const source of ['added', 'terminal', 'none', 'different id']) await t.test(source, async t => {
    const fixture = await persistedFixture(t, { editEvents: (events, output) => {
      for (const e of events) {
        if (e.item?.type === 'message' && !(source === 'added' && e.type.endsWith('.added'))) {
          e.item = { ...e.item, phase: undefined };
        }
      }
      events.at(-1).response.output = [
        { ...output[0], id: source === 'different id' ? 'msg_other' : output[0].id,
          phase: ['terminal', 'different id'].includes(source) ? 'commentary' : undefined }, output[1],
      ];
    } });
    await fixture.withSession(false, agent => fixture.follow(agent, '查书'));
    await fixture.withSession(true, agent => fixture.follow(agent, '继续'));
    assert.equal(fixture.calls, 1);
    for (const request of fixture.requests.slice(1)) {
      const item = request.body.input.find(item => item.role === 'assistant');
      assert.equal(item.phase, ['added', 'terminal'].includes(source) ? 'commentary' : undefined);
    }
  });
});

test('Responses retains native history and tool pairing across disk resume and explicit model changes', { timeout: 12000 }, async (t) => {
  const fixture = await persistedFixture(t, { editEvents: (events, output) => {
    delete events.at(-4).item.id;
    events.at(-1).response.output = [output[0], { ...output[1], namespace: 'books' }];
  } });
  const { withSession, follow, requests, issued } = fixture;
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

  assert.equal(fixture.calls, 1, 'replaying a tool result must not execute the tool again');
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
    assert.equal(call.namespace, body.model === original.model ? 'books' : undefined);
    if (body.model === original.model) {
      assert.equal(call.id, 'fc_lookup');
      assert.equal(call.call_id, 'call_lookup');
      assert.equal(note.phase, 'commentary');
      assert.equal(answer.phase, 'final_answer');
      if (index === 4) assert.equal(input[6].phase, 'final_answer');
    }
  }
});

test('learning memory follows the current setting and revision, not persisted hidden notes', { timeout: 12000 }, async (t) => {
  const fixture = await persistedFixture(t, { learning: true });
  const { withSession, follow, post, requests, kinds } = fixture;
  const old = '学习偏好-X7341', updated = '学习偏好-Y2914';
  let id;
  await withSession(false, async (agent) => {
    await post('data.import', { data: {
      format: 'dsh-learning-export', version: 2, collections: [], includesMemoryEvidence: true,
      memories: [{ content: old, category: 'preference', source: 'user', tier: 'L2', confidence: 1,
        evidence: ['private-evidence-891'], createdAt: 42, updatedAt: 42 }],
    } });
    [{ id }] = await post('memories.list');
    await post('sessions.setMode', { sessionId: agent.session.id, mode: 'qa' });
    await follow(agent, '请查书');
    await post('settings.update', { injectMemories: false });
  });
  await withSession(true, async (agent) => {
    assert.equal((await post('settings.get')).injectMemories, false);
    const memory = await post('memories.get', { id });
    assert.equal(memory.content, old);
    assert.equal(memory.source, 'user');
    assert.deepEqual(memory.evidence, ['private-evidence-891']);
    await follow(agent, '请解释');
    await post('memories.update', { id, content: updated });
    await post('settings.update', { injectMemories: true });
  });
  await withSession(true, async (agent) => {
    await follow(agent, '请补充');
    await post('memories.delete', { id });
  });
  await withSession(true, async (agent) => {
    await follow(agent, '请继续，原句是 ' + old);
    // Request projection must not erase or replace the local event log.
    const notes = agent.session.deriveMessages().filter((m) => m.source?.kind === 'learning-context');
    assert.ok(notes[0].content[0].text.includes(old));
    assert.ok(notes[2].content[0].text.includes(updated));
  });
  assert.equal(fixture.calls, 1);
  for (const { body } of requests) {
    const wire = JSON.stringify(body.input);
    assert.match(wire, /learning-qa/);
    assert.match(wire, /请查书/);
    assert.doesNotMatch(JSON.stringify(body), /private-evidence-891/);
  }
  assert.deepEqual(requests.map(({ body }) => [old, updated].map((s) => JSON.stringify(body).split(s).length - 1)),
    [[1, 0], [1, 0], [0, 0], [0, 1], [1, 0]], 'only current memory or explicit user text may be sent');
  assert.ok(JSON.stringify(requests.at(-1).body.input).includes('请继续，原句是 ' + old));
  assert.deepEqual(kinds, requests.map(() => ['conversation', true]), 'preserve the upstream AgentLoop identity');
});

for (const [change, next] of [
  ['off-on', '学习偏好-Q1385'], ['update', '学习偏好-F7721'], ['delete', null], ['clear', null], ['leave', null],
]) {
  test('learning memory during a tool round: ' + change, { timeout: 12000 }, async (t) => {
    const before = '学习偏好-Q1385';
    let id, sessionId;
    const { withSession, follow, post, requests } = await persistedFixture(t, {
      learning: true,
      async onLookup(call) {
        if (change === 'off-on') {
          await call('settings.update', { injectMemories: false });
          await call('settings.update', { injectMemories: true }); // no new learner turn yet
        } else if (change === 'leave') {
          assert.equal(await call('sessions.setMode', { sessionId, mode: null }), null);
        } else await call('memories.' + change, { id, content: next });
      },
    });
    await withSession(false, async (agent) => {
      ({ id } = await post('memories.create', { content: before }));
      sessionId = agent.session.id;
      await post('sessions.setMode', { sessionId, mode: 'qa' });
      await follow(agent, '请查书');
      await follow(agent, '请解释');
    });
    const wire = requests.map(({ body }) => JSON.stringify(body.input));
    assert.deepEqual(wire.map((input) => input.match(/学习偏好-[A-Z][0-9]+/g) ?? []), [[before], [], next ? [next] : []]);
    assert.match(wire[1], /查得的资料/);
    assert.match(wire[1], /learning-qa/);
  });
}

test('revocation is scoped to successful writes and exact learning snapshots', async (t) => {
  const { LearningStore } = await import('../plugins/learning/store.mjs');
  const { noteMessage } = await import('../plugins/learning/modes.mjs');
  const { admitLearningNote, projectLearningMemory } = await import('../runtime/learning-memory.mjs');
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const { id } = store.createMemory({ content: 'synthetic' });
  const signal = new AbortController().signal;
  const note = noteMessage([{ name: 'learning-mode', text: 'mode' }, { name: 'learning-memory', text: 'synthetic' }]);
  const user = createUserMessage({ source: { kind: 'user' }, content: note.content });
  const ambiguous = { ...note, content: [text('someone wrote synthetic')] };
  const request = { signal, messages: [user, note, ambiguous] };
  admitLearningNote(signal, note, store.memoryGrant());
  assert.equal(projectLearningMemory({ ...request, purpose: 'compaction' }).messages[1].content[0].text, 'mode');
  assert.throws(() => store.deleteMemory({ id: id + 1 }), { kind: 'not-found' });
  assert.throws(() => store.transaction(() => {
    store.updateMemory({ id, content: 'not committed' });
    throw new Error('rolling back');
  }), /rolling back/);
  store.updateSettings({ researchWeb: false });
  assert.equal(projectLearningMemory(request), request);
  store.close();
  const { messages } = projectLearningMemory(request);
  assert.equal(messages[0], user);
  assert.equal(messages[2], ambiguous);
  assert.deepEqual(messages[1].source.sections, [{ name: 'learning-mode', text: 'mode' }]);
  assert.deepEqual(messages[1].content, [text('mode')]);
  assert.equal(note.source.sections.length, 2);
});

test('background completion still reaches the normal learning chat without injecting memories', { timeout: 12000 }, async (t) => {
  const { withSession, post, follow, requests } = await persistedFixture(t, { learning: true });
  const hidden = '合成记忆-notice-6532';
  await withSession(false, async (agent) => {
    await post('memories.create', { content: hidden });
    await post('sessions.setMode', { sessionId: agent.session.id, mode: 'qa' });
    await follow(agent, '任务完成测试', { kind: 'tool-jobs', form: 'notice', summary: 'Synthetic result ready' });
    await follow(agent, '我接着学习');
    assert.equal(agent.session.deriveMessages().filter(({ source }) => source?.kind === 'learning-context'
      && source.sections.some(({ name }) => name === 'learning-memory')).length, 1);
  });
  assert.match(JSON.stringify(requests[0].body.input), /任务完成测试/);
  assert.match(JSON.stringify(requests[0].body.input), /learning-qa/);
  assert.deepEqual(requests.map(({ body }) => JSON.stringify(body.input).includes(hidden)), [false, false, true]);
});

if (globalThis.fireflyFixtureMismatch === 'dsh-llm') test('an unmatched LLM package refuses unsafe summaries but normal chat still works', { timeout: 12000 }, async (t) => {
  const { withSession, post, follow, requests } = await persistedFixture(t, { learning: true, compaction: true });
  const hidden = '合成记忆-compiled-1755';
  await withSession(false, async (agent) => {
    await post('memories.create', { content: hidden });
    await post('sessions.setMode', { sessionId: agent.session.id, mode: 'qa' });
    await follow(agent, '现在学习');
    await post('settings.update', { injectMemories: false });
  });
  await withSession(true, async (agent, compaction) => {
    const seq = agent.session.surface.replaceGeneration;
    await assert.rejects(async () => compaction.compactNow(agent, new AbortController().signal),
      (error) => /Firefly cannot safely compact this conversation/.test(error.cause?.message));
    assert.equal(requests.length, 2, 'the refused summary did not call a provider');
    assert.equal(agent.session.surface.replaceGeneration, seq, 'the refusal left history unmodified');
    await follow(agent, '我要继续这门课');
    assert.ok(!JSON.stringify(requests[2].body).includes(hidden));
  });
  await withSession(false, async (agent, compaction) => {
    await follow(agent, '普通原句'.repeat(250));
    const result = await compaction.compactNow(agent, new AbortController().signal);
    assert.ok(result?.shadowedSeqs.length);
  }, 'unmatched-llm-clean');
  assert.equal(requests.length, 5);
  assert.match(JSON.stringify(requests[4].body), /普通原句/);
});

if (globalThis.fireflyFixtureMismatch === 'both') test('two unmatched packages refuse only contaminated requests', { timeout: 12000 }, async (t) => {
  const { withSession, post, follow, requests } = await persistedFixture(t, { learning: true });
  const hidden = '合成记忆-dual-3975';
  await withSession(false, async (agent) => {
    await post('memories.create', { content: hidden });
    await post('sessions.setMode', { sessionId: agent.session.id, mode: 'qa' });
    await follow(agent, '请查书');
    await post('settings.update', { injectMemories: false });
  });
  assert.equal(requests.length, 2);
  assert.ok(requests.every(({ body }) => JSON.stringify(body).includes(hidden)));
  await withSession(true, async (agent) => {
    agent.followup(createUserMessage({ source: { kind: 'user' }, content: [text('这个请求需要兼容性提示')] }));
    await agent.whenIdle();
    const last = agent.session.snapshotEvents().at(-1);
    assert.equal(last.type, 'turn/end');
    assert.equal(last.data.reason.kind, 'error');
    assert.match(last.data.reason.error.message, /Update the Firefly engine or start a new conversation/);
    assert.ok(agent.session.deriveMessages().some((m) => m.source?.kind === 'learning-context' &&
      m.content[0]?.text.includes(hidden)), 'the local history still exists');
    assert.equal(requests.length, 2, 'refusal happens before adapter side effects');
  });
  await withSession(false, (agent) => follow(agent, '无隐藏资料的新聊天 ' + hidden), 'dual-clean');
  assert.match(JSON.stringify(requests[2].body.input), /无隐藏资料的新聊天/);
});

test('manual compaction omits saved hidden memory while preserving explicit user text and the mode', { timeout: 12000 }, async (t) => {
  const { withSession, post, follow, requests } = await persistedFixture(t, { learning: true, compaction: true });
  const hidden = '合成记忆-compact-5132', direct = '明确说过-direct-1605';
  let memoryId;
  await withSession(false, async (agent) => {
    ({ id: memoryId } = await post('memories.create', { content: hidden }));
    await post('sessions.setMode', { sessionId: agent.session.id, mode: 'qa' });
    await follow(agent, direct);
    await follow(agent, '请继续查书');
    await post('settings.update', { injectMemories: false });
  });
  await withSession(true, async (agent, compaction) => {
    assert.equal((await post('settings.get')).injectMemories, false);
    await assert.rejects(async () => compaction.compactNow(agent, AbortSignal.abort()), { name: 'AbortError' });
    assert.equal(requests.length, 3, 'cancellation does not call the model');
    const result = await compaction.compactNow(agent, new AbortController().signal);
    assert.ok(result?.shadowedSeqs.length > 0);
    // Original events are still available locally even after DSH wraps the summary.
    const stored = agent.session.snapshotEvents().filter(({ type, data }) => type === 'user/message'
      && data.source?.kind === 'learning-context' && data.content?.[0]?.text.includes(hidden));
    assert.equal(stored.length, 2);
    await post('memories.delete', { id: memoryId });
  });
  await withSession(true, async (agent) => {
    assert.match(JSON.stringify(agent.session.deriveMessages()), /待续事项/);
    await follow(agent, '恢复以后继续');
  });
  assert.equal(requests.length, 5);
  const wire = requests.map(({ body }) => JSON.stringify(body.input));
  assert.ok(wire[0].includes(hidden));
  assert.match(wire[3], /You are now acting as a compaction engine/);
  assert.ok(wire[3].includes(direct), 'the visible user history is still summarized');
  assert.match(wire[3], /learning-qa/);
  assert.ok(!wire[3].includes(hidden));
  assert.match(wire[4], /待续事项/);
  assert.ok(!wire[4].includes(hidden));
});

test('a concurrent memory deletion after SQLite selection cannot authorize that snapshot', { timeout: 12000 }, async (t) => {
  const { LearningStore } = await import('../plugins/learning/store.mjs');
  const { withSession, post, follow, requests } = await persistedFixture(t, { learning: true });
  const hidden = '合成记忆-selection-4321';
  const original = LearningStore.prototype.recentMemories;
  let writes = 0;
  t.mock.method(LearningStore.prototype, 'recentMemories', function (...args) {
    const result = original.apply(this, args);
    if (result.length && writes++ === 0) {
      const writer = new LearningStore(this.file);
      try { writer.deleteMemory({ id: result[0].id }); }
      finally { writer.close(); }
    }
    return result;
  });
  await withSession(false, async (agent) => {
    await post('memories.create', { content: hidden });
    await post('sessions.setMode', { sessionId: agent.session.id, mode: 'qa' });
    await follow(agent, '我想继续学习');
    assert.deepEqual(await post('memories.list'), []);
  });
  assert.equal(writes, 1);
  assert.equal(requests.length, 2); // lesson and tool follow-up both still run
  for (const { body } of requests) {
    const wire = JSON.stringify(body.input);
    assert.match(wire, /learning-qa/);
    assert.ok(!wire.includes(hidden));
  }
});

for (const [switchTo, admitted] of [['normal', [true, false, false]], ['quiz', [true, true, true]], ['qa', [true, true, true]]]) {
  test('an admitted Bot learner can switch its actual mode to ' + switchTo, { timeout: 12000 }, async (t) => {
    const { withSession, post, follow, requests } = await persistedFixture(t, { learning: true, switchTo });
    const hidden = '合成记忆-mode-3865';
    const bot = { kind: 'bot', id: 'fixture' };
    await withSession(false, async (agent) => {
      await post('memories.create', { content: hidden });
      await post('owners.set', { ...bot, mode: 'qa' });
      await follow(agent, '请切换学习方式');
      assert.equal((await post('owners.get', bot)).mode, switchTo === 'normal' ? null : switchTo);
      await follow(agent, '下一题');
    });
    assert.deepEqual(requests.map(({ body }) => JSON.stringify(body.input).includes(hidden)), admitted);
  });
}

for (const [packageName, pattern] of [
  ['dsh-agent-loop', 'learning memory follows|manual compaction omits'],
  ['dsh-llm', 'learning memory follows|an unmatched LLM package'],
  ['both', 'two unmatched packages'],
]) {
  test('pinned package byte mismatch has a safe fallback: ' + packageName, { timeout: 17000 }, async () => {
    // Register before the app's hash guard, modifying only the child loader's
    // in-memory bytes by a harmless comment. Neither installed package changes.
    const packages = packageName === 'both' ? ['dsh-agent-loop', 'dsh-llm'] : [packageName];
    const preload = [
      "import { registerHooks } from 'node:module';",
      "import assert from 'node:assert/strict';",
      'globalThis.fireflyFixtureMismatch = ' + JSON.stringify(packageName) + ';',
      'let loaded = 0;',
      'registerHooks({ load(url, context, next) {',
      '  const result = next(url, context);',
      "  if (!" + JSON.stringify(packages) + ".some(name => url.endsWith('/@deepseek-ai/' + name + '/lib/index.js'))) return result;",
      '  loaded++;',
      "  return { ...result, source: Buffer.from(result.source).toString() + '\\n// fixture byte mismatch\\n' };",
      '} });',
      "process.on('exit', () => assert.equal(loaded, " + packages.length + ", 'expected every configured unknown build'));",
    ].join('\n');
    const env = { ...process.env };
    delete env.NODE_TEST_CONTEXT;
    const { stdout } = await promisify(execFile)(process.execPath, [
      '--import', 'data:text/javascript,' + encodeURIComponent(preload), '--test', '--test-name-pattern=' + pattern,
      fileURLToPath(import.meta.url),
    ], { timeout: 15000, env });
    const count = packageName === 'both' ? 1 : 2;
    assert.match(stdout, new RegExp('ℹ tests ' + count));
    assert.match(stdout, new RegExp('ℹ pass ' + count));
  });
}

test('personal conversation omits the entire layout guide on the Responses wire, including after resume', async (t) => {
  const { withSession, follow, requests } = await persistedFixture(t, { learning: true, directReply: '我在。' });
  const id = 'layout-conversation';
  async function ask(resume, input, layout) {
    const before = requests.length;
    await withSession(resume, agent => follow(agent, input, { kind: 'user', rpcId: randomUUID() }), id);
    assert.equal(requests.length, before + 1);
    const { body } = requests.at(-1);
    assert.equal(body.model, original.model);
    assert.equal(body.reasoning.effort, original.reasoningEffort);
    assert.deepEqual(body.tools, requests[0].body.tools);
    const wire = JSON.stringify(body);
    assert.ok(wire.includes(input));
    assert.equal(wire.includes('firefly-view'), layout, input);
    assert.equal(wire.includes('可选排版'), layout, input);
  }
  await ask(false, '我有点难过，想和你说说话', false);
  await ask(true, '帮我比较年利率 3% 和 4% 的贷款月供', true);
  await ask(true, '晚安', false);
  await ask(true, '能把刚才的月供做成滑块吗？', true);
});

// Real middleware, SQLite preferences, DSH agent, Responses wire, streaming and
// JSONL replay. Only the transport is replaced. This never scores a live model.
test('layout reaches ordinary and all five learning modes once and survives Responses history', async (t) => {
  const examples = JSON.parse(readFileSync(new URL('./fixtures/intelligent-layout-examples.json', import.meta.url), 'utf8'));
  const card = JSON.stringify(examples.find(item => item.id === 'mortgage').card);
  const reply = '按初始条件，月供约 4216.04 元。\n\n```firefly-view\n' + card + '\n```\n\n可调整本金、利率和年限。';
  const fixture = await persistedFixture(t, {
    learning: true, directReply: reply,
    editEvents(events) {
      const index = events.findIndex(event => event.type === 'response.output_text.delta');
      assert.ok(index > 0);
      const delta = events[index];
      // Split inside a fence, a field and a formula, then verify the reassembled history.
      const offsets = [0, reply.indexOf('fly-view') + 2, reply.indexOf('slider') + 2, reply.indexOf('pmt') + 2, reply.length];
      events.splice(index, 1, ...offsets.slice(1).map((end, i) => ({ ...delta, delta: reply.slice(offsets[i], end) })));
    },
  });
  const { withSession, follow, requests, post } = fixture;
  const ask = '贷款100万元，年利率3%，分30年等额本息。我想看看改变这三个条件每月会差多少。';
  for (const mode of [null, 'qa', 'socratic', 'quiz', 'solve', 'mastery']) {
    const id = 'layout-' + (mode ?? 'ordinary');
    const before = requests.length;
    await withSession(false, async agent => {
      if (mode) await post('sessions.setMode', { sessionId: id, mode });
      await follow(agent, ask, { kind: 'user', rpcId: randomUUID() });
    }, id);
    assert.equal(requests.length, before + 1, id);
    const { body, url } = requests.at(-1);
    assert.equal(url, baseURL + '/responses');
    assert.equal(body.model, original.model);
    assert.equal(body.reasoning.effort, original.reasoningEffort);
    const wire = JSON.stringify(body);
    const guide = JSON.stringify(LAYOUT_GUIDE).slice(1, -1);
    assert.equal(wire.split(guide).length - 1, 1, id);
    assert.ok(wire.includes(ask));
    if (mode) assert.ok(JSON.stringify(body.input).includes('learning-' + mode), id);
    assert.equal(body.tools.some(tool => tool.name === 'firefly-view'), false);
    await withSession(true, async agent => {
      const assistant = agent.session.deriveMessages().filter(m => m.role === 'assistant');
      assert.equal(assistant.length, 1);
      assert.equal(assistant[0].content.filter(part => part.type === 'text').map(part => part.text).join(''), reply);
    }, id);
    assert.equal(requests.length, before + 1, 'history must not trigger an inference');
  }
  assert.equal(fixture.calls, 0, 'no tool or second inference is needed to present a local calculator');
  await withSession(false, async agent => {
    await post('chatPlugins.preferences.set', { key: 'intelligentLayout', enabled: false });
    await follow(agent, ask, { kind: 'user', rpcId: randomUUID() });
  }, 'layout-explicit-off');
  assert.equal(requests.length, 7);
  assert.ok(!JSON.stringify(requests.at(-1).body).includes('firefly-view'));
});
