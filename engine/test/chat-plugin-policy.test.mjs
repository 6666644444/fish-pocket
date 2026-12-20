import assert from 'node:assert/strict';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import SystemPrompt from '@deepseek-ai/dsh-system-prompt';
import Tools, { defineTool } from '@deepseek-ai/dsh-tools';
import * as Native from '@deepseek-ai/dsh-tool-executor-native';
import SkillRegistry from '@deepseek-ai/dsh-skill';
import { createScope } from '@deepseek-ai/dsh-scope';
import { chatPluginPreferences, installChatPluginPolicies, setChatPluginPreference, setTonePreference, tonePreference } from '../plugins/learning/chat-plugin-policy.mjs';
import { indexTeam } from '../plugins/learning/dsbot.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';
import { currentTurnUserText } from '../runtime/chat-plugin-support.mjs';
import { patchInstalledModule } from '../runtime/package-compatibility.mjs';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

import { skillProposalRoute } from '../plugins/learning/skill-proposal-tool.mjs';

async function setup(t, promptConfig, withProposals = false) {
  const store = new LearningStore(':memory:');
  const indexed = indexTeam({
    bots: {
      bird: { sessionId: 'bird-now', segments: [{ sessionId: 'bird-old' }] },
      fresh: { id: 'fresh', name: '新鱼' },
    },
    rooms: { group: { members: ['bird'], admin: 'bird', sessions: { bird: 'bird-group' } } },
  });
  const team = { ownerOf: (sessionId) => indexed.sessions.get(sessionId), room: (id) => indexed.rooms.get(id) };
  const ctx = new Context();
  const fibers = [ctx.plugin(SystemPrompt, promptConfig), ctx.plugin(Tools), ctx.plugin(SkillRegistry), ctx.plugin(Native)];
  await new Promise(setImmediate);
  const proposals = withProposals ? skillProposalRoute({ team, companion: { isHeartbeatEngineSession: () => false },
    taskEnd: () => store.taskEndSkillProposalPreference() === true }) : null;
  if (proposals) ctx.tools.register(proposals.tool, { when: proposals.when });
  const policy = ctx.plugin({
    name: 'test-chat-plugin-policy', inject: ['tools'],
    apply: (scope) => installChatPluginPolicies(scope, () => store, team, null, proposals),
  });
  t.after(async () => {
    await policy.dispose();
    for (const fiber of fibers.reverse()) await fiber.dispose();
    store.close();
  });
  await new Promise(setImmediate);
  const agent = (id, origin) => ({ session: { id, header: { origin } } });
  const admit = (agent) => ctx.tools.resolve({ agent, signal: new AbortController().signal });
  return { ctx, store, agent, admit, indexed, team };
}

test('unreadable Bot ownership suspends prefetch and mood until recovery', async (t) => {
  const { ctx, team, agent, admit } = await setup(t);
  const calls = [];
  for (const name of ['feiyu-mood', 'memewiki:prefetch']) {
    ctx.systemPrompt.context({ name, order: 900, text: () => { calls.push(name); return 'context'; } });
  }
  const owner = agent('bird-now');
  const inspect = async () => {
    const toolSet = await admit(owner);
    try { await ctx.systemPrompt.assemble({ agent: owner, scope: owner, toolSet }); }
    finally { toolSet.dispose(); }
  };
  team.resolveOwner = () => ({ known: false });
  await inspect();
  assert.deepEqual(calls, []);
  team.resolveOwner = id => ({ known: true, owner: team.ownerOf(id) });
  await inspect();
  assert.deepEqual(calls.sort(), ['feiyu-mood', 'memewiki:prefetch']);
});

