// Learning modes of Bots and group chats (batch 2): dsbot.mjs reads ds-bot's saved team, the
// turn note follows the Bot or the group, the group's admin teaches. The team file is built
// in ds-bot 0.3.8's own shape (src/host/store.js, index.js), and the messages carry the
// sources ds-bot 0.3.8 and DSH give them (delivery.js relays, dsh-schedule 'schedule').
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { isRemoteJsonValue } from '@deepseek-ai/dsh-typert-protocol';
import Learning, { ROUTE, pausedResearchNote, quizAllowed, turnNote } from '../plugins/learning/index.mjs';
import { TeamIndex, indexTeam, learningOwner, learningTurn, ownerKey, teamFile } from '../plugins/learning/dsbot.mjs';
import { TOOL as QUIZ } from '../plugins/learning/quiz-tool.mjs';
import { LearningStore, SCHEMA_VERSION } from '../plugins/learning/store.mjs';
import { dumpLibrary, importLibrary } from '../plugins/learning/portable.mjs';

const temp = (prefix) => fs.mkdtempSync(path.join(os.tmpdir(), prefix));

/** A team as ds-bot 0.3.8 saves it: two Bots, one of them with an earlier part, and a group. */
function team({ admin = 'bot-hei', mode = 'admin', members = ['bot-hei', 'bot-test'] } = {}) {
  return {
    version: 9,
    bots: {
      'bot-hei': { id: 'bot-hei', name: '嘿', sessionId: 's-hei-2', segments: [{ sessionId: 's-hei-1', at: 1 }] },
      'bot-test': { id: 'bot-test', name: '测试', sessionId: 's-test', openParts: [{ sessionId: 's-test-open', segments: [] }] },
    },
    rooms: {
      'room-g3': {
        id: 'room-g3', name: '高三', members, ...(admin ? { admin } : {}), mode,
        sessionId: 's-room', parts: [{ sessionId: 's-room-old' }],
        sessions: { 'bot-hei': 's-g3-hei', 'bot-test': 's-g3-test' },
        segments: { 'bot-test': [{ sessionId: 's-g3-test-old' }] },
        log: [], seen: {},
      },
    },
  };
}

function home(state = team()) {
  const dir = temp('dsh-learning-team-');
  fs.mkdirSync(path.join(dir, 'bot'), { recursive: true });
  fs.writeFileSync(teamFile(dir), JSON.stringify(state));
  return dir;
}

const writeTeam = (dir, state) => {
  fs.writeFileSync(teamFile(dir), JSON.stringify(state));
  const later = new Date(Date.now() + 5_000);
  fs.utimesSync(teamFile(dir), later, later);
};

function plugin(dir, options = {}) {
  const routes = new Map();
  const handlers = new Map();
  const tools = [];
  const disposers = [];
  const ctx = {
    effect: (run) => { const dispose = run(); if (dispose) disposers.push(dispose); },
    on: (name, handler) => { handlers.set(name, handler); },
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => {}; } } },
    tools: { register: (tool, options) => { tools.push({ tool, options }); return () => {}; } },
  };
  const instance = new Learning(ctx, { file: path.join(dir, 'learning', 'learning.db'), embedder: null, services: {}, ...options });
  const post = async (method, body) => {
    const response = await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, { method: 'POST', body: JSON.stringify(body ?? {}) }));
    return { status: response.status, body: await response.json() };
  };
  const preStep = handlers.get('agent/pre-step');
  const step = (sessionId, messages, agent = { session: { id: sessionId, header: {} } }, number = 1, extra = {}) =>
    preStep({ agent, messages, step: number, signal: { aborted: false }, ...extra.position }, extra.next ?? (async () => ({ kind: 'proceed', messages })));
  const notes = async (sessionId, messages) => (await step(sessionId, messages)).messages.slice(messages.length);
  const quizEntry = tools.find((t) => t.tool.name === QUIZ);
  const quizWhen = quizEntry.options.when;
  const quizTool = quizEntry.tool;
  const modeTool = tools.find((t) => t.tool.name === 'learning_mode');
  const proposal = tools.find((t) => t.tool.name === 'propose_learning_skill');
  return { instance, tools, post, notes, quizWhen, quizTool, modeTool, proposal, step, event: handlers.get('session/event'), dispose: () => disposers.reverse().forEach((dispose) => dispose()) };
}

const user = (text) => ({ role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text }] });
const relay = (role, text, extra = {}) => ({ role: 'user', source: { kind: 'bot', form: 'relay', role, exchangeId: 'x', senderName: 'You', ...extra }, content: [{ type: 'text', text }] });
const reminder = () => ({ role: 'user', source: { kind: 'schedule' }, content: [{ type: 'text', text: '[SCHEDULE REMINDER]\nThis is a scheduled message from the user' }] });
const names = (list) => list.flatMap((m) => m.source.sections.map((s) => s.name));
const text = (list) => list.map((m) => m.content[0].text).join('\n');

