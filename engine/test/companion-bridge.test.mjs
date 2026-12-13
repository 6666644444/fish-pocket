import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import SystemPrompt from '@deepseek-ai/dsh-system-prompt';
import Tools from '@deepseek-ai/dsh-tools';
import * as Native from '@deepseek-ai/dsh-tool-executor-native';
import { createCompanionBridge } from '../plugins/learning/companion-bridge.mjs';
import { installChatPluginPolicies, setTonePreference } from '../plugins/learning/chat-plugin-policy.mjs';
import { indexTeam } from '../plugins/learning/dsbot.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';
import { moodPaused } from '../runtime/chat-plugin-support.mjs';
import { heartbeatGrant } from '../runtime/heartbeat-authorization.mjs';

test('fish binding preserves all files if a binding input is unreadable as an object', async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'firefly-fish-bind-invalid-'));
  const old = process.env.DSH_FISH_HOME;
  process.env.DSH_FISH_HOME = root;
  const bridge = createCompanionBridge(new Context(), {
    team: { ownerOf: (id) => id === 'bot-main' ? { kind: 'bot', botId: 'main' } : undefined },
  });
  t.after(async () => {
    bridge.dispose();
    if (old === undefined) delete process.env.DSH_FISH_HOME; else process.env.DSH_FISH_HOME = old;
    await fs.rm(root, { recursive: true, force: true });
  });
  const home = path.join(root, 'home.json');
  const config = path.join(root, 'config.json');
  const prior = '{"sessionId":"standalone","custom":true}';
  await fs.writeFile(home, prior);
  await assert.rejects(bridge.bindFishBot({ botId: 'other', sessionId: 'bot-main' }), /does not belong/);
  await assert.rejects(bridge.bindFishBot({ botId: 'main', sessionId: 'standalone' }), /does not belong/);
  await assert.rejects(bridge.bindFishBot({ botId: 'main' }), /both Bot and session/);
  assert.deepEqual(await fs.readdir(root), ['home.json']);
  assert.equal(await fs.readFile(home, 'utf8'), prior);
  for (const invalid of ['{truncated', 'null', '[]']) {
    await fs.writeFile(config, invalid);
    await assert.rejects(bridge.bindFishBot({ botId: 'main', sessionId: 'bot-main' }), /Cannot bind fish: config\.json/);
    assert.equal(await fs.readFile(home, 'utf8'), prior);
    assert.equal(await fs.readFile(config, 'utf8'), invalid);
    assert.deepEqual((await fs.readdir(root)).sort(), ['config.json', 'home.json']);
  }
});