test('Fish Tone follows each Bot or group across their parts, and learning pauses it', async (t) => {
  const { ctx, store, agent, admit } = await setup(t);
  for (const name of ['fish_tone', 'fish_grammar', 'fish_judge', 'search_meme_wiki', 'feedback_meme_wiki', 'other']) {
    ctx.tools.register(defineTool({
      name, description: name, parameters: {}, output: { schema: { type: 'string' } },
      execute: () => name,
    }));
  }
  ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, text: 'stock voice' });
  let moodRuns = 0;
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => { moodRuns += 1; return 'mood context'; } });
  let prefetchRuns = 0;
  ctx.systemPrompt.context({ name: 'memewiki:prefetch', order: 950, text: () => { prefetchRuns += 1; return 'stock prefetch'; } });
  const inspect = async (id, origin) => {
    const owner = agent(id, origin);
    const toolSet = await admit(owner);
    const names = [...toolSet.view(owner).keys()];
    const prompt = await ctx.systemPrompt.assemble({ agent: owner, scope: owner, toolSet });
    toolSet.dispose();
    assert.equal(toolSet.view(owner).size, 0);
    return { names, prompt, voice: prompt.sections.find(({ name }) => name === 'fish-tone:voice')?.text };
  };

  const bot = { kind: 'bot', id: 'bird' };
  assert.deepEqual(tonePreference(store, bot), { enabled: false });
  assert.equal((await inspect('bird-now')).voice, undefined);
  setTonePreference(store, { ...bot, enabled: true });
  const oldPart = await inspect('bird-old');
  assert.equal(oldPart.voice, 'stock voice');
  assert.ok(oldPart.prompt.sections.some(({ name }) => name === 'firefly:chat-voice-priority'));
  assert.ok(oldPart.names.includes('fish_tone'));
  assert.ok(oldPart.names.includes('search_meme_wiki'));
  assert.ok(oldPart.names.includes('other'));
  assert.ok(!oldPart.names.includes('feedback_meme_wiki'));
  assert.ok(oldPart.prompt.sections.some(({ name, text }) => name === 'firefly:memewiki' && text.includes('search_meme_wiki')));
  assert.deepEqual(oldPart.prompt.contexts.map(({ name }) => name), ['feiyu-mood', 'memewiki:prefetch']);
  assert.equal(prefetchRuns, 2);
  assert.equal((await inspect('plain')).voice, undefined);
  const child = await inspect('bird-now', 'subagent');
  assert.equal(child.voice, undefined);
  assert.ok(!child.prompt.sections.some(({ name }) => name === 'firefly:memewiki'));
  assert.ok(child.names.includes('search_meme_wiki'));
  assert.equal((await inspect('bird-group')).voice, undefined);

  // A newly created Bot without a separate `sessionId` field (before first handoff) works too.
  setTonePreference(store, { kind: 'bot', id: 'fresh', enabled: true });
  assert.equal((await inspect('fresh')).voice, 'stock voice');

  const group = { kind: 'room', id: 'group' };
  setTonePreference(store, { ...group, enabled: true });
  assert.ok((await inspect('bird-group')).names.includes('fish_tone'));
  const moodBeforeLearning = moodRuns;
  store.setOwnerMode({ ...group, mode: 'qa' });
  const studying = await inspect('bird-group');
  assert.equal(studying.voice, undefined);
  assert.ok(!studying.names.includes('fish_tone'));
  assert.ok(!studying.prompt.sections.some(({ name }) => name === 'firefly:memewiki'));
  assert.deepEqual(studying.prompt.contexts, []);
  assert.equal(moodRuns, moodBeforeLearning);
  assert.equal((await inspect('bird-now')).voice, oldPart.voice);
  store.setOwnerMode({ ...group, mode: null });
  assert.ok((await inspect('bird-group')).names.includes('fish_tone'));
  assert.ok(moodRuns > moodBeforeLearning);
  setTonePreference(store, { ...bot, enabled: false });
  assert.ok(!(await inspect('bird-now')).names.includes('fish_tone'));
});