test('a live learner can stage one reviewed-later skill without installing it', async (t) => {
  const dir = home();
  const catalog = path.join(dir, 'skills');
  const p = plugin(dir, { skillsDir: catalog });
  t.after(() => {
    p.dispose();
    fs.rmSync(dir, { recursive: true, force: true });
  });
  const agent = { session: { id: 's-hei-2', header: {} } };
  const controller = new AbortController();
  const { signal } = controller;
  const args = { name: 'check-a-graph', description: 'Check a plotted vertex', body: 'Confirm the minimum against the input.' };
  const extra = { position: { signal, turn: 5 } };
  const stage = (value = args) => p.proposal.tool.execute(value, { agent, signal });
  const userMessage = user('Save this proven method.');
  assert.equal(p.proposal.options.when({ agent }), true);
  assert.equal(p.proposal.options.when({ agent: { session: { id: 's-hei-2', header: { origin: 'subagent' } } } }), false);
  await p.step(agent.session.id, [reminder()], agent, 1, extra);
  await assert.rejects(async () => stage(), /current learner turn/);
  await p.step(agent.session.id, [userMessage], agent, 1, { ...extra, next: async () => ({ kind: 'proceed', messages: [] }) });
  await assert.rejects(async () => stage(), /current learner turn/);
  await p.step(agent.session.id, [userMessage], agent, 1, extra);
  await p.step(agent.session.id, [], agent, 2, extra);
  await assert.rejects(async () => stage({ ...args, body: 'a'.repeat(12_001) }), /12000/);
  fs.mkdirSync(catalog);
  fs.writeFileSync(path.join(catalog, 'existing.md'), 'owned by the user');
  await assert.rejects(async () => stage({ ...args, name: 'existing' }), /already exists/);
  const staged = await stage();
  assert.equal(staged.status, 'pending-review');
  assert.deepEqual(fs.readdirSync(catalog), ['existing.md']);
  const inbox = path.join(dir, 'firefly-skill-candidates');
  assert.deepEqual(fs.readdirSync(inbox), [`${staged.digest}.json`]);
  assert.equal(JSON.parse(fs.readFileSync(path.join(inbox, `${staged.digest}.json`), 'utf8')).skill.body, args.body);
  await assert.rejects(async () => stage({ ...args, name: 'another-skill' }), /already staged/);
  await p.step(agent.session.id, [userMessage], agent, 1, extra);
  await assert.rejects(async () => stage({ ...args, name: 'another-skill' }), /already staged/);
  p.event(agent.session, { type: 'turn/end', data: { turn: 5 } });
  await assert.rejects(async () => stage(), /current learner turn/);

  const mixed = { position: { signal, turn: 6 } };
  await p.step(agent.session.id, [userMessage, reminder()], agent, 1, mixed);
  await assert.rejects(async () => stage(), /current learner turn/);
  await p.step(agent.session.id, [{ ...userMessage, source: undefined }], agent, 1, mixed);
  await assert.rejects(async () => stage(), /current learner turn/);
  await p.step(agent.session.id, [userMessage], agent, 1, mixed);
  await p.step(agent.session.id, [reminder()], agent, 2, mixed);
  await p.step(agent.session.id, [], agent, 3, mixed);
  await assert.rejects(async () => stage(), /current learner turn/);

  await p.step(agent.session.id, [userMessage], agent, 1, { position: { signal, turn: 7 } });
  const reassignedTeam = team();
  reassignedTeam.bots['bot-hei'].sessionId = 's-new';
  reassignedTeam.bots['bot-test'].sessionId = 's-hei-2';
  writeTeam(dir, reassignedTeam);
  await assert.rejects(async () => stage(), /current learner turn/);
  controller.abort();
  await assert.rejects(async () => stage(), { name: 'AbortError' });
  assert.deepEqual(fs.readdirSync(inbox), [`${staged.digest}.json`]);
});

// Reading the team