test('companion bridge isolates heartbeat engine rooms, protects fish voice, arbitrates dual wakes, and notifies in background', async (t) => {
  const fishHome = await fs.mkdtemp(path.join(os.tmpdir(), 'firefly-fish-home-'));
  const hbHome = await fs.mkdtemp(path.join(os.tmpdir(), 'firefly-hb-home-'));
  const prevFish = process.env.DSH_FISH_HOME;
  const prevHb = process.env.HEARTBEAT_DATA_DIR;
  process.env.DSH_FISH_HOME = fishHome;
  process.env.HEARTBEAT_DATA_DIR = hbHome;
  t.after(async () => {
    if (prevFish === undefined) delete process.env.DSH_FISH_HOME; else process.env.DSH_FISH_HOME = prevFish;
    if (prevHb === undefined) delete process.env.HEARTBEAT_DATA_DIR; else process.env.HEARTBEAT_DATA_DIR = prevHb;
    await fs.rm(fishHome, { recursive: true, force: true });
    await fs.rm(hbHome, { recursive: true, force: true });
  });

  await fs.writeFile(path.join(fishHome, 'home.json'), JSON.stringify({ sessionId: 'session-fish-home' }));
  await fs.writeFile(path.join(hbHome, 'ledger.md'), '# 账本\n- 记得买牛奶\n');

  await fs.mkdir(path.join(hbHome, 'settings'));
  await fs.writeFile(path.join(hbHome, 'settings', 'bindings.json'), JSON.stringify({
    bindings: [{ sessionId: 'session-bot-main', deliver: true, observe: false, addedAt: '2026-01-01T00:00:00Z' }],
  }));
  const store = new LearningStore(':memory:');
  const indexed = indexTeam({
    bots: { main: { id: 'main', name: '大肥鱼', sessionId: 'session-bot-main' } },
    rooms: {},
  });
  const team = {
    ownerOf: (sessionId) => indexed.sessions.get(sessionId),
    bot: (id) => indexed.bots.get(id),
    room: (id) => indexed.rooms.get(id),
  };

  const notifications = [];
  let notificationReply = () => ({ id: 'n1' });
  const ctx = new Context();
  ctx.provide('iosNative');
  ctx.set('iosNative', {
    invoke: async (cap, op, args) => {
      notifications.push({ cap, op, args });
      return notificationReply();
    },
  });
  const fibers = [ctx.plugin(SystemPrompt), ctx.plugin(Tools), ctx.plugin(Native)];
  await new Promise(setImmediate);
  const bridge = createCompanionBridge(ctx, { team });
  const policy = ctx.plugin({
    name: 'test-policy',
    inject: ['tools'],
    apply: (scope) => installChatPluginPolicies(scope, () => store, team, bridge),
  });
  t.after(async () => {
    bridge.dispose();
    await policy.dispose();
    for (const f of fibers.reverse()) await f.dispose();
    store.close();
  });
  await new Promise(setImmediate);

  // Mark heartbeat engine room via agent-preset/selected event.
  ctx.emit('session/event', { id: 'session-hb-engine' }, { type: 'agent-preset/selected', data: { agentPreset: 'heartbeat' } });
  assert.equal(bridge.isHeartbeatEngineSession('session-hb-engine'), true);
  assert.equal(bridge.isFishSession('session-fish-home'), true);
  assert.equal(moodPaused('session-hb-engine'), true);
  assert.equal(moodPaused('session-fish-home'), true);
  assert.equal(moodPaused('session-bot-main'), false);

  // Policy blocks mood/tone on heartbeat engine room & fish room, keeps memewiki prefetch on fish room.
  setTonePreference(store, { kind: 'bot', id: 'main', enabled: true });
  ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, text: 'stock voice' });
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => 'mood note' });
  ctx.systemPrompt.context({ name: 'memewiki:prefetch', order: 950, text: () => 'meme entry' });

  const inspect = async (id) => {
    const agent = { session: { id, header: {} } };
    const toolSet = await ctx.tools.resolve({ agent, signal: new AbortController().signal });
    try {
      return await ctx.systemPrompt.assemble({ agent, scope: agent, toolSet });
    } finally { toolSet.dispose(); }
  };

  const hbPrompt = await inspect('session-hb-engine');
  assert.deepEqual(hbPrompt.contexts, []);
  assert.equal(hbPrompt.sections.find((s) => s.name === 'fish-tone:voice'), undefined);

  const fishPrompt = await inspect('session-fish-home');
  assert.deepEqual(fishPrompt.contexts.map((c) => c.name), ['memewiki:prefetch']);
  assert.equal(fishPrompt.sections.find((s) => s.name === 'fish-tone:voice'), undefined);

  // Dual-wake arbitration & background notification.
  bridge.setLifecycle({ state: 'background' });
  const sessions = new Map();
  const liveSession = (id) => {
    if (!sessions.has(id)) sessions.set(id, { id });
    return sessions.get(id);
  };
  const emitTurn = (sessionId, turn, ...events) => {
    for (const [type, data] of [['turn/start', { turn }], ['step/start', { turn, step: 1 }], ...events]) {
      ctx.emit('session/event', liveSession(sessionId), { type, data });
    }
  };
  emitTurn('session-bot-main', 1);
  ctx.emit('session/event', liveSession('session-bot-main'), { type: 'user/message', data: { source: { kind: 'heartbeat' } } });
  assert.equal(ctx.bail('dsh-fish/busy', 'session-bot-main'), true);
  ctx.emit('session/event', liveSession('session-bot-main'), { type: 'assistant/message', data: { turn: 1, step: 1, content: [{ type: 'text', text: '本轮沉默' }] } });
  ctx.emit('session/event', liveSession('session-bot-main'), { type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } });
  assert.equal(notifications.length, 0);

  // Real spoken heartbeat reply in background schedules native notification with sessionId + botId.
  const reply = '刚看到你追的那部番更新了！';
  emitTurn('session-bot-main', 2,
    ['user/message', { source: { kind: 'heartbeat', plugin: 'heartbeat', form: 'snapshot', sections: [{ name: 'heartbeat', text: 'expression' }] } }],
    ['user/message', { source: { kind: 'runtime-context' } }],
    ['user/message', { source: { kind: 'ds-bot-memory-recall', form: 'snapshot' } }],
    ['user/message', { source: { kind: 'heartbeat', plugin: 'heartbeat', form: 'snapshot', sections: [{ name: 'heartbeat-time', text: '9:00' }] } }],
    ['message/end', { turn: 2, step: 1, text: reply }],
    ['assistant/message', { turn: 2, step: 1, stream: [], message: { role: 'assistant', content: [{ type: 'text', text: reply }] } }],
    ['turn/end', { turn: 2, reason: { kind: 'completed' } }],
    ['turn/end', { turn: 2, reason: { kind: 'completed' } }]);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].args.title, '大肥鱼');
  assert.equal(notifications[0].args.sessionId, 'session-bot-main');
  assert.equal(notifications[0].args.botId, 'main');
  assert.equal(notifications[0].args.body, reply);

  // A real user arriving in the same turn takes priority; no private reply reaches the lock screen.
  emitTurn('session-bot-main', 3,
    ['user/message', { source: { kind: 'fish-wake' } }],
    ['user/message', { source: { kind: 'user' } }],
    ['user/message', { source: { kind: 'heartbeat' } }],
    ['assistant/message', { turn: 3, step: 1, text: '用户问题的私密答复' }],
    ['turn/end', { turn: 3, reason: { kind: 'completed' } }]);
  assert.equal(notifications.length, 1);

  // A result or terminal event from the previous turn cannot claim the current wake.
  emitTurn('session-bot-main', 4,
    ['user/message', { source: { kind: 'fish-wake' } }],
    ['assistant/message', { turn: 3, step: 1, text: '旧答复' }],
    ['turn/end', { turn: 3, reason: { kind: 'completed' } }],
    ['assistant/message', { turn: 4, step: 1, text: '鱼的主动问候' }],
    ['turn/end', { turn: 4, reason: { kind: 'completed' } }]);
  assert.equal(notifications.length, 2);
  assert.equal(notifications[1].args.body, '鱼的主动问候');
  await new Promise(setImmediate);
  assert.deepEqual(bridge.meta().proactiveNotifications, {
    requested: 2, scheduled: 2, failed: 0, delivered: null, read: null,
  });

  emitTurn('session-bot-main', 5,
    ['user/message', { source: { kind: 'fish-wake' } }],
    ['assistant/message', { turn: 5, step: 1, text: '尚未完成' }],
    ['turn/end', { turn: 5, reason: { kind: 'aborted' } }]);
  emitTurn('session-bot-main', 6,
    ['user/message', { source: { kind: 'heartbeat', plugin: 'heartbeat', form: 'snapshot', sections: [{ name: 'heartbeat-time', text: '9:00' }] } }],
    ['assistant/message', { turn: 6, step: 1, text: '时间上下文不能认领这条消息' }],
    ['turn/end', { turn: 6, reason: { kind: 'completed' } }]);
  assert.equal(notifications.length, 2);

  // A suspended app can deliver the terminal event long after a wake expired,
  // without either plugin polling the other in the meantime.
  const elapsed = t.mock.method(Date, 'now', () => 1_000_000);
  try {
    emitTurn('session-bot-main', 7,
      ['user/message', { source: { kind: 'fish-wake' } }],
      ['assistant/message', { turn: 7, step: 1, text: '已经过期的问候，不应发送' }]);
    elapsed.mock.mockImplementation(() => 1_660_000);
    ctx.emit('session/event', liveSession('session-bot-main'), {
      type: 'turn/end', data: { turn: 7, reason: { kind: 'completed' } },
    });
    assert.equal(notifications.length, 2);
  } finally {
    elapsed.mock.restore();
  }

  // Foreground suppresses notification.
  notificationReply = () => { throw new Error('notification authorization refused'); };
  emitTurn('session-bot-main', 8,
    ['user/message', { source: { kind: 'fish-wake' } }],
    ['assistant/message', { turn: 8, step: 1, text: '问候' }],
    ['turn/end', { turn: 8, reason: { kind: 'completed' } }]);
  assert.equal(bridge.meta().proactiveNotifications.requested, 3);
  await new Promise(setImmediate);
  assert.deepEqual(bridge.meta().proactiveNotifications, {
    requested: 3, scheduled: 2, failed: 1, delivered: null, read: null,
  });
  const session = liveSession('session-bot-main');
  const wake = (type, data) => ctx.emit('session/event', session, { type, data });
  const original = indexed.sessions.get(session.id);
  const start = () => wake('turn/start', { turn: 9 });
  start();
  wake('user/message', { source: { kind: 'fish-wake' } });
  wake('assistant/message', { turn: 9, step: 1, text: '给原来 Bot 的问候' });
  indexed.sessions.set(session.id, { kind: 'bot', botId: 'moved' });
  try {
    wake('step/end', { turn: 9, step: 1 });
  } finally {
    indexed.sessions.set(session.id, original);
  }
  wake('turn/end', { turn: 9, reason: { kind: 'completed' } });
  assert.equal(notifications.length, 3, 'a wake that moved across owners cannot be notified');
  start();
  wake('user/message', { source: { kind: 'fish-wake' } });
  wake('assistant/message', { turn: 9, step: 1, text: '重复事件' });
  wake('turn/end', { turn: 9, reason: { kind: 'completed' } });
  assert.equal(notifications.length, 3, 'a replay cannot reopen the invalidated wake');
  wake('turn/start', { turn: 10 });
  indexed.sessions.set(session.id, { kind: 'bot', botId: 'moved' });
  try {
    wake('user/message', { source: { kind: 'fish-wake' } });
  } finally {
    indexed.sessions.set(session.id, original);
  }
  wake('assistant/message', { turn: 10, step: 1, text: '换归属时碰到的问候' });
  wake('turn/end', { turn: 10, reason: { kind: 'completed' } });
  assert.equal(notifications.length, 3, 'the wake source is subject to the same owner check');
  wake('turn/start', { turn: 11 });
  wake('user/message', { source: { kind: 'heartbeat' } });
  assert.equal(ctx.bail('dsh-fish/busy', session.id), true);
  ctx.emit('session/disposed', session);
  assert.equal(ctx.bail('dsh-fish/busy', session.id), undefined, 'a disposed wake no longer blocks the other scheduler');
  const reopenedSession = { id: session.id };
  sessions.set(session.id, reopenedSession);
  emitTurn(session.id, 12,
    ['user/message', { source: { kind: 'fish-wake' } }]);
  wake('assistant/message', { turn: 12, step: 1, text: '已关闭的实例不能发送通知' });
  wake('turn/end', { turn: 12, reason: { kind: 'completed' } });
  assert.equal(notifications.length, 3);
  ctx.emit('session/event', reopenedSession, { type: 'assistant/message', data: { turn: 12, step: 1, text: '新会话实例的问候' } });
  ctx.emit('session/event', reopenedSession, { type: 'turn/end', data: { turn: 12, reason: { kind: 'completed' } } });
  assert.equal(notifications.length, 4);
  assert.equal(notifications[3].args.body, '新会话实例的问候');
  bridge.setLifecycle({ state: 'foreground' });
  emitTurn('session-fish-home', 1,
    ['user/message', { source: { kind: 'fish-wake' } }],
    ['assistant/message', { turn: 1, step: 1, text: '醒来看看你。' }],
    ['turn/end', { turn: 1, reason: { kind: 'completed' } }]);
  assert.equal(notifications.length, 4);

  // Heartbeat book reader works safely.
  const book = bridge.readHeartbeatBook({ name: 'ledger' });
  assert.equal(book.exists, true);
  assert.match(book.content, /买牛奶/);
  assert.equal(bridge.readHeartbeatBook({ name: '../secret' }).exists, false);

  // A previously internal session can be switched to another preset without restarting DSH.
  ctx.emit('session/event', { id: 'session-hb-engine' }, { type: 'agent-preset/selected', data: { agentPreset: 'default' } });
  assert.equal(bridge.isHeartbeatEngineSession('session-hb-engine'), false);
  assert.equal(moodPaused('session-hb-engine'), false);
  ctx.emit('session/event', { id: 'session-hb-engine' }, { type: 'agent-preset/selected', data: { agentPreset: 'heartbeat' } });
  assert.equal(moodPaused('session-hb-engine'), true);
  const reopened = (id, presets) => ({ session: { id, snapshotEvents: () => presets.map((agentPreset) => ({
    type: 'agent-preset/selected', data: { agentPreset },
  })) } });
  assert.equal(bridge.isHeartbeatEngineSession(reopened('session-hb-reopened', ['default', 'heartbeat'])), true);
  assert.equal(bridge.isHeartbeatEngineSession(reopened('session-normal-reopened', ['heartbeat', 'default'])), false);
});