test('the real Bot memory tool cannot write private chat content to team memory', async (t) => {
  const { ctx, agent } = await setup(t);
  installModuleRedirects();
  const { install } = await import(new URL('../node_modules/ds-bot/src/host/memory.js', import.meta.url));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-memory-scope-'));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const bot = { id: 'bird', name: 'Bird' };
  const room = { id: 'group', members: [bot.id], admin: bot.id };
  const rt = {
    ctx, home, config: { memoryReview: false }, state: { prefs: {}, bots: { bird: bot }, rooms: { group: room } }, teamTools: [],
    botOf: () => bot, selfOf: () => bot.id, isMain: () => true, chatOf: () => 'bird-now',
    chatOwners: new Map([['bird-now', bot.id], ['bird-old', bot.id]]),
    groupOwners: new Map([['bird-group', { roomId: room.id, botId: bot.id }]]), pastOwners: new Map(),
    roomOf: id => id === room.id ? room : undefined, load: async () => {}, readOnly: () => undefined, isPrivate: () => false,
    clock: () => '20:00', partsOfThread: () => [], warn: (...args) => console.error(...args),
  };
  install(rt);
  const definitions = rt.teamTools.filter(({ name }) => ['bot_remember', 'bot_recall', 'bot_forget'].includes(name));
  const actors = new Map();
  const mounted = ctx.plugin({ name: 'memory-tool-fixture', inject: ['tools'], apply(toolContext) {
    for (const id of ['bird-now', 'bird-old', 'bird-group']) {
      const actor = { ...agent(id), id };
      const scope = createScope(toolContext, actor);
      actor.ctx = scope.ctx;
      for (const tool of definitions) actor.ctx.tools.register(tool);
      actors.set(id, actor);
    }
  } });
  await mounted;
  t.after(() => mounted.dispose());
  async function call(id, name, args) {
    const actor = actors.get(id);
    assert.ok(actor);
    const signal = new AbortController().signal;
    const toolSet = await actor.ctx.tools.resolve({ agent: actor, signal });
    try {
      const batch = await actor.ctx.tools.execute({ agent: actor, signal, toolSet,
        calls: [{ type: 'tool-call', id: 'memory-fixture', name, arguments: JSON.stringify(args) }] });
      return batch.results[0].result;
    } finally { toolSet.dispose(); }
  }
  const text = 'Our selected photograph is called Early Rain.';
  const reply = await call('bird-now', 'bot_remember', { text, scope: '「共享」' });
  assert.equal(reply.isError, true, JSON.stringify(reply.content));
  assert.match(reply.content.map(({ text }) => text).join(' '), /separate user action/i);
  const shared = await call('bird-old', 'bot_recall', { query: 'Early Rain', scope: 'team' });
  assert.doesNotMatch(shared.content.map(({ text }) => text).join(' '), /Our selected photograph/);
  for (const scope of [undefined, 'own']) {
    const own = await call('bird-now', 'bot_remember', { text, scope });
    assert.equal(own.isError, false, JSON.stringify(own.content));
  }
  const recalled = await call('bird-old', 'bot_recall', { query: 'Early Rain', scope: 'own' });
  assert.match(recalled.content.map(({ text }) => text).join(' '), /Our selected photograph/);
  const crossChannel = await call('bird-group', 'bot_forget', { entry: 'Early Rain', scope: 'own' });
  assert.equal(crossChannel.isError, true);
  assert.match(crossChannel.content.map(({ text }) => text).join(' '), /separate user action/i);
  for (const scope of [undefined, 'group']) {
    const groupWrite = await call('bird-group', 'bot_remember', { text: 'The group exhibition opens in August.', scope });
    assert.equal(groupWrite.isError, false, JSON.stringify(groupWrite.content));
  }
  const localDelete = await call('bird-old', 'bot_forget', { entry: 'Early Rain', scope: 'own' });
  assert.equal(localDelete.isError, false, JSON.stringify(localDelete.content));
});

test('only the mood judge request receives the extra evidence rule', async (t) => {
  const { ctx, store } = await setup(t);
  const request = () => ({ sessionId: 'bird-now', system: 'judge', messages: [{
    source: { kind: 'plugin', plugin: 'dsh-feiyu-mood' },
  }] });
  const stream = (options) => ctx.waterfall('llm/stream', options, async function* () {
    yield { type: 'text-delta', text: options.system };
  });
  const result = (options) => Array.fromAsync(stream(options));
  const ordinary = Object.freeze({ ...request(), messages: Object.freeze([{ source: { kind: 'user' } }]) });
  assert.equal((await result(ordinary))[0].text, 'judge');
  assert.match((await result(request()))[0].text, /不单独作为情绪变化的证据/);
  store.setOwnerMode({ kind: 'bot', id: 'bird', mode: 'qa' });
  assert.equal((await result(request()))[0].reason.kind, 'aborted');
  assert.equal((await result(ordinary))[0].text, 'judge');
});