test('opt-in task drafts require live local results and survive only a completed learner turn', async (t) => {
  const dir = home();
  const catalog = path.join(dir, 'skills');
  const inbox = path.join(dir, 'firefly-skill-candidates');
  const p = plugin(dir, { skillsDir: catalog, taskEndSkillProposals: true });
  t.after(() => { p.dispose(); fs.rmSync(dir, { recursive: true, force: true }); });
  const session = { id: 's-hei-2', header: {}, isOwnSeq: (seq) => seq >= 100 };
  const agent = { session };
  const args = { trigger: 'task-end', name: 'compare-graph-points', description: 'Compare graph points',
    whenToUse: 'Two checked vertices', body: 'Use the verified input and record the difference.' };
  const open = async (turn) => {
    const { signal } = new AbortController();
    const position = { turn, signal };
    await p.step(session.id, [user('Compare these graphs.')], agent, 1, { position });
    return { position, stage: async (value = args) => p.proposal.tool.execute(value, { agent, signal }) };
  };
  const result = (turn, seq, isError = false) => p.event(session, { type: 'tool/result', seq, data: { turn, message: { isError } } });
  const end = (turn, kind) => p.event(session, { type: 'turn/end', seq: 120, data: { turn, reason: { kind } } });
  const first = await open(10);
  result(10, 12); // inherited event
  result(9, 101); // previous turn
  result(10, 102, true);
  result(10, 103);
  await assert.rejects(first.stage, /two successful local tool results/);
  result(10, 104);
  await assert.rejects(() => first.stage({ ...args, trigger: undefined }), /missing required property "trigger"/);
  assert.equal(fs.existsSync(inbox), false, 'a missing trigger must not fall through to immediate staging');
  await assert.rejects(() => first.stage({ ...args, description: '   ' }), /description is empty/);
  assert.equal((await first.stage()).status, 'waiting-for-successful-turn');
  assert.equal(fs.existsSync(inbox), false);
  end(10, 'aborted');
  assert.equal(fs.existsSync(inbox), false);

  const interrupted = await open(11);
  result(11, 105);
  result(11, 106);
  await interrupted.stage();
  await p.step(session.id, [reminder()], agent, 2, { position: interrupted.position });
  end(11, 'completed');
  assert.equal(fs.existsSync(inbox), false);

  const capped = await open(13);
  result(13, 107);
  result(13, 108);
  assert.equal((await capped.stage()).status, 'waiting-for-successful-turn');
  end(13, 'max-tokens');
  assert.equal(fs.existsSync(inbox), false, 'a model reaching the output limit must not leave a reviewable draft');

  const failedAfterDraft = await open(14);
  result(14, 107);
  result(14, 108);
  await failedAfterDraft.stage();
  result(14, 109, true);
  end(14, 'completed');
  assert.equal(fs.existsSync(inbox), false, 'a normal turn ending cannot vouch for a method that failed after staging');

  session.header.delegationDepth = 1;
  const delegated = await open(15);
  await assert.rejects(delegated.stage, /current learner turn/);
  delete session.header.delegationDepth;

  const restoredOwner = await open(16);
  result(16, 107);
  result(16, 108);
  await restoredOwner.stage();
  session.header.delegationDepth = 1;
  result(16, 109);
  delete session.header.delegationDepth;
  end(16, 'completed');
  assert.equal(fs.existsSync(inbox), false, 'a later return to the original owner must not revive a draft');

  const completed = await open(12);
  result(12, 107);
  result(12, 108);
  const queued = await completed.stage();
  assert.deepEqual(await completed.stage({ ...args, description: ` ${args.description} ` }), queued,
    'a semantic replay should return the same pending status without asking the model to recover');
  assert.equal(queued.installed, false);
  assert.equal(fs.existsSync(inbox), false);
  await assert.rejects(() => completed.stage({ ...args, body: 'Different draft.' }), /already staged/);
  await assert.rejects(() => completed.stage({ ...args, trigger: 'requested' }), /already staged/);
  result(12, 109); // a replay must not replace the original evidence
  assert.deepEqual(await completed.stage(), queued);
  end(12, 'completed');
  end(12, 'completed');
  const drafts = fs.readdirSync(inbox);
  assert.equal(drafts.length, 1);
  assert.equal(fs.existsSync(catalog), false);
  const draft = JSON.parse(fs.readFileSync(path.join(inbox, drafts[0]), 'utf8'));
  assert.deepEqual(draft.provenance, { kind: 'completed-task', turn: 12, toolResultEvents: [107, 108] });
  assert.equal(draft.skill.body, args.body);
});

test('the team index: Bot chats with every part, member Sessions, the group\'s own Session', () => {
  const index = indexTeam(team());
  assert.deepEqual(index.sessions.get('s-hei-2'), { kind: 'bot', botId: 'bot-hei' });
  assert.deepEqual(index.sessions.get('s-hei-1'), { kind: 'bot', botId: 'bot-hei' }, 'an earlier part');
  assert.deepEqual(index.sessions.get('s-test-open'), { kind: 'bot', botId: 'bot-test' }, 'a part opened while busy');
  assert.deepEqual(index.sessions.get('s-g3-hei'), { kind: 'member', botId: 'bot-hei', roomId: 'room-g3' });
  assert.deepEqual(index.sessions.get('s-g3-test-old'), { kind: 'member', botId: 'bot-test', roomId: 'room-g3' });
  assert.deepEqual(index.sessions.get('s-room'), { kind: 'room', roomId: 'room-g3' });
  assert.deepEqual(index.sessions.get('s-room-old'), { kind: 'room', roomId: 'room-g3' });
  assert.deepEqual(index.rooms.get('room-g3'), { id: 'room-g3', name: '高三', members: ['bot-hei', 'bot-test'], admin: 'bot-hei', mode: 'admin' });
  assert.equal(indexTeam(team({ admin: 'gone-bot' })).rooms.get('room-g3').admin, undefined, 'an admin who is not a member is none');
});

test('only a missing team file proves no team; damaged owner tables block learning until recovered', () => {
  const dir = temp('dsh-learning-noteam-');
  const index = new TeamIndex(() => teamFile(dir));
  assert.equal(index.ownerOf('s-hei-2'), undefined);
  fs.mkdirSync(path.join(dir, 'bot'));
  assert.deepEqual(learningOwner(index, 'plain'), { kind: 'session', id: 'plain' });
  writeTeam(dir, team());
  assert.equal(learningOwner(index, 's-g3-test').kind, 'room');
  fs.writeFileSync(teamFile(dir), '{ not json');
  const blocked = learningOwner(index, 's-g3-test');
  assert.equal(blocked.kind, 'unknown');
  assert.equal(learningTurn(blocked.kind, [{ role: 'user', source: { kind: 'user' } }]), false);
  assert.equal(ownerKey(index, 's-g3-test'), undefined);
  assert.equal(quizAllowed({}, index, 's-g3-test'), false);
  assert.equal(turnNote({}, 's-g3-test', [], { team: index }), undefined);
  assert.equal(index.ownerOf('s-hei-2'), undefined);
  writeTeam(dir, { bots: 'x', rooms: [1, null] });
  assert.equal(index.ownerOf('s-hei-2'), undefined);
  assert.equal(learningOwner(index, 'plain').kind, 'unknown');
  writeTeam(dir, team());
  assert.equal(ownerKey(index, 's-g3-test'), 'room:room-g3');
  assert.deepEqual(learningOwner(index, 'plain'), { kind: 'session', id: 'plain' });
});