test('binding dsh-fish to a Bot updates home/config, hides standalone room, and preserves Bot mood & tone', async (t) => {
  const fishHome = await fs.mkdtemp(path.join(os.tmpdir(), 'firefly-fish-bind-'));
  const prevFish = process.env.DSH_FISH_HOME;
  process.env.DSH_FISH_HOME = fishHome;
  t.after(async () => {
    if (prevFish === undefined) delete process.env.DSH_FISH_HOME; else process.env.DSH_FISH_HOME = prevFish;
    await fs.rm(fishHome, { recursive: true, force: true });
  });

  await fs.writeFile(path.join(fishHome, 'home.json'), JSON.stringify({
    wsId: 'ws-fish-standalone',
    sessionId: 'session-fish-standalone',
    turns: 3,
  }));
  await fs.writeFile(path.join(fishHome, 'config.json'), JSON.stringify({
    tools: { restrict: true, allow: ['search_meme_wiki'] },
  }));

  const store = new LearningStore(':memory:');
  const indexed = indexTeam({
    bots: { main: { id: 'main', name: '阿鱼', sessionId: 'session-bot-main', parts: ['session-bot-old'] } },
    rooms: {},
  });
  const team = {
    workspaceId: 'ws-bot-team',
    ownerOf: (sessionId) => indexed.sessions.get(sessionId),
    bot: (id) => indexed.bots.get(id),
    room: (id) => indexed.rooms.get(id),
  };

  const ctx = new Context();
  const fibers = [ctx.plugin(SystemPrompt), ctx.plugin(Tools), ctx.plugin(Native)];
  await new Promise(setImmediate);
  const bridge = createCompanionBridge(ctx, { team });
  const policy = ctx.plugin({
    name: 'test-policy-bot-fish',
    inject: ['tools'],
    apply: (scope) => installChatPluginPolicies(scope, () => store, team, bridge),
  });
  t.after(async () => {
    bridge.dispose();
    await policy.dispose();
    for (const f of fibers.reverse()) await f.dispose();
    store.close();
  });
  await new Promise(setImmediate);

  setTonePreference(store, { kind: 'bot', id: 'main', enabled: true });
  ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, text: 'stock voice' });
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => 'mood note' });
  ctx.systemPrompt.context({ name: 'memewiki:prefetch', order: 950, text: () => 'meme entry' });

  const bound = await bridge.bindFishBot({
    botId: 'main',
    sessionId: 'session-bot-main',
    botName: '阿鱼',
    previousSessionIds: ['session-bot-old'],
  });
  assert.equal(bound.ok, true);
  assert.equal(bound.bound, true);
  assert.equal(bound.botId, 'main');
  assert.equal(bound.sessionId, 'session-bot-main');

  const homeAfter = JSON.parse(await fs.readFile(path.join(fishHome, 'home.json'), 'utf8'));
  assert.equal(homeAfter.sessionId, 'session-bot-main');
  assert.equal(homeAfter.title, '跟大肥鱼说话');
  assert.equal(homeAfter.turns, 3);
  assert.equal(homeAfter.boundBotName, '阿鱼');

  const cfgAfter = JSON.parse(await fs.readFile(path.join(fishHome, 'config.json'), 'utf8'));
  assert.deepEqual(cfgAfter.tools, { restrict: true, allow: ['search_meme_wiki'] });
  assert.equal(cfgAfter.chat.rotateAfter, 0);

  const meta = bridge.meta();
  assert.equal(meta.fishBoundBotId, 'main');
  assert.equal(meta.fishBoundBotName, '阿鱼');
  assert.deepEqual(meta.hiddenFishSessionIds, ['session-fish-standalone']);
  assert.deepEqual(meta.hiddenFishWorkspaceIds, ['ws-fish-standalone']);
  assert.equal(bridge.isFishSession('session-bot-main'), true);

  // Bot bound to dsh-fish MUST still receive Mood, Tone, and MemeWiki!
  assert.equal(moodPaused('session-bot-main'), false);
  const agent = { session: { id: 'session-bot-main', header: {} } };
  const toolSet = await ctx.tools.resolve({ agent, signal: new AbortController().signal });
  let assembled;
  try {
    assembled = await ctx.systemPrompt.assemble({ agent, scope: agent, toolSet });
  } finally { toolSet.dispose(); }
  assert.ok(assembled.sections.some((s) => s.name === 'fish-tone:voice'));
  assert.deepEqual(assembled.contexts.map((c) => c.name).sort(), ['feiyu-mood', 'memewiki:prefetch']);

  // Unbinding restores standalone session and stops hiding it.
  const unbound = await bridge.bindFishBot({ botId: '', sessionId: '' });
  assert.equal(unbound.ok, true);
  assert.equal(unbound.bound, false);
  assert.equal(bridge.fishBinding().bound, false);
  assert.deepEqual(bridge.meta().hiddenFishSessionIds, []);
  const homeRestored = JSON.parse(await fs.readFile(path.join(fishHome, 'home.json'), 'utf8'));
  assert.equal(homeRestored.sessionId, 'session-fish-standalone');
  assert.equal(homeRestored.boundBotId, undefined);
  assert.equal(homeRestored.boundBotName, undefined);
});