test('Fish Tone Flavor follows the resolved chat and pauses for learning even without a voice section', async (t) => {
  const { ctx, store, agent, admit } = await setup(t);
  for (const name of ['fish_flavor', 'fish_meme']) {
    ctx.tools.register(defineTool({
      name, description: name, parameters: {}, output: { schema: { type: 'string' } },
      execute: () => name,
    }));
  }
  const bot = { kind: 'bot', id: 'bird' };
  const room = { kind: 'room', id: 'group' };
  ctx.systemPrompt.section({ name: 'fish-tone:flavor', order: 921, text: 'stock flavor' });
  const inspect = async (id, origin) => {
    const owner = agent(id, origin);
    const toolSet = await admit(owner);
    try {
      const { sections } = await ctx.systemPrompt.assemble({ agent: owner, scope: owner, toolSet });
      return {
        flavor: sections.find(({ name }) => name === 'fish-tone:flavor')?.text,
        voice: sections.find(({ name }) => name === 'fish-tone:voice')?.text,
        tools: [...toolSet.view(owner).keys()].filter((name) => name === 'fish_flavor' || name === 'fish_meme'),
      };
    } finally { toolSet.dispose(); }
  };
  const off = { flavor: undefined, voice: undefined, tools: [] };
  assert.deepEqual(await inspect('bird-now'), off);
  setTonePreference(store, { ...bot, enabled: true });
  setTonePreference(store, { ...room, enabled: true });
  for (const id of ['bird-now', 'bird-old', 'bird-group']) {
    const active = await inspect(id);
    assert.equal(active.flavor, 'stock flavor');
    assert.deepEqual(active.tools.sort(), ['fish_flavor', 'fish_meme']);
  }
  assert.deepEqual(await inspect('plain'), off);
  assert.deepEqual(await inspect('bird-now', 'subagent'), off);
  store.setOwnerMode({ ...room, mode: 'qa' });
  assert.deepEqual(await inspect('bird-group'), off);
  ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, text: 'stock voice' });
  assert.equal((await inspect('bird-now')).voice, 'stock voice');
  store.setOwnerMode({ ...bot, mode: 'qa' });
  assert.deepEqual(await inspect('bird-now'), off);
});

test('native settings default to stock tone and prefetch on, can turn both off, and preserve one-shot mood across refreshContext', async (t) => {
  const { ctx, store, agent, admit } = await setup(t);
  const bot = { kind: 'bot', id: 'bird' };
  setTonePreference(store, { ...bot, enabled: true });
  ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, text: 'stock voice' });
  let lookups = 0;
  ctx.systemPrompt.context({ name: 'memewiki:prefetch', order: 950, text: () => { lookups += 1; return 'stock entry'; } });
  let moodPending = true;
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => {
    if (!moodPending) return '';
    moodPending = false;
    return '[当前心情] 心情很不错';
  } });
  const inspect = async (origin) => {
    const owner = agent('bird-now', origin);
    const toolSet = await admit(owner);
    try {
      const assembled = await ctx.systemPrompt.assemble({ agent: owner, scope: owner, toolSet });
      const refreshed = ctx.systemPrompt.refreshContext(assembled, { agent: owner, scope: owner });
      return { assembled, refreshed };
    } finally { toolSet.dispose(); }
  };
  assert.deepEqual(chatPluginPreferences(store), { memePrefetch: true, toneOriginal: true, intelligentLayout: true });
  assert.throws(() => setChatPluginPreference(store, { key: 'other', enabled: true }), /choose a chat plugin setting/);

  const first = await inspect();
  assert.equal(first.assembled.sections.find(({ name }) => name === 'fish-tone:voice')?.text, 'stock voice');
  assert.equal(first.assembled.contexts.find(({ name }) => name === 'memewiki:prefetch')?.text, 'stock entry');
  // One-shot feiyu-mood must survive refreshContext() right before LLM request admission.
  assert.equal(first.refreshed.contexts.find(({ name }) => name === 'feiyu-mood')?.text, '[当前心情] 心情很不错');
  assert.ok(lookups >= 1);

  // Next turn with no new mood update does not repeat the consumed mood note.
  const second = await inspect();
  assert.equal(second.refreshed.contexts.find(({ name }) => name === 'feiyu-mood')?.text ?? '', '');

  // Explicitly turning preferences off switches to lightweight tone prompt and disables prefetch.
  setChatPluginPreference(store, { key: 'memePrefetch', enabled: false });
  setChatPluginPreference(store, { key: 'toneOriginal', enabled: false });
  assert.deepEqual(chatPluginPreferences(store), { memePrefetch: false, toneOriginal: false, intelligentLayout: true });
  const lookupsBefore = lookups;
  const muted = await inspect();
  assert.match(muted.assembled.sections.find(({ name }) => name === 'fish-tone:voice')?.text, /natural and conversational/);
  assert.equal(muted.assembled.contexts.find(({ name }) => name === 'memewiki:prefetch'), undefined);
  assert.equal(lookups, lookupsBefore);

  assert.equal((await inspect('subagent')).assembled.contexts.length, 0);
  setChatPluginPreference(store, { key: 'memePrefetch', enabled: true });
  moodPending = true;
  store.setOwnerMode({ ...bot, mode: 'qa' });
  const learning = await inspect();
  assert.equal(learning.assembled.sections.find(({ name }) => name === 'fish-tone:voice'), undefined);
  assert.equal(learning.assembled.contexts.length, 0);
  assert.equal(moodPending, true, 'learning mode pauses mood before it consumes its one-shot state');
});