test('owners: a Bot\'s chat follows the Bot, a member\'s group Session the group, the group\'s own Session is a relay', () => {
  const index = new TeamIndex(() => teamFile(home()));
  assert.deepEqual(learningOwner(index, 's-hei-1'), { kind: 'bot', id: 'bot-hei' });
  assert.deepEqual(learningOwner(index, 's-g3-test'), { kind: 'room', id: 'room-g3', botId: 'bot-test' });
  assert.deepEqual(learningOwner(index, 's-room'), { kind: 'relay', id: 'room-g3' });
  assert.equal(ownerKey(index, 's-hei-1'), ownerKey(index, 's-hei-2'), 'one key for all of a Bot\'s parts');
  assert.equal(ownerKey(index, 's-g3-hei'), ownerKey(index, 's-g3-test'), 'one key for all of a group\'s members');
  assert.equal(ownerKey(index, 's-room'), 'room:room-g3');
});

test('which turns are the learner\'s: by ds-bot\'s relay roles, never a reminder', () => {
  assert.equal(learningTurn('session', [user('hi')]), true);
  assert.equal(learningTurn('session', [reminder()]), false);
  assert.equal(learningTurn('bot', [user('教我导数')]), true, 'the user in the Bot\'s chat (the app, an IM chat)');
  assert.equal(learningTurn('bot', [relay('continue', '[Retry after a failed turn]')]), true);
  assert.equal(learningTurn('bot', [relay('resume', '[DeepSeek Harness restarted while you were working]')]), true);
  for (const errand of ['request', 'reply', 'report', 'stopped', 'kickoff', 'update', 'secret', 'goal']) {
    assert.equal(learningTurn('bot', [relay(errand, 'x')]), false, errand);
  }
  assert.equal(learningTurn('bot', [reminder()]), false);
  assert.equal(learningTurn('room', [relay('room', '[Group chat "高三" · your turn]\nUser: 什么是导数')]), true);
  assert.equal(learningTurn('room', [relay('report', 'x')]), true);
  for (const other of ['kickoff', 'update', 'secret', 'goal', 'request']) assert.equal(learningTurn('room', [relay(other, 'x')]), false, other);
  assert.equal(learningTurn('room', [reminder()]), false);
});

// Turns

test('a Bot in learning mode: full note once per part, the Bot stays itself, memories, then reminders', async () => {
  const p = plugin(home());
  await p.post('memories.create', { content: '导数的几何意义掌握得不好' });
  assert.equal((await p.post('owners.set', { kind: 'bot', id: 'bot-hei', mode: 'socratic' })).body.result.name, '嘿');
  const first = await p.notes('s-hei-2', [user('导数的几何意义是什么')]);
  assert.deepEqual(names(first), ['learning-mode', 'learning-memory', 'learning-bot']);
  assert.match(text(first), /own character/);
  const again = await p.notes('s-hei-2', [user('再讲一遍')]);
  assert.equal(names(again)[0], 'learning-mode');
  assert.doesNotMatch(text(again), /own character/, 'a reminder the second time');
  const fresh = await p.notes('s-hei-1', [user('新的一段')]);
  assert.ok(names(fresh).includes('learning-bot'), 'another part of the chat gets the full note again');
  assert.deepEqual(await p.notes('s-test', [user('hi')]), [], 'another Bot is not in learning mode');
});

test('a Bot\'s errands, reminders and kickoffs get no learning note', async () => {
  const p = plugin(home());
  await p.post('owners.set', { kind: 'bot', id: 'bot-hei', mode: 'quiz' });
  assert.deepEqual(await p.notes('s-hei-2', [relay('request', '[Message from 测试]\n帮我查一下')]), []);
  assert.deepEqual(await p.notes('s-hei-2', [reminder()]), []);
  assert.deepEqual(await p.notes('s-hei-2', [relay('kickoff', '[Bot team setup]')]), []);
  assert.equal((await p.notes('s-hei-2', [relay('continue', '[Retry after a failed turn]')])).length, 1);
});

test('a group in learning mode: the admin teaches, the others assist, the group\'s own Session gets nothing', async () => {
  const p = plugin(home());
  await p.post('memories.create', { content: '函数单调性总出错' });
  const set = (await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: 'socratic' })).body.result;
  assert.deepEqual([set.name, set.teacher, set.paused], ['高三', { id: 'bot-hei', name: '嘿' }, false]);
  const round = [relay('room', '[Group chat "高三" · new message in the group]\n'
    + 'This round so far (oldest first):\nUser: 函数单调性怎么判断',
  { roomId: 'room-g3', userOriginated: true })];
  const teacher = await p.notes('s-g3-hei', round);
  assert.deepEqual(names(teacher), ['learning-mode', 'learning-memory', 'learning-teacher']);
  assert.match(text(teacher), /测试/, 'the teacher is told who the other members are');
  assert.match(text(teacher), /函数单调性总出错/, 'memories come from the user\'s line inside the relay');
  for (const blocked of [relay('report', '旧消息回报'), { ...round[0],
    source: { ...round[0].source, resumedUpstream: true } }]) {
    assert.deepEqual(names(await p.notes('s-g3-hei', [blocked])), ['learning-mode'],
      'continue teaching without recalling private memory to an automatic relay');
  }
  const member = await p.notes('s-g3-test', round);
  assert.deepEqual(names(member), ['learning-member']);
  assert.match(text(member), /嘿/);
  assert.match(text(member), /pass/);
  assert.doesNotMatch(text(member), /函数单调性总出错/, 'learning memories go to the teacher only');
  assert.equal(text(await p.notes('s-g3-test', round)).split('\n').length, 1, 'then a one-line reminder');
  assert.deepEqual(await p.notes('s-room', [relay('post', '[Group post from 嘿]\n…')]), []);
  assert.deepEqual(await p.notes('s-g3-hei', [relay('goal', 'x')]), [], 'goal work is not a lesson');
});

