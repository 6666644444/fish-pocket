import assert from 'node:assert/strict';
import { registerHooks } from 'node:module';
import { test } from 'node:test';
import { patchInstalledModule } from '../runtime/package-compatibility.mjs';

// Expose the actual pinned command, durable projection and inbox implementations
// to this process only. No model, user content, filesystem or network fixtures.
const service = import.meta.resolve('@deepseek-ai/dsh-api-session-controller');
const host = import.meta.resolve('@deepseek-ai/dsh-api-session-controller/typert');
const loop = import.meta.resolve('@deepseek-ai/dsh-agent-loop');
const agentModule = import.meta.resolve('@deepseek-ai/dsh-agent');
const hook = registerHooks({
  load(url, context, next) {
    const raw = next(url, context);
    if (url === host || url === service) {
      const patched = patchInstalledModule(url, raw);
      assert.notEqual(patched, raw);
      if (url === host) return patched;
      return { ...patched, source: patched.source + '\nexport { SessionCommandController, continuationProjectionDefinition };' };
    }
    if (url === loop) return { ...raw, source: raw.source + '\nexport { ReactLoopInbox, inboxProjectionDefinition };' };
    if (url === agentModule) return { ...raw, source: raw.source + '\nexport { turnBoundaryProjectionDefinition };' };
    return raw;
  },
});
const [
  { SessionController, SessionCommandController, continuationProjectionDefinition: cont },
  { TYPERT }, { ReactLoopInbox, inboxProjectionDefinition: inbox }, { turnBoundaryProjectionDefinition: turns },
] = await Promise.all([service, host, loop, agentModule].map(url => import(url))).finally(() => hook.deregister());
const { TYPERT: legacy } = await import(host + '?unpatched');
const sessionId = 'fixture';
const user = { kind: 'user', rpcId: 'local' };
const text = s => ({ type: 'text', text: s });
const row = { id: 'item', role: 'user', source: user, content: [text('first')] };
const seen = { lane: 'next-turn', kind: user.kind, requestId: user.rpcId, content: row.content };
const request = kind => ({ sessionId, itemId: row.id, action: { kind } });
const descriptor = (model, method) => model.invocations.find(x => x.namespace === 'session' && x.method === method);
const input = (model, method, strict = false) => descriptor(model, method).input({ strict }).create();
const prompt = (requestId, mode = 'queue', content = []) => ({ sessionId, requestId, mode, content });

function fixture() {
  const events = [], cancelled = [], retired = [];
  let pending = inbox.init(), boundary = turns.init(), eligibility = cont.init();
  const session = {
    header: {}, inheritedEventCount: 0,
    get seq() { return events.length; },
    snapshotEvents(offset = 0) { return events.slice(offset); },
    append(type, data, surfaceOp) {
      const event = { type, data, seq: this.seq, surfaceOp };
      events.push(event);
      pending = inbox.apply(pending, event);
      boundary = turns.apply(boundary, event);
      eligibility = cont.apply(eligibility, event);
      return event;
    },
  };
  const agent = {
    id: sessionId, session, inbox: new ReactLoopInbox(() => pending, session, { emit() {} }),
    get status() { return boundary.openTurnStartSeq === null ? 'idle' : 'running'; },
    steer(m) { this.inbox.append('next-step', m); },
    followup(m) { this.inbox.append('next-turn', m); },
    cancel(cause, options) { cancelled.push([boundary.lastTurn, cause.kind, options.keepInbox]); },
    runMaintenance(fn) { return fn(); },
  };
  const agents = new Map([[sessionId, agent]]);
  agents.turnBoundaryOf = target => { assert.equal(target, session); return boundary; };
  const ctx = { agents,
    attachments: { async admitPromptContent(parts) { return parts; } },
    fileUploads: { retirePrompt(_, id) { retired.push(id); }, bindPrompt() { return { commit() {}, [Symbol.dispose]() {} }; } },
  };
  const commands = new SessionCommandController(ctx, { async resolveAgent() { return { agent }; } }, '.');
  commands.continuation = { stateOf: () => eligibility };
  const api = { commands, ctx };
  function invoke(method, request, observed) {
    const args = input(TYPERT, method).parse({ request, ...(observed === undefined ? {} : { observed }) });
    return descriptor(TYPERT, method).invoke({ session: {
      [method]: SessionController.prototype[method].bind(api),
    } }, args, new AbortController().signal);
  }
  function start(turn) { return session.append('turn/start', { turn }).seq; }
  function fail(turn) {
    session.append('user/message', row, 'append');
    session.append('assistant/attempt', { turn });
    return session.append('turn/end', { turn, reason: { kind: 'error', error: { code: 'TRANSPORT' } } }).seq;
  }
  return { commands, invoke, agent, session, start, fail, cancelled, retired, ctx };
}

