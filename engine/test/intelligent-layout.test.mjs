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
    bots: { bird: { name: '小鸟', sessionId: 'private', segments: ['old'], tasks: [{ sessionId: 'background' }] } },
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
      async resolveModel(provider, model, signal) {
        const info = await super.resolveModel(provider, model, signal);
        return model === 'history' ? { ...info, systemPromptUpdate: 'in-history' } : info;
      }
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
  assert.ok(Buffer.byteLength(LAYOUT_GUIDE) <= 2800, 'keep room for the existing persona');
  assert.match(LAYOUT_GUIDE, /精简离线html.*省去重复样式和动效/);
  assert.match(LAYOUT_GUIDE, /show_view.*无需.*字节.*不.*命令/);
  assert.doesNotMatch(LAYOUT_GUIDE, /8192|8,192|8\s*Ki?B/i);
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
  async function admit(enabled, text, expectLayout = false) {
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
      assert.deepEqual(layout.map(s => s.text), expectLayout ? [LAYOUT_GUIDE] : [], text);
      // Compare the complete rendered prompt on conversational turns. Only
      // remove the separately verified schema on an actual layout request.
      if (!expectLayout) return { text: renderPrompt(prompt), sections: prompt.sections, contexts: prompt.contexts, pending };
      const sections = prompt.sections.filter(s => s.name !== layoutName);
      if (sections.some(s => s.name === 'fish-tone:voice')) {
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
    for (const [text, visual] of [
      ['晚安呀 🌙', false], ['今天心里有点难受，陪我一会儿', false], ['把这个故事接着写下去', false],
      ['小鸟，晚安', false], ['你在干嘛呀', false], ['陪我说会儿话吧', false], ['你能陪我聊聊吗', false],
      ['小鸟，今晚的潮汐曲线能做成时间轴吗？', true], ['画个表格，晚安', true],
      ['画出函数和水平线的交点，加个滑块', true], ['晚安之前，帮我画一下今天的心率变化', true],
    ]) {
      const baseline = await admit(false, text);
      assert.equal(baseline.sections.some(s => s.name === 'fish-tone:flavor'), enabled && !learning);
      assert.equal(baseline.sections.some(s => s.text === 'Original voice'), enabled && original && !learning);
      assert.equal(baseline.pending, learning);
      assert.equal(baseline.contexts.some(c => c.text === 'Original mood'), !learning);
      assert.ok(baseline.contexts.some(c => c.text === 'Original memory'));
      assert.deepEqual(await admit(true, text, visual), baseline);
    }
  }
});

test('social turns use the unmodified DSH prompt even between two structured requests', async (t) => {
  const { ctx, store, calls } = await fixture(t, true);
  for (const id of ['ordinary', 'private']) {
    const agent = await ctx.get('agentLoop').create(id, { provider: 'fixture', model: 'fixture-model', maxTokens: 256 }, { cwd: process.cwd() });
    const ask = async (text) => {
      const before = calls.length;
      agent.followup(createUserMessage({ source: { kind: 'user', rpcId: randomUUID() }, content: [{ type: 'text', text }] }));
      await agent.whenIdle();
      assert.equal(calls.length, before + 1);
      const { messages } = calls.at(-1);
      assert.equal(messages.filter(m => m.role === 'user').at(-1).content[0].text, text);
      return messages.filter(m => m.role === 'system').map(m => m.content);
    };
    flag(store, false);
    const off = await ask('晚安');
    flag(store, true);
    const on = await ask('画出 y=x² 和 y=a 的交点，给我滑块');
    assert.ok(JSON.stringify(on).includes('firefly-view'));
    for (const text of ['晚安', '我想你了', '好累啊…想抱抱', '能陪我聊聊天吗？', 'Good night!', '🥺🫂']) {
      assert.deepEqual(await ask(text), off, text);
    }
    for (const text of ['晚安，明天的日程画成时间线吧', '对比一下', '把“我想你了”做成一张交互卡', '继续', '画图，晚安']) {
      assert.deepEqual(await ask(text), on, text);
    }
  }
});

test('in-history routes restore the effective persona without erasing previous messages', async (t) => {
  const { ctx, calls } = await fixture(t, true);
  const agent = await ctx.get('agentLoop').create('private', { provider: 'fixture', model: 'history' }, { cwd: process.cwd() });
  const sent = [];
  const ask = async (text) => {
    sent.push(text);
    agent.followup(createUserMessage({ source: { kind: 'user', rpcId: randomUUID() }, content: [{ type: 'text', text }] }));
    await agent.whenIdle();
    assert.equal(calls.length, sent.length);
    const { messages } = calls.at(-1);
    assert.deepEqual(messages.filter(m => m.role === 'user').map(m => m.content[0].text), sent);
    return messages.filter(m => m.role === 'system').map(m => m.content[0].text);
  };
  const [original] = await ask('晚上好');
  assert.match(original, /Original persona/);
  assert.doesNotMatch(original, /firefly-view/);
  const task = await ask('画图比较 A 和 B');
  assert.equal(task.at(-1), original + '\n\n' + LAYOUT_GUIDE);
  const chat = await ask('我今天很累，想和你聊聊');
  assert.equal(chat.at(-1), original);
  assert.deepEqual(await ask('晚安'), chat);
  assert.equal((await ask('继续画图')).at(-1), task.at(-1));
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
  for (const [turn, inputs] of [['晚安', '画图'], ['画图', '晚安'], ['晚安', '抱抱']].entries()) {
    const coalesced = owner('private');
    for (const text of inputs) {
      const message = createUserMessage({ source: { kind: 'user', rpcId: randomUUID() }, content: [{ type: 'text', text }] });
      ctx.emit('agent/inbox/claimed', { agent: coalesced, turn, message });
    }
    assert.equal(await hasGuide(coalesced), inputs.includes('画图'));
    ctx.emit('agent/turn-stopping', { agent: coalesced, turn });
  }
  const attached = owner('private');
  ctx.emit('agent/inbox/claimed', { agent: attached, turn: 1, message: {
    role: 'user', source: { kind: 'user', rpcId: randomUUID() },
    content: [{ type: 'text', text: '晚安' }, { type: 'image', data: 'AA==', mimeType: 'image/png' }],
  } });
  assert.equal(await hasGuide(attached), true);
  ctx.emit('agent/turn-stopping', { agent: attached, turn: 1 });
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