test('only the teacher has the quiz tool; a member, the relay Session and an idle Bot do not', async () => {
  const dir = home();
  const p = plugin(dir);
  const when = (id) => p.quizWhen({ agent: { session: { id, header: {} } } });
  await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: 'quiz' });
  assert.equal(when('s-g3-hei'), true);
  assert.equal(when('s-g3-test'), false);
  assert.equal(when('s-room'), false);
  assert.equal(when('s-hei-2'), false, 'the Bot\'s own chat is not in a mode');
  await p.post('owners.set', { kind: 'bot', id: 'bot-test', mode: 'quiz' });
  assert.equal(when('s-test'), true);
  assert.equal(when('s-test-open'), true);
  writeTeam(dir, team({ admin: 'bot-test' }));
  assert.equal(when('s-g3-test'), true, 'a new admin is the new teacher');
  assert.equal(when('s-g3-hei'), false);
  assert.equal(quizAllowed(new LearningStore(':memory:'), p.instance.team, 'plain'), false);
});

test('changing the admin changes the teacher; no admin pauses the group; an admin back resumes it', async () => {
  const dir = home();
  const p = plugin(dir);
  const round = [relay('room', '[Group chat "高三" · your turn]\nUser: 继续')];
  await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: 'qa' });
  assert.ok(names(await p.notes('s-g3-hei', round)).includes('learning-teacher'));
  writeTeam(dir, team({ admin: 'bot-test' }));
  assert.ok(names(await p.notes('s-g3-test', round)).includes('learning-teacher'), 'the new admin gets the teacher\'s note');
  assert.deepEqual(names(await p.notes('s-g3-hei', round)), ['learning-member'], 'the old one becomes a member');
  writeTeam(dir, team({ admin: null, mode: 'everyone' }));
  assert.deepEqual(await p.notes('s-g3-test', round), [], 'paused without an admin');
  const status = (await p.post('owners.get', { kind: 'room', id: 'room-g3' })).body.result;
  assert.deepEqual([status.mode, status.paused, 'teacher' in status], ['qa', true, false]);
  writeTeam(dir, team());
  assert.equal((await p.notes('s-g3-hei', round)).length, 1, 'back with an admin');
});

test('a group without an admin cannot start learning mode', async () => {
  const p = plugin(home(team({ admin: null, mode: 'everyone' })));
  const refused = await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: 'qa' });
  assert.equal(refused.status, 409);
  assert.match(refused.body.error.message, /admin/);
  assert.equal((await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: null })).status, 200, 'ending is always allowed');
});

test('ending a Bot\'s or a group\'s mode: each Session that had it is told once; the record lists it', async () => {
  const p = plugin(home());
  const round = [relay('room', '[Group chat "高三" · your turn]\nUser: hi')];
  await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: 'quiz' });
  await p.notes('s-g3-hei', round);
  await p.notes('s-g3-test', round);
  await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: null });
  for (const id of ['s-g3-hei', 's-g3-test']) {
    const told = await p.notes(id, round);
    assert.match(text(told), /Learning mode "Quiz" ended/, id);
    if (id === 's-g3-hei') assert.match(text(told), /学习结束啦/);
    else assert.match(text(told), /group admin gives the closing acknowledgment/);
    assert.deepEqual(await p.notes(id, round), [], `${id}: only once`);
  }
  const history = (await p.post('owners.history')).body.result;
  assert.deepEqual(history.map((o) => [o.kind, o.id, o.mode, o.name]), [['room', 'room-g3', 'quiz', '高三']]);
  assert.deepEqual((await p.post('owners.list')).body.result, []);
  assert.equal((await p.post('owners.hide', { kind: 'room', id: 'room-g3' })).status, 200);
  assert.deepEqual((await p.post('owners.history')).body.result, []);
  await p.post('owners.set', { kind: 'room', id: 'room-g3', mode: 'qa' });
  assert.ok(names(await p.notes('s-g3-hei', round)).includes('learning-teacher'), 'started again: the full note again');
  assert.equal((await p.post('owners.list')).body.result.length, 1);
});

test('the Bot switches the same mode the app reads and receives a same-turn closing note', async () => {
  const p = plugin(home());
  const id = 's-hei-2';
  const agent = { session: { id, header: {} } };
  const notes = [];
  const change = (mode) => p.modeTool.tool.execute({ mode }, { agent, deferContext: (note) => notes.push(note) });
  const owner = { kind: 'bot', id: 'bot-hei' };
  assert.equal(p.modeTool.options.when({ agent }), true);
  await p.step(id, [user('用提问一步步教我导数')], agent);
  assert.deepEqual(await change('socratic'), { mode: 'socratic', changed: true });
  assert.match(text(notes), /learning-socratic/);
  assert.equal((await p.post('owners.get', owner)).body.result.mode, 'socratic');
  await p.step(id, [user('换成小测验')], agent);
  assert.deepEqual(await change('quiz'), { mode: 'quiz', changed: true });
  assert.match(text(notes), /learning-quiz/);
  assert.equal(p.quizWhen({ agent }), true);
  await p.step(id, [user('今天学到这儿，聊点别的')], agent);
  await p.step(id, [], agent, 2); // Ordinary tool steps carry the same learner turn.
  assert.deepEqual(await change('normal'), { mode: null, changed: true });
  assert.match(text(notes), /ordinary chat voice/);
  assert.match(text(notes), /学习结束啦/);
  assert.equal((await p.post('owners.get', owner)).body.result.mode, null);
  assert.equal(p.quizWhen({ agent }), false);
  assert.deepEqual(await p.notes(id, [user('刚才说到哪里了？')]), [], 'the same Session does not close twice');
  assert.deepEqual(await change('normal'), { mode: null, changed: false });
  assert.equal(notes.length, 3);
  await p.step(id, [reminder()], agent);
  await assert.rejects(change('qa'), /needs a current message/);
});