test('observations survive both gateway codecs; old hosts reject instead of stripping the guard', () => {
  for (const [method, req, observed] of [
    ['updateQueue', request('remove'), seen], ['cancel', { sessionId }, 0], ['prompt', prompt('retry'), 42],
  ]) {
    for (const strict of [false, true]) {
      const schema = input(TYPERT, method, strict);
      assert.deepEqual(schema.parse({ request: req, observed }), { request: req, observed });
      assert.equal(schema.safeParse({ request: req, observed: -1 }).success, false);
      assert.equal(input(legacy, method, strict).safeParse({ request: req, observed }).success, false);
      assert.deepEqual(schema.parse({ request: req }), { request: req });
    }
  }
});

test('an in-flight remove or steer cannot operate on an edit under the same item ID', async () => {
  for (const kind of ['remove', 'steer']) {
    const f = fixture();
    const throughSeq = f.start(1);
    f.agent.inbox.append('next-turn', row);
    const observed = { ...seen, throughSeq };
    await f.invoke('updateQueue', { ...request('edit'), action: {
      kind: 'edit-if-current', expectedLane: seen.lane, expectedText: ['first'], content: [text('second')],
    } }, seen);
    await assert.rejects(f.invoke('updateQueue', request(kind), observed), { code: 'session/queue-item-changed' });
    assert.deepEqual(f.agent.inbox.nextTurn[0].content, [text('second')]);
    assert.deepEqual(f.agent.inbox.nextStep, []);
    assert.deepEqual(f.retired, []);
  }
});

test('unchanged rows work once; a duplicate or old lane cannot consume the moved message', async () => {
  const f = fixture();
  const throughSeq = f.start(1);
  f.agent.inbox.append('next-turn', row);
  assert.deepEqual(await f.invoke('updateQueue', request('steer'), { ...seen, throughSeq }), { accepted: true });
  assert.equal(f.agent.inbox.nextStep[0], row);
  await assert.rejects(f.invoke('updateQueue', request('remove'), seen), { code: 'session/queue-item-changed' });
  const moved = { ...seen, lane: 'next-step' };
  assert.deepEqual(await f.invoke('updateQueue', request('remove'), moved), { accepted: true });
  await assert.rejects(f.invoke('updateQueue', request('remove'), moved), { code: 'session/queue-item-not-found' });
  assert.deepEqual(f.retired, [user.rpcId]);
  assert.equal(f.agent.inbox.hasPending, false);
});

test('same filename is not the same attachment; same text is not the same submitting source', async () => {
  const f = fixture();
  const file = id => ({ type: 'file', attachment: { id, name: 'same' } });
  const content = [...row.content, file('original')];
  f.agent.inbox.append('next-turn', { ...row, content });
  for (const change of [{ content: [...row.content, file('other')] }, { requestId: 'changed' }, { kind: 'note' }]) {
    await assert.rejects(f.invoke('updateQueue', request('remove'), { ...seen, content, ...change }), { code: 'session/queue-item-changed' });
  }
  assert.deepEqual(f.retired, []);
  await f.invoke('updateQueue', request('remove'), { ...seen, content });
  assert.deepEqual(f.retired, [user.rpcId]);
});

test('stop matches any observed position inside the open turn, never a later turn or closed session', () => {
  const f = fixture();
  const first = f.start(1);
  const within = f.session.append('step/start', { turn: 1, step: 1 }).seq;
  assert.deepEqual(f.invoke('cancel', { sessionId }, within), { accepted: true });
  f.fail(1);
  assert.throws(() => f.invoke('cancel', { sessionId }, first), { code: 'session/turn-changed' });
  const second = f.start(2);
  assert.throws(() => f.invoke('cancel', { sessionId }, within), { code: 'session/turn-changed' });
  assert.throws(() => f.invoke('cancel', { sessionId }, second + 1), { code: 'session/turn-changed' });
  assert.deepEqual(f.cancelled, [[1, 'user', true]]);
});