test('claimed turn messages feed MemeWiki prefetch before session log append and clear across turns', async (t) => {
  const { ctx, agent } = await setup(t);
  const owner = agent('bird-now');
  ctx.emit('agent/inbox/claimed', {
    agent: owner,
    turn: 1,
    message: { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '蓝色大肥鱼是什么梗' }] },
  });
  assert.equal(currentTurnUserText('bird-now'), '蓝色大肥鱼是什么梗');

  // A new turn opened by a schedule reminder clears stale text from turn 1.
  ctx.emit('agent/inbox/claimed', {
    agent: owner,
    turn: 2,
    message: { role: 'user', source: { kind: 'schedule' }, content: [{ type: 'text', text: '[SCHEDULE]' }] },
  });
  assert.equal(currentTurnUserText('bird-now'), '');

  // Group relay extracts the user's line in the current round.
  ctx.emit('agent/inbox/claimed', {
    agent: owner,
    turn: 3,
    message: {
      role: 'user',
      source: { kind: 'bot', form: 'relay', role: 'room' },
      content: [{ type: 'text', text: '[Group chat]\n\nThis round so far (oldest first):\nUser: 蓝色大肥鱼' }],
    },
  });
  assert.equal(currentTurnUserText('bird-now'), '蓝色大肥鱼');

  ctx.emit('agent/turn-stopping', { agent: owner });
  assert.equal(currentTurnUserText('bird-now'), '');

  const message = (text) => ({ role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text }] });
  ctx.emit('agent/inbox/claimed', { agent: owner, turn: 4, message: message('这轮会中止') });
  ctx.emit('session/event', owner.session, { type: 'turn/end', data: { turn: 4, reason: { kind: 'aborted' } } });
  assert.equal(currentTurnUserText('bird-now'), '', 'aborted turns do not pass through turn-stopping');
  ctx.emit('agent/inbox/claimed', { agent: owner, turn: 5, message: message('当前的查询') });
  ctx.emit('session/event', owner.session, { type: 'turn/end', data: { turn: 4, reason: { kind: 'aborted' } } });
  assert.equal(currentTurnUserText('bird-now'), '当前的查询', 'an old event cannot clear the next turn');
  ctx.emit('session/event', owner.session, { type: 'turn/end', data: { turn: 5, reason: { kind: 'error' } } });
  assert.equal(currentTurnUserText('bird-now'), '');
});