test('mode changes require an admitted learner message and cannot replay after the turn ends', async (t) => {
  const dir = home();
  const p = plugin(dir);
  t.after(() => { p.dispose(); fs.rmSync(dir, { recursive: true, force: true }); });
  const agent = { session: { id: 's-hei-2', header: {} } };
  const change = () => p.modeTool.tool.execute({ mode: 'qa' }, { agent, deferContext() {} });
  const current = user('开始上课');
  const turn = (n) => ({ turn: n, signal: new AbortController().signal });
  const discarded = turn(20);
  await p.step(agent.session.id, [current], agent, 1, {
    position: discarded, next: async () => ({ kind: 'proceed', messages: [reminder()] }),
  });
  await assert.rejects(change(), /needs a current message/);
  const owner = { kind: 'bot', id: 'bot-hei' };
  assert.equal((await p.post('owners.get', owner)).body.result.mode, null);

  const admitted = turn(21);
  await p.step(agent.session.id, [current], agent, 1, { position: admitted });
  await p.step(agent.session.id, [], agent, 2, { position: admitted });
  assert.deepEqual(await change(), { mode: 'qa', changed: true });
  p.event(agent.session, { type: 'turn/end', data: { turn: admitted.turn } });
  await assert.rejects(change(), /needs a current message/);

  const steered = turn(22);
  await p.step(agent.session.id, [current], agent, 1, { position: steered });
  await p.step(agent.session.id, [reminder()], agent, 2, { position: steered });
  await assert.rejects(change(), /needs a current message/);
});

test('the group admin switches learning on a new user round, while other agents and old context cannot', async () => {
  const p = plugin(home());
  const id = 's-g3-hei';
  const agent = { session: { id, header: {} } };
  const change = () => p.modeTool.tool.execute({ mode: 'qa' }, { agent, deferContext() {} });
  const round = (line, extra) => relay('room', '[Group chat "高三" · your turn]\nMembers: the user and you (admin).\n\n'
    + 'Earlier in the group, before this round (context only):\nUser: 上课\n\n'
    + `This round so far, starting with the new message (oldest first):\n${line}\n\nReply to the group.`,
    { roomId: 'room-g3', ...extra });
  assert.equal(p.modeTool.options.when({ agent }), true);
  for (const sessionId of ['s-g3-test', 's-room', 'plain']) {
    assert.equal(p.modeTool.options.when({ agent: { session: { id: sessionId } } }), false);
  }
  assert.equal(p.modeTool.options.when({ agent: { session: { id: 's-hei-2', header: { origin: 'subagent' } } } }), false);
  await p.step(id, [round('测试: 上课')], agent);
  await assert.rejects(change(), /needs a current message/);
  await p.step(id, [round('User: 上课', { askedBy: 'bot-test' })], agent);
  await assert.rejects(change(), /needs a current message/);
  await p.step(id, [round('User: 开始上课')], agent);
  assert.deepEqual(await change(), { mode: 'qa', changed: true });
  assert.equal((await p.post('owners.get', { kind: 'room', id: 'room-g3' })).body.result.mode, 'qa');
});

test('the tool leaves the saved mode alone if its instructions cannot be loaded', async () => {
  const p = plugin(home(), { skillDir: temp('no-learning-skills-') });
  const id = 's-hei-2';
  const agent = { session: { id, header: {} } };
  await p.step(id, [user('开始测验')], agent);
  await assert.rejects(p.modeTool.tool.execute({ mode: 'quiz' }, { agent, deferContext() {} }), /ENOENT/);
  assert.equal((await p.post('owners.get', { kind: 'bot', id: 'bot-hei' })).body.result.mode, null);
});

test('a group member\'s note follows the mode: add to answers, hint only, or leave the quiz to the teacher', async () => {
  const p = plugin(home());
  const round = [relay('room', '[Group chat "高三" · your turn]\nUser: 求导')];
  const member = async (mode) => {
    await p.post('owners.set', { kind: 'room', id: 'room-g3', mode });
    return text(await p.notes('s-g3-test', round));
  };
  const qa = await member('qa');
  assert.match(qa, /add to the answer/);
  assert.doesNotMatch(qa, /do not give the answer/, 'a plain Q&A does not hold the answer back');
  const socratic = await member('socratic');
  assert.match(socratic, /small hint/);
  assert.match(socratic, /do not give the answer or the next step outright/);
  assert.match(socratic, /do not ask the learner questions of your own/);
  const quiz = await member('quiz');
  assert.match(quiz, /Do not set questions/);
  assert.match(quiz, /never reveal an answer before the learner has answered/);
  for (const note of [qa, socratic, quiz]) assert.match(note, /pass/);
  assert.match(text(await p.notes('s-g3-test', round)), /no questions, no answers before grading/, 'the one-line reminder follows the mode too');
});

