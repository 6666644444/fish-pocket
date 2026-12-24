import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import AgentLoop from '@deepseek-ai/dsh-agent-loop';
import AgentService from '@deepseek-ai/dsh-agent';
import SessionService from '@deepseek-ai/dsh-session';
import SessionProjection from '@deepseek-ai/dsh-session-projection';
import SystemPrompt, { renderPrompt } from '@deepseek-ai/dsh-system-prompt';
import Tools, { defineTool } from '@deepseek-ai/dsh-tools';
import * as nativeExecutor from '@deepseek-ai/dsh-tool-executor-native';
import { LlmAdapter, LlmRuntime, createUserMessage } from '@deepseek-ai/dsh-llm';
import { checkShownView, hasInputs, resolve, viewScope } from 'deep-view/core';
import { setCall } from '../plugins/ios-call/index.mjs';
import { TeamIndex } from '../plugins/learning/dsbot.mjs';
import { chatPluginPreferences, installChatPluginPolicies, setChatPluginPreference, setTonePreference } from '../plugins/learning/chat-plugin-policy.mjs';
import { LAYOUT_GUIDE } from '../plugins/learning/layout-guide.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';

const input = (overrides) => createUserMessage({
  source: { kind: 'user', rpcId: randomUUID(), ...overrides }, content: [{ type: 'text', text: 'Compare' }],
});
const flag = (store, enabled) => setChatPluginPreference(store, { key: 'intelligentLayout', enabled });
const layoutName = 'firefly:intelligent-layout';

test('layout fixture examples stay bounded, declarative and readable without a model call', () => {
  const examples = JSON.parse(fs.readFileSync(new URL('./fixtures/intelligent-layout-examples.json', import.meta.url), 'utf8'));
  assert.deepEqual(examples.map(({ id }) => id), ['quantity', 'trend', 'mortgage', 'motion', 'choice', 'diagram']);
  for (const { id, card } of examples) {
    assert.equal(card.version, 1, id);
    assert.ok(typeof card.fallback === 'string' && card.fallback.length > 0, id);
    assert.ok(Buffer.byteLength(JSON.stringify(card), 'utf8') < 12_288, id);
    assert.equal(new RegExp('<script|javascript:|https?://', 'i').test(JSON.stringify(card)), false, id);
  }
});

async function fixture(t, withLoop = false) {
  const ctx = new Context();
  const store = new LearningStore(':memory:');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'layout-'));
  const file = path.join(dir, 'state.json');
  fs.writeFileSync(file, JSON.stringify({
    bots: { bird: { sessionId: 'private', segments: ['old'], tasks: [{ sessionId: 'background' }] } },
    rooms: { group: { sessions: { bird: 'member' } } },
  }));
  const team = new TeamIndex(() => file);
  const mounted = [];
  t.after(async () => {
    for (const fiber of mounted.reverse()) await fiber.dispose();
    store.close();
    fs.rmSync(dir, { recursive: true, force: true });
  });
  const mount = async (plugin, config) => {
    const fiber = ctx.plugin(plugin, config);
    mounted.push(fiber);
    await fiber;
  };
  if (withLoop) for (const plugin of [SessionProjection, SessionService, AgentService]) await mount(plugin);
  for (const plugin of [SystemPrompt, Tools, nativeExecutor, LlmRuntime]) await mount(plugin);
  const calls = [];
  await mount({ inject: ['llm', 'tools', 'systemPrompt'], apply(scope) {
    installChatPluginPolicies(scope, () => store, team, {
      isHeartbeatEngineSession: (agent) => agent.session.id === 'heartbeat',
      isFishSession: (id) => id === 'standalone',
    });
    scope.systemPrompt.section({ name: 'baseline', order: 1, text: 'Original persona' });
    scope.tools.register(defineTool({
      name: 'original_tool', description: 'Unchanged', parameters: {}, output: { schema: { type: 'string' } },
      execute: () => 'ok',
    }));
    scope.llm.registerAdapter(['fixture'], new class extends LlmAdapter {
      async *stream(request) {
        calls.push(request);
        yield { type: 'text-delta', index: 0, text: 'A reply' };
        yield { type: 'finish', reason: { kind: 'stop' } };
      }
    }());
  } });
  if (withLoop) await mount(AgentLoop, { agents: [] });
  return { ctx, store, file, calls };
}