test('a revoked Heartbeat wake cannot schedule a native notification; Fish and continuously authorized wakes still work', async (t) => {
  const home = await fs.mkdtemp(path.join(os.tmpdir(), 'firefly-heartbeat-wakes-'));
  const previous = process.env.HEARTBEAT_DATA_DIR;
  process.env.HEARTBEAT_DATA_DIR = home;
  const ctx = new Context();
  const sent = [];
  ctx.provide('iosNative');
  ctx.set('iosNative', { invoke: async (cap, op, args) => {
    sent.push([cap, op, args.body]);
    return { id: 'fixture' };
  } });
  const bridge = createCompanionBridge(ctx, { team: { ownerOf: () => ({ kind: 'bot', botId: 'bot' }) } });
  t.after(async () => {
    bridge.dispose();
    if (previous === undefined) delete process.env.HEARTBEAT_DATA_DIR; else process.env.HEARTBEAT_DATA_DIR = previous;
    await fs.rm(home, { recursive: true, force: true });
  });
  bridge.setLifecycle({ state: 'background' });
  const session = { id: 'session-1' };
  const current = { sessionId: session.id, addedAt: '2026-01-01T00:00:00.000Z', deliver: true, observe: true };
  const file = path.join(home, 'settings', 'bindings.json');
  await fs.mkdir(path.dirname(file));
  const bind = (...rows) => fs.writeFile(file, JSON.stringify({ bindings: rows }));
  const emit = (type, data) => ctx.emit('session/event', session, { type, data });
  function start(turn, kind = 'heartbeat', extra = {}) {
    emit('turn/start', { turn });
    emit('user/message', { source: kind === 'fish-wake' ? { kind } : {
      kind, plugin: 'heartbeat', form: 'snapshot', sections: [{ name: 'heartbeat', text: 'expression' }], ...extra,
    } });
    emit('assistant/message', { turn, step: 1, text: 'reply ' + turn });
  }
  const end = turn => emit('turn/end', { turn, reason: { kind: 'completed' } });
  await bind(current);
  start(1);
  await bind();
  assert.equal(ctx.bail('dsh-fish/busy', session.id), undefined, 'revocation must not block Fish');
  end(1);
  start(2, 'fish-wake');
  end(2);
  await bind(current);
  start(3);
  await bind({ ...current, deliver: false });
  end(3);
  await bind(current);
  start(4);
  await bind({ ...current, addedAt: '2026-01-02T00:00:00.000Z' });
  end(4);
  await bind(current);
  start(5);
  await bind({ ...current, observe: false });
  end(5);
  start(6);
  await fs.writeFile(file, '{');
  end(6);
  await bind(current, current);
  start(7);
  end(7);
  await bind();
  start(8);
  await bind(current);
  end(8);
  start(9);
  end(9);
  const first = { ...current, fireflyDeliverEpoch: 'first' };
  const next = { ...current, fireflyDeliverEpoch: 'next' };
  const stamp = row => ({ fireflyDeliveryGrant: heartbeatGrant(row, 'deliver') });
  await bind(first);
  start(10, 'heartbeat', stamp(first));
  await bind(next);
  end(10);
  start(11, 'heartbeat', stamp(first));
  end(11);
  start(12, 'heartbeat', stamp(next));
  end(12);
  start(13);
  end(13);
  assert.deepEqual(sent, [2, 5, 9, 12].map(turn => ['notify', 'schedule', 'reply ' + turn]));
});
