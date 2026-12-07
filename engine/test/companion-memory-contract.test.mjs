import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

installModuleRedirects();
const packageURL = import.meta.resolve('ds-bot/package.json');
const { install } = await import(new URL('./src/host/memory.js', packageURL));

test('the DS Bot memory panel and recall agree across correction, deletion and scope changes', async (t) => {
  const home = await mkdtemp(join(tmpdir(), 'firefly-memory-contract-'));
  t.after(() => rm(home, { recursive: true, force: true }));
  const bots = { fish: { id: 'fish', name: '鱼' }, owl: { id: 'owl', name: '猫头鹰' } };
  const rooms = { public: { id: 'public', name: '共享讨论', members: ['fish'] } };
  const owners = new Map([['private-first', 'fish'], ['private-next', 'fish'], ['group-fish', 'fish'], ['owl-chat', 'owl']]);
  const state = { prefs: {}, bots, rooms };
  const mount = () => {
    const hooks = new Map();
    const runtime = {
      home, state, config: { memoryReview: false, memoryTidy: false }, teamTools: [],
      ctx: { on: (name, callback) => hooks.set(name, callback), effect() {} },
      readOnly: () => undefined, load: async () => {}, warn() {},
      botOf: (id) => bots[id], findBot: (id) => bots[id], isPrivate: (id) => id === 'fish', isMain: (id) => id === 'owl',
      selfOf: (session) => owners.get(session), roomOf: (id) => rooms[id], sessionOfRoom: (room) => room.id,
      chatOf: (id) => id === 'fish' ? 'private-first' : 'owl-chat',
      groupOwners: new Map([['group-fish', { roomId: 'public' }]]), pastOwners: new Map(), taskOwners: new Map(),
      assembleLlm: () => assert.fail('memory read, edit and delete must not call a provider'),
    };
    install(runtime);
    return { runtime, hooks };
  };
  const recall = (runtime, id, args) => runtime.teamTools.find((tool) => tool.name === 'bot_recall').execute(args, { agent: { id } });
  const first = '七月露营会议约在周五，地标是蓝色帐篷。';
  const corrected = '七月露营会议改到周日，地标是黄色帐篷。';
  const { runtime, hooks } = mount();
  await runtime.memoryAdd({ botId: 'fish', text: first });
  await runtime.memoryAdd({ roomId: 'public', text: '共享讨论选定红木桌。' });
  await runtime.memoryAdd({ botId: 'fish', topic: '行程', text: '图书市集的收摊时间是十七点。' });
  assert.match(await recall(runtime, 'private-first', { query: '露营会议' }), /周五.*蓝色帐篷/);
  const query = { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '七月露营会议约在什么时候？' }] };
  const assemble = (handlers, id, message, history = []) => handlers.get('agent/pre-step')(
    { agent: { id, session: { deriveMessages: () => history } } }, async () => ({ kind: 'run', messages: [message] }));
  const decision = await assemble(hooks, 'private-first', query);
  const own = decision.messages.find((message) => message.source.kind === 'ds-bot-own-memory');
  assert.match(own.content[0].text, /周五.*蓝色帐篷/);
  const market = { ...query, content: [{ type: 'text', text: '图书市集的收摊时间是什么？' }] };
  const withTopic = await assemble(hooks, 'private-first', market, [own]);
  const topic = withTopic.messages.find((message) => message.source.kind === 'ds-bot-memory-recall');
  assert.ok(topic?.source.ids.length);
  assert.match(topic.content[0].text, /收摊时间是十七点/);
  const repeated = await assemble(hooks, 'private-first', market, [own, topic]);
  assert.equal(repeated.messages.some((message) => message.source.kind === 'ds-bot-memory-recall'), false);

  const correctedTopic = '图书市集的收摊时间改为十八点。';
  await runtime.memoryEdit({ botId: 'fish', topic: '行程', text: '图书市集的收摊时间是十七点。', next: correctedTopic });
  const changedTopic = await assemble(hooks, 'private-first', market, [own, topic]);
  const topicUpdate = changedTopic.messages.find((message) => message.source.kind === 'ds-bot-memory-update');
  assert.match(topicUpdate?.content[0].text ?? '', /Changed.*十七点.*十八点/);
  assert.ok(!changedTopic.messages.some((message) => message.source.kind === 'ds-bot-memory-recall'), 'correction is a journal update, not a duplicate recall');
  const queriedTopic = await recall(runtime, 'private-first', { query: '图书市集的收摊时间' });
  assert.match(queriedTopic, /十八点/);
  assert.doesNotMatch(queriedTopic, /十七点/);
  const untouched = await assemble(hooks, 'private-next', query);
  assert.ok(!untouched.messages.some((message) => /图书市集|十八点/.test(message.content[0].text)), 'a part without the recall does not receive a topic correction');
  await runtime.memoryEndpoint('memory-forget', { botId: 'fish', topic: '行程', text: correctedTopic });
  const forgottenTopic = await assemble(hooks, 'private-first', market, [own, topic, topicUpdate]);
  const topicRemoval = forgottenTopic.messages.find((message) => message.source.kind === 'ds-bot-memory-update');
  assert.match(topicRemoval?.content[0].text ?? '', /Removed.*十八点/);

  const { runtime: reopened, hooks: reopenedHooks } = mount();
  assert.match(await recall(reopened, 'private-next', { query: '露营会议' }), /周五.*蓝色帐篷/);
  const refused = await recall(reopened, 'owl-chat', { scope: 'fish', query: '露营会议' });
  assert.match(refused, /That Bot is private/);
  assert.doesNotMatch(refused, /蓝色帐篷/);
  assert.match(await recall(reopened, 'private-next', { scope: 'group', query: '红木桌' }), /no group memory/i);
  assert.match(await recall(reopened, 'group-fish', { scope: 'group', query: '红木桌' }), /选定红木桌/);
  rooms.public.members = [];
  assert.match(await recall(reopened, 'group-fish', { scope: 'group', query: '红木桌' }), /no group memory/i);

  await reopened.memoryEdit({ botId: 'fish', text: first, next: corrected });
  const updated = await recall(runtime, 'private-first', { query: '露营会议' });
  assert.match(updated, /周日.*黄色帐篷/);
  assert.doesNotMatch(updated, /周五|蓝色帐篷/);
  const correction = await assemble(hooks, 'private-first', query, [own]);
  const correctionNote = correction.messages.find((message) => message.source.kind === 'ds-bot-memory-update');
  assert.ok(correctionNote, 'an already open session must see corrections from the memory panel');
  assert.match(correctionNote.content[0].text, /周日.*黄色帐篷/);
  assert.equal(correction.messages.some((message) => message.source.kind === 'ds-bot-own-memory'), false,
    'the existing memory prefix stays stable and receives a separate update');
  await reopened.memoryEndpoint('memory-forget', { botId: 'fish', text: corrected });
  const afterDeletion = await recall(reopened, 'private-next', { query: '露营会议' });
  assert.match(afterDeletion, /Nothing in/);
  assert.doesNotMatch(afterDeletion, /周五|周日|帐篷/);
  const deleted = await assemble(hooks, 'private-first', query, [own, correctionNote]);
  const removalNote = deleted.messages.find((message) => message.source.kind === 'ds-bot-memory-update');
  assert.match(removalNote?.content[0].text ?? '', /removed.*周日.*黄色帐篷/i);
  const later = await assemble(reopenedHooks, 'private-next', query);
  const laterOwn = later.messages.find((message) => message.source.kind === 'ds-bot-own-memory');
  assert.ok(laterOwn);
  assert.doesNotMatch(laterOwn.content[0].text, /周五|周日|帐篷/);
});