test('real DSH loop: the default adds only the static layout section; single inference, same model and tools', async (t) => {
  const { ctx, store, calls } = await fixture(t, true);
  const ask = async (agent, source) => {
    const before = calls.length;
    agent.followup(input(source));
    await agent.whenIdle();
    assert.equal(calls.length, before + 1);
    const { messages, tools, provider, model } = calls.at(-1);
    assert.equal(provider, 'fixture');
    assert.equal(model, 'fixture-model');
    assert.deepEqual(tools.map(({ name }) => name), ['original_tool']);
    assert.deepEqual(tools, calls[0].tools);
    const prompts = messages.filter(m => m.role === 'system').flatMap(m => m.content.map(part => part.text));
    return prompts.join('\n');
  };
  const create = (id) => ctx.get('agentLoop').create(id, { provider: 'fixture', model: 'fixture-model', maxTokens: 256 }, { cwd: process.cwd() });
  const ordinary = await create('ordinary');
  assert.equal(chatPluginPreferences(store).intelligentLayout, true);
  assert.equal(store.db.prepare("SELECT value FROM meta WHERE key = 'chat_plugin_option:intelligentLayout'").get(), undefined);
  assert.equal(setChatPluginPreference(store, { key: 'intelligentLayout', enabled: false }).intelligentLayout, false);
  const original = await ask(ordinary);
  assert.equal(original, 'You are an AI agent powered by DeepSeek Harness.\n\nOriginal persona');
  assert.equal(flag(store, true).intelligentLayout, true);
  const enabled = await ask(ordinary);
  assert.ok(enabled.startsWith(original + '\n\n'));
  assert.equal(enabled.split('```firefly-view').length - 1, 1);
  assert.ok(Buffer.byteLength(enabled) < 3000, 'keep the stable instruction prefix small');
  for (const limit of ['children≤12', 'fallback≤768字节', '合计≤256', '每条曲线计81点']) {
    assert.ok(enabled.includes(limit), 'missing native layout limit: ' + limit);
  }
  const example = JSON.parse(enabled.match(/```firefly-view\n(.*?)\n```/)[1]);
  assert.equal(example.version, 1);
  assert.ok(example.fallback);
  const checked = checkShownView('', example.root);
  assert.deepEqual(checked.view, example.root);
  assert.equal(checked.interactive, false, 'no answer or submit actions');
  assert.equal(hasInputs(checked.view), true);
  const metric = checked.view.children[1].value;
  assert.equal(resolve(metric, viewScope(checked.view)), 10);
  assert.equal(resolve(metric, viewScope(checked.view, { n: 3 })), 15);
  assert.equal(await ask(ordinary), enabled, 'the active prompt stays stable across turns');
  assert.equal(await ask(await create('private')), enabled);
  assert.equal(await ask(await create('member')), original);
  assert.equal(await ask(ordinary, { rpcId: 'im:qq:1' }), original);
  assert.equal(flag(store, false).intelligentLayout, false);
  assert.equal(await ask(ordinary), original);
});

test('optional layout describes presentation only, never a prose style or answer order', () => {
  assert.doesNotMatch(LAYOUT_GUIDE, /简问直答|先给要点|先给结论|结论先行|长文用|比较用表格|时序用时间线|趋势或占比用图/);
  assert.match(LAYOUT_GUIDE, /可选.*排版/);
  assert.match(LAYOUT_GUIDE, /闲聊.*陪伴.*创作.*不适用/);
  assert.match(LAYOUT_GUIDE, /不改变.*语气.*详略.*顺序/);
  assert.ok(Buffer.byteLength(LAYOUT_GUIDE) <= 2876, 'do not grow the cached guide');
});

test('layout on/off preserves private Bot voice, flavor, memory and one-shot mood through admission', async (t) => {
  const { ctx, store } = await fixture(t);
  const agent = { session: { id: 'private', header: { cwd: '/home/dsh/work' } } };
  const bot = { kind: 'bot', id: 'bird' };
  ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, text: 'Original voice' });
  ctx.systemPrompt.section({ name: 'fish-tone:flavor', order: 930, text: 'Original flavor' });
  ctx.systemPrompt.context({ name: 'memory', order: 850, text: () => 'Original memory' });
  let pending = false, turn = 0;
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => {
    if (!pending) return '';
    pending = false;
    return 'Original mood';
  } });
  async function admit(enabled, text) {
    flag(store, enabled);
    pending = true;
    const message = createUserMessage({ source: { kind: 'user', rpcId: randomUUID() }, content: [{ type: 'text', text }] });
    ctx.emit('agent/inbox/claimed', { agent, turn: ++turn, message });
    const signal = new AbortController().signal;
    const toolSet = await ctx.tools.resolve({ agent, signal });
    try {
      const context = { agent, scope: agent, toolSet, signal };
      const prompt = ctx.systemPrompt.refreshContext(await ctx.systemPrompt.assemble(context), context);
      const layout = prompt.sections.filter(s => s.name === layoutName);
      assert.deepEqual(layout.map(s => s.text), enabled ? [LAYOUT_GUIDE] : []);
      const sections = prompt.sections.filter(s => s.name !== layoutName);
      if (enabled && sections.some(s => s.name === 'fish-tone:voice')) {
        assert.ok(prompt.sections.indexOf(layout[0]) < prompt.sections.findIndex(s => s.name === 'fish-tone:voice'),
          'the presentation schema must not follow the Bot voice priority');
      }
      return { text: renderPrompt({ ...prompt, sections }), sections, contexts: prompt.contexts, pending };
    } finally {
      toolSet.dispose();
      ctx.emit('agent/turn-stopping', { agent, turn });
    }
  }
  for (const [enabled, original, learning] of [
    [true, true, false], [true, false, false], [false, true, false],
    [true, true, true], [true, true, false], // resume the same Bot after learning
  ]) {
    setTonePreference(store, { ...bot, enabled });
    setChatPluginPreference(store, { key: 'toneOriginal', enabled: original });
    store.setOwnerMode({ ...bot, mode: learning ? 'qa' : null });
    for (const text of ['今天心里有点难受，陪我一会儿', '把这个故事接着写下去', '画出函数和水平线的交点，加个滑块']) {
      const baseline = await admit(false, text);
      assert.equal(baseline.sections.some(s => s.name === 'fish-tone:flavor'), enabled && !learning);
      assert.equal(baseline.sections.some(s => s.text === 'Original voice'), enabled && original && !learning);
      assert.equal(baseline.pending, learning);
      assert.equal(baseline.contexts.some(c => c.text === 'Original mood'), !learning);
      assert.ok(baseline.contexts.some(c => c.text === 'Original memory'));
      assert.deepEqual(await admit(true, text), baseline);
    }
  }
});