test('a queued steer and a direct steer delayed by admission cannot cross a turn boundary', async () => {
  const f = fixture();
  const throughSeq = f.start(1);
  f.agent.inbox.append('next-turn', row);
  f.ctx.attachments.admitPromptContent = async content => { f.fail(1); f.start(2); return content; };
  await assert.rejects(f.invoke('prompt', prompt('one', 'steer', row.content), throughSeq), { code: 'session/turn-changed' });
  await assert.rejects(f.invoke('updateQueue', request('steer'), { ...seen, throughSeq }), { code: 'session/turn-changed' });
  assert.deepEqual(f.agent.inbox.nextTurn, [row]);
  assert.deepEqual(f.agent.inbox.nextStep, []);
});

test('retry binds to the displayed failure, preserves deduplication and does not consume a later failure', async () => {
  const f = fixture();
  f.start(1);
  const first = f.fail(1);
  f.start(2);
  const second = f.fail(2);
  await assert.rejects(f.invoke('prompt', prompt('stale'), first), { code: 'session/turn-changed' });
  assert.equal(f.agent.inbox.hasPending, false);
  await f.invoke('prompt', prompt('retry'), second);
  await f.invoke('prompt', prompt('retry'), second);
  await assert.rejects(f.invoke('prompt', prompt('duplicate'), second), { code: 'session/agent-busy' });
  assert.equal(f.agent.inbox.nextTurn.length, 1);
  assert.equal(f.agent.inbox.nextTurn[0].source.kind, 'retry');
});

test('legacy unguarded callers and ordinary prompts keep their original semantics', async () => {
  const f = fixture();
  const throughSeq = f.start(1);
  await f.invoke('prompt', prompt('steer', 'steer', row.content), throughSeq);
  await f.invoke('prompt', prompt('plain', 'queue', row.content));
  assert.equal(f.agent.inbox.nextStep.length, 1);
  assert.equal(f.agent.inbox.nextTurn.length, 1);
  assert.deepEqual(f.invoke('cancel', { sessionId }), { accepted: true });
  assert.deepEqual(f.cancelled, [[1, 'user', true]]);
});

test('a cancelled turn cannot requeue a steer or accept a second interrupt', async () => {
  const f = fixture();
  const throughSeq = f.start(1);
  f.agent.inbox.append('next-turn', row);
  f.agent.phase = { abort: new AbortController() };
  f.agent.phase.abort.abort();
  await assert.rejects(f.invoke('updateQueue', request('steer'), { ...seen, throughSeq }), { code: 'session/turn-changed' });
  await assert.rejects(f.invoke('prompt', prompt('cancelled', 'steer', row.content), throughSeq), { code: 'session/turn-changed' });
  assert.throws(() => f.invoke('cancel', { sessionId }, throughSeq), { code: 'session/turn-changed' });
  assert.deepEqual(f.agent.inbox.nextTurn, [row]);
  assert.deepEqual(f.agent.inbox.nextStep, []);
  assert.deepEqual(f.cancelled, []);
});

test('lost acknowledgement still deduplicates while a different stale request never starts attachment admission', async () => {
  const f = fixture();
  const first = f.start(1);
  const sent = prompt('sent', 'steer', row.content);
  await f.invoke('prompt', sent, first);
  f.fail(1);
  f.start(2);
  let admitted = 0;
  f.ctx.attachments.admitPromptContent = async content => { admitted++; return content; };
  assert.deepEqual(await f.invoke('prompt', sent, first), { accepted: true });
  await assert.rejects(f.invoke('prompt', { ...sent, requestId: 'different' }, first), { code: 'session/turn-changed' });
  assert.equal(admitted, 0);
  assert.equal(f.agent.inbox.nextStep.length, 1);
});

test('retry is refused if the session was detached during agent resolution', async () => {
  const f = fixture();
  f.start(1);
  const ending = f.fail(1);
  const pending = f.invoke('prompt', prompt('detached'), ending);
  f.ctx.agents.delete(sessionId);
  await assert.rejects(pending, { code: 'session/turn-changed' });
  assert.equal(f.agent.inbox.hasPending, false);
});