test('refresh restores a one-shot mood only within its original live turn and scope', async (t) => {
  const { ctx, store, agent } = await setup(t);
  let pending = true;
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => {
    if (!pending) return '';
    pending = false;
    return 'private mood note';
  } });
  const owner = agent('bird-now');
  const turn = new AbortController();
  const withinTurn = { agent: owner, scope: owner, signal: turn.signal };
  const original = await ctx.systemPrompt.assemble(withinTurn);
  const mood = (context) => ctx.systemPrompt.refreshContext(original, context).contexts.find(({ name }) => name === 'feiyu-mood')?.text ?? '';
  assert.equal(mood(withinTurn), 'private mood note');
  const other = agent('fresh');
  assert.equal(mood({ ...withinTurn, agent: other, scope: other }), '');
  assert.equal(mood({ ...withinTurn, signal: new AbortController().signal }), '');
  const unsuppress = ctx.systemPrompt.suppressRuntimeContext();
  try { assert.equal(mood(withinTurn), ''); } finally { unsuppress(); }
  const subagent = agent('bird-now', 'subagent');
  assert.equal(mood({ ...withinTurn, agent: subagent, scope: subagent }), '');
  assert.equal(mood(withinTurn), 'private mood note', 'an unrelated refresh cannot revoke the valid request');
  store.setOwnerMode({ kind: 'bot', id: 'bird', mode: 'qa' });
  assert.equal(mood(withinTurn), '');
  store.setOwnerMode({ kind: 'bot', id: 'bird', mode: null });
  turn.abort();
  assert.equal(mood(withinTurn), '');
});

test('a live Bot session cannot reuse its accepted mood after reassignment or a learning pause', async (t) => {
  const { ctx, store, agent, indexed } = await setup(t);
  const active = agent('bird-now');
  const context = { agent: active, scope: active, signal: new AbortController().signal };
  let pending;
  ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: () => {
    const text = pending;
    pending = '';
    return text;
  } });
  const assemble = async (text) => {
    pending = text;
    return ctx.systemPrompt.assemble(context);
  };
  const refresh = (assembly) => ctx.systemPrompt.refreshContext(assembly, context).contexts
    .find(({ name }) => name === 'feiyu-mood')?.text ?? '';
  const original = await assemble('original owner mood');
  assert.equal(refresh(original), 'original owner mood');
  const saved = indexed.sessions.get(active.session.id);
  indexed.sessions.set(active.session.id, { ...saved, botId: 'fresh' });
  assert.equal(refresh(original), '');
  indexed.sessions.set(active.session.id, saved);
  assert.equal(refresh(original), '', 'the old accepted mood remains revoked');

  const next = await assemble('newly accepted mood');
  assert.equal(refresh(next), 'newly accepted mood');
  store.setOwnerMode({ kind: 'bot', id: 'bird', mode: 'qa' });
  assert.equal(refresh(next), '');
  store.setOwnerMode({ kind: 'bot', id: 'bird', mode: null });
  assert.equal(refresh(next), '', 'resuming normal chat does not revive the pre-pause mood');
  assert.equal(refresh(await assemble('later mood')), 'later mood');
});