test('owner routes refuse bad input; every result is lossless JSON', async () => {
  const p = plugin(home());
  assert.equal((await p.post('owners.set', { kind: 'session', id: 'x', mode: 'qa' })).status, 400);
  assert.equal((await p.post('owners.set', { kind: 'bot', id: 'bot-hei', mode: 'lecture' })).status, 400);
  assert.equal((await p.post('owners.hide', { kind: 'bot', id: 'never' })).status, 404);
  const got = (await p.post('owners.get', { kind: 'bot', id: 'bot-hei' })).body.result;
  assert.deepEqual([got.mode, got.name], [null, '嘿']);
  for (const method of ['owners.get', 'owners.list', 'owners.history']) {
    assert.ok(isRemoteJsonValue((await p.post(method, { kind: 'bot', id: 'bot-hei' })).body), method);
  }
});

test('a plain conversation is unaffected by the team', async () => {
  const p = plugin(home());
  await p.post('sessions.setMode', { sessionId: 'plain-1', mode: 'qa' });
  assert.deepEqual(names(await p.notes('plain-1', [user('hi')])), ['learning-mode']);
  assert.deepEqual(await p.notes('plain-1', [reminder()]), [], 'a reminder in a plain learning session gets no note either');
});

// Research per owner

test('research runs one at a time per Bot and per group, and a paused one is found from any part', () => {
  const index = new TeamIndex(() => teamFile(home()));
  const store = new LearningStore(':memory:');
  const job = store.createResearchJob({ topic: '导数', depth: 'quick', sessionId: 's-hei-1' });
  store.setResearchStatus({ id: job.id, status: 'paused' });
  const keyOf = (id) => ownerKey(index, id);
  const note = pausedResearchNote(store, 's-hei-2', { running: new Map(), told: new Set(), keyOf });
  assert.match(note.content[0].text, new RegExp(`research #${job.id}`), 'found from the Bot\'s current part');
  assert.equal(pausedResearchNote(store, 's-test', { running: new Map(), told: new Set(), keyOf }), undefined, 'not another Bot\'s');
  const groupJob = store.createResearchJob({ topic: '单调性', depth: 'quick', sessionId: 's-g3-test' });
  store.setResearchStatus({ id: groupJob.id, status: 'paused' });
  assert.match(pausedResearchNote(store, 's-g3-hei', { running: new Map(), told: new Set(), keyOf }).content[0].text, new RegExp(`#${groupJob.id}`), 'any member of the group');
  store.close();
});

test('the research runner refuses a second run in the same group', async () => {
  const dir = home();
  const p = plugin(dir);
  const runner = p.instance.research;
  runner.running.set(99, { controller: new AbortController(), settled: Promise.resolve(), sessionId: 's-g3-hei' });
  assert.equal(runner.runningIn('s-g3-test'), 99);
  assert.equal(runner.runningIn('s-hei-2'), undefined, 'the Bot\'s own chat is another owner');
  runner.running.clear();
});

// The library

test('schema 8: owners survive export and import', () => {
  const store = new LearningStore(':memory:');
  assert.ok(SCHEMA_VERSION >= 8);
  store.setOwnerMode({ kind: 'bot', id: 'bot-hei', mode: 'qa' });
  store.setOwnerMode({ kind: 'room', id: 'room-g3', mode: 'quiz' });
  store.setOwnerMode({ kind: 'room', id: 'room-g3', mode: null });
  const data = dumpLibrary(store);
  assert.deepEqual(data.learningOwners.map((o) => [o.kind, o.id, o.mode, o.endedAt !== null]), [['bot', 'bot-hei', 'qa', false], ['room', 'room-g3', 'quiz', true]]);
  const back = new LearningStore(':memory:');
  importLibrary(back, data);
  assert.equal(back.getOwnerMode({ kind: 'bot', id: 'bot-hei' }).mode, 'qa');
  assert.equal(back.listOwnerHistory()[0].id, 'room-g3');
  store.close();
  back.close();
});

test('turnNote without a team (older callers) behaves as before', () => {
  const store = new LearningStore(':memory:');
  store.setSessionMode({ sessionId: 's1', mode: 'qa' });
  assert.ok(turnNote(store, 's1', []));
  store.close();
});

test('a newly created ds-bot Bot without a stored sessionId field still owns its first session and can switch modes', async () => {
  const state = {
    version: 1,
    bots: {
      'bot-fresh': { id: 'bot-fresh', name: '大肥鱼', role: '', instructions: '' },
    },
    rooms: {},
  };
  const indexed = indexTeam(state);
  assert.deepEqual(indexed.sessions.get('bot-fresh'), { kind: 'bot', botId: 'bot-fresh' });
  const p = plugin(home(state));
  const agent = { session: { id: 'bot-fresh', header: {} } };
  assert.equal(p.modeTool.options.when({ agent }), true);
  await p.step('bot-fresh', [user('切换成引导式学习模式')], agent);
  const notes = [];
  const switched = await p.modeTool.tool.execute({ mode: 'socratic' }, { agent, deferContext: (n) => notes.push(n) });
  assert.deepEqual(switched, { mode: 'socratic', changed: true });
  assert.match(text(notes), /learning-socratic/);
  assert.equal((await p.post('owners.get', { kind: 'bot', id: 'bot-fresh' })).body.result.mode, 'socratic');
  assert.equal(p.quizWhen({ agent }), true);
});