test('layout provenance fails closed; aborted, mixed and background turns never inherit private UI', async (t) => {
  const { ctx, store, file } = await fixture(t);
  flag(store, true);
  const owner = (id, header) => ({ session: { id, header: { cwd: '/home/dsh/work', ...header } } });
  const claim = (agent, source, turn = 1) => ctx.emit('agent/inbox/claimed', { agent, turn, message: input(source) });
  const hasGuide = async (agent) => {
    const signal = new AbortController().signal;
    const toolSet = await ctx.tools.resolve({ agent, signal });
    try {
      const context = { agent, scope: agent, signal, toolSet, modelSelection: { provider: 'fixture', model: 'fixture-model' } };
      const assembled = await ctx.systemPrompt.assemble(context);
      const refreshed = ctx.systemPrompt.refreshContext(assembled, context);
      assert.equal(renderPrompt(refreshed), renderPrompt(assembled));
      return refreshed.sections.some(section => section.name === layoutName);
    } finally { toolSet.dispose(); }
  };
  const direct = owner('private');
  assert.equal(await hasGuide(direct), false);
  claim(direct);
  assert.equal(await hasGuide(direct), true);
  flag(store, false);
  assert.equal(await hasGuide(direct), true, 'an admitted tool chain keeps its starting preference');
  ctx.emit('session/event', direct.session, { type: 'turn/end', data: { turn: 1, reason: { kind: 'aborted' } } });
  assert.equal(await hasGuide(direct), false);
  claim(direct, {}, 2);
  assert.equal(await hasGuide(direct), false);
  flag(store, true);
  assert.equal(await hasGuide(direct), false, 'enabling does not change an in-flight prompt prefix');
  claim(direct, { kind: 'schedule' }, 2);
  claim(direct, {}, 2);
  assert.equal(await hasGuide(direct), false);
  claim(direct, {}, 3);
  ctx.emit('session/event', direct.session, { type: 'turn/end', data: { turn: 2 } });
  assert.equal(await hasGuide(direct), true);
  ctx.emit('agent/turn-stopping', { agent: direct, turn: 3 });
  assert.equal(await hasGuide(direct), false);

  store.setSessionMode({ sessionId: 'lesson', mode: 'qa' });
  store.setOwnerMode({ kind: 'bot', id: 'bird', mode: 'qa' });
  for (const [id, expected] of [['lesson', true], ['private', true]]) {
    const learner = owner(id);
    claim(learner);
    assert.equal(await hasGuide(learner), expected, `${id} learning turn`);
  }
  setCall('phone', true);
  t.after(() => setCall('phone', false));
  for (const agent of [
    ...['group', 'member', 'background', 'old', 'heartbeat', 'standalone', 'phone'].map(id => owner(id)),
    owner('child', { origin: 'subagent' }), owner('delegated', { delegationDepth: 1 }),
    owner('miniapp', { cwd: '/home/dsh/apps' }),
  ]) {
    claim(agent);
    assert.equal(await hasGuide(agent), false, agent.session.id);
  }
  for (const source of [{ rpcId: 'api:bot:1' }, { principal: {} }, { imOrigin: {} }, { handoff: true }, { kind: 'bot' }]) {
    const agent = owner('external');
    claim(agent, source);
    assert.equal(await hasGuide(agent), false);
  }
  fs.writeFileSync(file, '{broken');
  const unknown = owner('ordinary');
  claim(unknown);
  assert.equal(await hasGuide(unknown), false);
});