test('the pinned DS Bot assembly softens stock office tone without rewriting the user’s instructions', async (t) => {
  const { ctx, agent, admit } = await setup(t, { personaPrefix: 'You are a coding agent powered by the {{model}} model.' });
  const promptUrl = new URL('./src/host/prompt.js', import.meta.resolve('ds-bot/package.json'));
  installModuleRedirects();
  const unknown = { format: 'module', source: fs.readFileSync(promptUrl, 'utf8') + '\n// unrecognized source' };
  assert.equal(patchInstalledModule(promptUrl.href, unknown), unknown);
  const { install } = await import(promptUrl);
  const instructions = [
    '## You are the Main Bot (Chief of Staff)',
    "- You run the user's Bot team: you decide who does what, create new Bots, and report back.",
    '- Chat like a teammate texting: short sentences, often two or three short messages instead of one long one, no headings.',
    '用户明确要求：闲聊时像朋友，复杂报告用标题。',
  ].join('\n');
  const fiber = ctx.plugin({
    name: 'pinned-bot-prompt', inject: ['systemPrompt'],
    apply: (scope) => install({ ctx: scope, selfOf: (id) => ['bird-now', 'bird-group'].includes(id) ? 'bird' : undefined,
      botOf: (id) => id === 'bird' ? { name: '小爱', role: "a Bot on the user's team in DS Bot.", instructions } : undefined,
      roomOf: (id) => id === 'group' ? { id } : undefined, isMain: () => true }),
  });
  t.after(() => fiber.dispose());
  await new Promise(setImmediate);
  const assemble = async (id) => {
    const owner = { ...agent(id), id };
    const toolSet = await admit(owner);
    try {
      const { sections } = await ctx.systemPrompt.assemble({ agent: owner, scope: owner, toolSet });
      return Object.fromEntries(sections.map(({ name, text }) => [name, text]));
    } finally { toolSet.dispose(); }
  };
  const fields = await assemble('bird-now');
  assert.equal(fields['deployment:persona-prefix'], 'You are a personal AI assistant powered by the {{model}} model.');
  assert.doesNotMatch(fields['bot-team-rules'], /Chat like a teammate texting|no headings/);
  assert.match(fields['bot-team-rules'], /Call list_bots whenever you need to know who exists/);
  assert.match(fields['bot-team-rules'], /write it out in full in the chat/);
  assert.ok(fields['bot-identity'].includes(instructions));
  assert.match(fields['bot-identity'], /You are 小爱, the user's personal AI Bot\. Your role: a Bot on the user's team in DS Bot\./);
  assert.match(fields['bot-identity'], /## You are the Main Bot\n- You can coordinate/);
  assert.match(fields['bot-identity'], /load the ds-bot-maintenance skill/i);
  assert.deepEqual(await assemble('bird-group'), fields);
  const relay = await assemble('group');
  assert.match(relay['bot-identity'], /call group_relay exactly once/);
  assert.match(relay['deployment:persona-prefix'], /^You are a coding agent/);
  const ordinary = await assemble('ordinary');
  assert.match(ordinary['deployment:persona-prefix'], /^You are a coding agent/);
});

test('the packaged Fish Tone and Flavor modules preserve stock voice through pause and resume', async (t) => {
  const configured = process.env.FIREFLY_CHAT_PLUGIN_TEST_ROOT;
  const root = configured ? pathToFileURL(path.resolve(configured) + path.sep)
    : new URL('../../app/build/nodejs-project/chat-plugins/', import.meta.url);
  const toneUrl = new URL('dsh-fish-tone/lib/index.js', root);
  const flavorUrl = new URL('dsh-fish-tone-flavor/lib/index.js', root);
  if (!configured && !fs.existsSync(toneUrl) && !fs.existsSync(flavorUrl)) return t.skip('stage the pinned chat bundle first');

  // Capture the original prompt from the unmodified plugin rather than using a
  // substitute string. Import the packaged copies through the normal load hook.
  const scope = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-tone-test-'));
  t.after(() => fs.rmSync(scope, { recursive: true, force: true }));
  const stockRoot = path.join(scope, 'stock-tone');
  fs.cpSync(new URL('../', toneUrl), stockRoot, { recursive: true });
  fs.writeFileSync(path.join(stockRoot, 'config.json'), '{"enabled":true}');
  const configKeys = ['DSH_FISH_TONE_CONFIG', 'DSH_FISH_TONE_FLAVOR_CONFIG'];
  const previous = configKeys.map(key => process.env[key]);
  for (const key of configKeys) delete process.env[key];
  t.after(() => configKeys.forEach((key, i) => {
    if (previous[i] === undefined) delete process.env[key];
    else process.env[key] = previous[i];
  }));
  const stock = await import(pathToFileURL(path.join(stockRoot, 'lib', 'index.js')));
  const stockSections = new Map();
  stock.apply({ inject: (services, apply) => {
    if (!services.includes('systemPrompt')) return;
    apply({ systemPrompt: { section: ({ name, text }) => { stockSections.set(name, text); } }, effect: () => {} });
  } }, { enabled: true });
  const stockVoice = stockSections.get('fish-tone:voice');
  assert.match(stockVoice, /说话的松紧/);

  const { ctx, store, agent, admit } = await setup(t);
  installModuleRedirects();
  // The runtime compatibility hook matches node_modules paths, like the profile links.
  const modules = path.join(scope, 'node_modules');
  for (const [name, url] of [['dsh-fish-tone', toneUrl], ['dsh-fish-tone-flavor', flavorUrl]]) {
    fs.cpSync(new URL('../', url), path.join(modules, name), { recursive: true });
    // Use only fixture settings; the upstream package reads its own config at import.
    fs.writeFileSync(path.join(modules, name, 'config.json'), JSON.stringify({ enabled: true, rate: 'high' }));
  }
  for (const name of ['dsh-fish-tone', 'dsh-fish-tone-flavor']) {
    const plugin = await import(pathToFileURL(path.join(modules, name, 'lib', 'index.js')));
    const fiber = ctx.plugin(plugin);
    t.after(() => fiber.dispose());
  }
  await new Promise(setImmediate);

  const owner = { kind: 'bot', id: 'bird' };
  setTonePreference(store, { ...owner, enabled: true });
  const inspect = async (id) => {
    const active = agent(id);
    const toolSet = await admit(active);
    try {
      const { sections } = await ctx.systemPrompt.assemble({ agent: active, scope: active, toolSet });
      return {
        voice: sections.find(({ name }) => name === 'fish-tone:voice')?.text,
        flavor: sections.find(({ name }) => name === 'fish-tone:flavor')?.text,
        tools: [...toolSet.view(active).keys()].filter(name => name.startsWith('fish_')).sort(),
      };
    } finally { toolSet.dispose(); }
  };
  const active = await inspect('bird-now');
  assert.equal(active.voice, stockVoice);
  assert.match(active.flavor, /明显使用（高）/);
  assert.deepEqual(active.tools, ['fish_flavor', 'fish_grammar', 'fish_judge', 'fish_meme', 'fish_tone']);
  const off = { voice: undefined, flavor: undefined, tools: [] };
  assert.deepEqual(await inspect('bird-group'), off);
  store.setOwnerMode({ ...owner, mode: 'qa' });
  assert.deepEqual(await inspect('bird-now'), off);
  store.setOwnerMode({ ...owner, mode: null });
  assert.deepEqual(await inspect('bird-old'), active);
  setChatPluginPreference(store, { key: 'toneOriginal', enabled: false });
  const simplified = await inspect('bird-now');
  assert.match(simplified.voice, /natural and conversational/);
  assert.deepEqual(simplified, { ...active, voice: simplified.voice });
  setChatPluginPreference(store, { key: 'toneOriginal', enabled: true });
  assert.deepEqual(await inspect('bird-now'), active);
  setTonePreference(store, { ...owner, enabled: false });
  assert.deepEqual(await inspect('bird-now'), off);
});

test('bundled chat plugin compatibility patches apply cleanly to feiyu-mood and memewiki', () => {
  const root = new URL('../../app/build/nodejs-project/chat-plugins/', import.meta.url);
  const moodFile = new URL('dsh-feiyu-mood/lib/index.js', root);
  const memeFile = new URL('dsh-memewiki/lib/index.js', root);
  if (!fs.existsSync(moodFile) || !fs.existsSync(memeFile)) return;
  const moodPatched = patchInstalledModule(
    pathToFileURL('/tmp/node_modules/dsh-feiyu-mood/lib/index.js').href,
    { format: 'module', source: fs.readFileSync(moodFile) },
  );
  assert.match(moodPatched.source, /'skill-catalog', 'model-selection'/);
  const memePatched = patchInstalledModule(
    pathToFileURL('/tmp/node_modules/dsh-memewiki/lib/index.js').href,
    { format: 'module', source: fs.readFileSync(memeFile) },
  );
  assert.match(memePatched.source, /currentTurnUserText\(session\?\.id\)/);
});

test('a private opt-in exposes task-end only to the admitted Bot, without changing other steps', async (t) => {
  const { ctx, store, agent, admit } = await setup(t, undefined, true);
  const bot = agent('bird-now');
  const group = agent('bird-group');
  const name = 'propose_learning_skill';
  const read = (a, set) => ctx.tools.schemas(a, set).find(s => s.name === name);
  const off = await admit(bot);
  assert.deepEqual(read(bot, off).parameters.properties.trigger.enum, ['requested']);
  assert.doesNotMatch(read(bot, off).description, /task-end/);
  store.updateSettings({ taskEndSkillProposals: true });
  const on = await admit(bot);
  assert.deepEqual(read(bot, on).parameters.properties.trigger.enum, ['requested', 'task-end']);
  assert.ok(read(bot, on).parameters.required.includes('trigger'));
  assert.deepEqual(read(bot, off).parameters.properties.trigger.enum, ['requested']);
  const room = await admit(group);
  assert.deepEqual(read(group, room).parameters.properties.trigger.enum, ['requested']);
  assert.equal(read(bot, room), undefined);
  store.updateSettings({ taskEndSkillProposals: false });
  const again = await admit(bot);
  assert.deepEqual(read(bot, again), read(bot, off));
  for (const set of [off, on, room, again]) {
    set.dispose();
    assert.equal(read(bot, set), undefined);
  }
});