test('library tools require current learner admission even when a previous tool set still exists', async t => {
  const dir = home();
  const p = plugin(dir);
  t.after(() => { p.dispose(); fs.rmSync(dir, { recursive: true, force: true }); });
  const make = id => ({ session: { id, header: {} } });
  const step = (agent, messages, turn, signal = new AbortController().signal) =>
    p.step(agent.session.id, messages, agent, 1, { position: { turn, signal } });
  const run = (agent, name, args) => p.tools.find(e => e.tool.name === name).tool.execute(args, { agent });
  await p.post('memories.create', { content: 'FF-QA', evidence: ['private'] });
  await p.post('sessions.setMode', { sessionId: 'plain', mode: 'quiz' });
  const { id } = (await p.post('mastery.create', { title: 'FF-QA', nodes: [{ title: 'A' }, { title: 'B', prerequisites: [1] }] })).body.result;
  const read = a => run(a, 'learning_memory', { action: 'read' });
  const deny = async a => {
    for (const [name, args] of [
      ['learning_memory', { action: 'read' }],
      ['learning_mastery', { action: 'update_node', pathId: id, ordinal: 1, status: 'mastered', masteryScore: 1, evidence: 'fake' }],
      ['learning_kb', { action: 'collections' }],
      ['learning_notebook', { action: 'list_notebooks' }],
      ['learning_visualize', { action: 'list' }],
    ]) await assert.rejects(run(a, name, args), { kind: 'conflict' }, name);
  };
  const plain = make('plain');
  await step(plain, [reminder()], 1);
  await deny(plain);
  const ordinary = make('other');
  await step(ordinary, [user('hello')], 1);
  await assert.rejects(read(ordinary), { kind: 'conflict' });
  const controller = new AbortController();
  await step(plain, [user('study')], 2, controller.signal);
  assert.equal((await read(plain)).memories[0].content, 'FF-QA');
  await p.post('settings.update', { injectMemories: false });
  await assert.rejects(read(plain), { kind: 'conflict' });
  await p.post('settings.update', { injectMemories: true });
  await deny({ session: plain.session });
  const pending = run(plain, 'learning_kb', { action: 'collections' });
  controller.abort();
  await assert.rejects(pending, { kind: 'conflict' });
  await deny(plain);
  const bot = make('s-hei-2');
  await p.post('owners.set', { kind: 'bot', id: 'bot-hei', mode: 'qa' });
  await step(bot, [user('study')], 3);
  assert.equal((await read(bot)).memories.length, 1);
  await p.post('owners.set', { kind: 'bot', id: 'bot-hei', mode: null });
  await assert.rejects(read(bot), { kind: 'conflict' });
  p.event(bot.session, { type: 'turn/end', data: { turn: 3 } });
  await deny(bot);
  const teacher = make('s-g3-hei'), member = make('s-g3-test');
  const lesson = relay('room', '[Group chat "高三" · new message in the group]\nThis round so far, starting with the new message (oldest first):\nUser: 进度\n\nReply to the group.',
    { roomId: 'room-g3', userOriginated: true });
  await step(member, [lesson], 4);
  await deny(member);
  await step(teacher, [lesson], 4);
  assert.equal((await run(teacher, 'learning_mastery', { action: 'get_path', pathId: id })).path.id, id);
  writeTeam(dir, team({ admin: 'bot-test' }));
  await deny(teacher);
  assert.deepEqual((await p.post('mastery.get', { id })).body.result.nodes.map(n => n.status), ['available', 'locked']);
});

test('actual quiz ingress distinguishes current Bot and room learners from relays and old context', async t => {
  const dir = home();
  const p = plugin(dir);
  t.after(() => { p.dispose(); fs.rmSync(dir, { recursive: true, force: true }); });
  const bot = { session: { id: 's-hei-2', header: {} } }, admin = { session: { id: 's-g3-hei', header: {} } };
  for (const [kind, id] of [['bot', 'bot-hei'], ['room', 'room-g3']]) {
    assert.equal((await p.post('owners.set', { kind, id, mode: 'quiz' })).status, 200);
  }
  const step = (agent, messages, turn, signal = new AbortController().signal) =>
    p.step(agent.session.id, messages, agent, 1, { position: { turn, signal } });
  const quiz = (agent, a) => p.quizTool.execute(a, { agent });
  const save = { action: 'save', questions: [{ kind: 'choice', prompt: '2 + 2?', options: ['3', '4'], answer: 'B' }] };
  await step(bot, [user('请出题')], 1);
  const botId = (await quiz(bot, save)).saved[0].id;
  await step(bot, [relay('continue', '上一次模型任务已完成', { userOriginated: true, resumed: true })], 2);
  await assert.rejects(quiz(bot, { action: 'grade', questionId: botId, answer: 'B' }), { kind: 'conflict' });
  await step(bot, [user('B')], 3);
  assert.equal((await quiz(bot, { action: 'grade', questionId: botId, answer: 'B' })).verdict, 'correct');
  const roomMessage = (extra = {}, label = 'new message in the group') => relay(
    'room', `[Group chat "高三" · ${label}]\nThis round so far, starting with the new message (oldest first):\nUser: 测验 B\n\nReply to the group.`,
    { roomId: 'room-g3', userOriginated: true, ...extra },
  );
  await step(admin, [roomMessage()], 4);
  const id = (await quiz(admin, save)).saved[0].id;
  for (const invalid of [roomMessage({ resumedUpstream: true }), roomMessage({ roomId: 'other' }), roomMessage({}, 'the user resumed the goal')]) {
    await step(admin, [invalid], 5);
    await assert.rejects(quiz(admin, { action: 'grade', questionId: id, answer: 'B' }), { kind: 'conflict' });
  }
  await step(admin, [roomMessage()], 6);
  assert.equal((await quiz(admin, { action: 'grade', questionId: id, answer: 'B' })).verdict, 'correct');
});
