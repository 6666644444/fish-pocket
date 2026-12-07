import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';
import { isBotContext, roomUserText, TeamIndex } from '../runtime/bot-compatibility.mjs';
import { learningOwner, learningTurn } from '../plugins/learning/dsbot.mjs';
import { clearClaimedTurnMessage, currentTurnUserText, recordClaimedTurnMessage } from '../runtime/chat-plugin-support.mjs';

test('strict ownership distinguishes a missing team from unreadable state and recovers after replacement', async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'firefly-bot-owner-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const file = path.join(root, 'state.json');
  const index = new TeamIndex(() => file);
  assert.deepEqual(index.resolveOwner('chat'), { known: true, owner: undefined });
  await writeFile(file, '{');
  assert.deepEqual(index.resolveOwner('chat'), { known: false, owner: undefined });
  for (const state of [{ bots: [] }, { rooms: null }, { bots: { b: 'chat' } }, { rooms: { r: [] } }]) {
    await writeFile(file, JSON.stringify(state));
    assert.deepEqual(index.resolveOwner('chat'), { known: false, owner: undefined }, JSON.stringify(state));
  }
  await writeFile(file, JSON.stringify({ bots: { b: { sessionId: 'chat' } } }));
  assert.deepEqual(index.resolveOwner('chat'), { known: true, owner: { kind: 'bot', botId: 'b' } });
});

test('DS Bot 0.4.6 migrates a saved 0.3.x team without losing learning owners or history', async (t) => {
  installModuleRedirects();
  const entry = import.meta.resolve('ds-bot/package.json');
  const { install } = await import(new URL('./src/host/store.js', entry));
  const root = await mkdtemp(path.join(tmpdir(), 'firefly-bot-migration-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const statePath = path.join(root, 'state.json');
  const legacy = {
    version: 1,
    mainBotId: 'main',
    bots: { main: {
      id: 'main',
      name: '小鱼',
      sessionId: 'chat',
      segments: [{ sessionId: 'old-chat', endedAt: 10 }],
      openParts: [{ sessionId: 'busy-chat', startedAt: 20, segments: [{ sessionId: 'busy-old', endedAt: 18 }] }],
      tasks: [
        { id: 'working', sessionId: 'task-chat', roomId: 'room', segments: [{ sessionId: 'task-old', endedAt: 25 }] },
        { id: 'stale', sessionId: 'group-main' },
      ],
      autoApprove: true,
    } },
    rooms: { room: {
      id: 'room', name: '群聊', named: true, members: ['main'], admin: 'main', sessionId: 'group-chat',
      sessions: { main: 'group-main' }, parts: [{ sessionId: 'group-old', endedAt: 5 }],
    } },
  };
  await writeFile(statePath, JSON.stringify(legacy));
  const index = new TeamIndex(() => statePath);
  const ownChat = { kind: 'bot', id: 'main' };
  const group = { kind: 'room', id: 'room', botId: 'main' };
  for (const sid of ['chat', 'old-chat', 'busy-chat', 'busy-old']) assert.deepEqual(learningOwner(index, sid), ownChat);
  assert.deepEqual(learningOwner(index, 'group-main'), group);

  const cleanups = [];
  const warnings = [];
  const rt = {
    ctx: { effect: (register) => cleanups.push(register()) },
    home: root,
    statePath,
    warn: (...args) => warnings.push(args),
  };
  install(rt);
  try {
    await rt.load();
    const saved = JSON.parse(await readFile(statePath, 'utf8'));
    assert.deepEqual(warnings, []);
    assert.deepEqual(saved.mainBotIds, ['main']);
    assert.equal(saved.bots.main.name, '小鱼');
    assert.equal(saved.bots.main.permission, 'review');
    assert.equal(saved.bots.main.openParts, undefined);
    assert.deepEqual(saved.bots.main.segments.map(({ sessionId }) => sessionId), ['old-chat', 'busy-old', 'busy-chat']);
    for (const sid of ['chat', 'old-chat', 'busy-chat', 'busy-old']) assert.deepEqual(learningOwner(index, sid), ownChat);
    assert.deepEqual(learningOwner(index, 'group-main'), group);
    assert.deepEqual(learningOwner(index, 'group-old'), { kind: 'relay', id: 'room' });
    for (const sid of ['task-chat', 'task-old']) assert.deepEqual(learningOwner(index, sid), { kind: 'task', id: sid });
  } finally {
    await Promise.all(cleanups.map(cleanup => cleanup?.()));
  }
});

test('current group messages reach mood and meme handlers while memory, tasks and resumed relays stay isolated', async () => {
  const entry = import.meta.resolve('ds-bot/package.json');
  const { isContextOnlySource } = await import(new URL('./src/host/context-messages.js', entry));
  const { lineText } = await import(new URL('./src/host/groups.js', entry));
  const member = { kind: 'bot', form: 'relay', role: 'room', roomId: 'room' };
  const latest = lineText({ who: 'User', text: '今天有点累' });
  const transcript = 'Earlier in the group, before this round (context only):\nUser: 历史文字\n\n'
    + 'This round so far, starting with the new message (oldest first):\n' + latest + '\n\nReply to the group.';
  assert.equal(roomUserText(member, transcript), '今天有点累');
  assert.equal(roomUserText({ ...member, resumed: true }, transcript), '');
  assert.equal(roomUserText({ ...member, askedBy: 'bot-b' }, transcript), '');
  recordClaimedTurnMessage('group', { role: 'user', source: member, text: transcript }, 4);
  assert.equal(currentTurnUserText('group'), '今天有点累');
  for (const source of [
    { kind: 'runtime-context' }, { kind: 'ds-bot-own-memory' },
    { kind: 'ds-bot-memory-update', form: 'snapshot' }, { kind: 'compact-checkpoint' },
    { kind: 'bot', silent: true, role: 'note' },
  ]) {
    assert.equal(isContextOnlySource(source), true, source.kind);
    assert.equal(isBotContext(source), true, source.kind);
    const message = { role: 'user', source, text: '这段不能触发心情或学习' };
    assert.equal(learningTurn('session', [message]), false, source.kind);
    assert.equal(learningTurn('room', [message]), false, source.kind);
    recordClaimedTurnMessage('group', message, 4);
    assert.equal(currentTurnUserText('group'), '今天有点累');
  }
  assert.equal(learningTurn('task', [{ role: 'user', source: { kind: 'user' } }]), false);
  clearClaimedTurnMessage('group');
  assert.equal(currentTurnUserText('group'), '');
});
