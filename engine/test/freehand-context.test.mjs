import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { createAssistantMessage, createToolResultMessage, createUserMessage } from '@deepseek-ai/dsh-llm';
import { Session } from '@deepseek-ai/dsh-session';
import { admitContextTurn, contextCandidates, dispatchContextRequest, stageContextEdit } from '../runtime/freehand-context.mjs';
import { patchInstalledModule } from '../runtime/package-compatibility.mjs';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

const text = (value) => ({ type: 'text', text: value });
const user = (value) => createUserMessage({ source: { kind: 'user' }, content: [text(value)] });

function fixture() {
  const callId = 'call-1';
  const call = createAssistantMessage({ source: { provider: 'test', model: 'test' },
    content: [{ type: 'tool-call', id: callId, name: 'read', arguments: '{}' }] });
  const result = createToolResultMessage({ callId, isError: false, content: [text('start' + 'a'.repeat(5000) + 'end')] });
  const error = createToolResultMessage({ callId: 'call-2', isError: true, content: [text('failure'.repeat(900))] });
  const messages = [user('Preserve this instruction'), call, result, error,
    ...Array.from({ length: 12 }, () => user('recent'))];
  const session = { surface: { contentGeneration: 0 }, deriveMessages: () => [...messages] };
  const request = () => Object.freeze({ provider: 'test', model: 'test', messages: Object.freeze([...messages]) });
  return { session, result, messages, request };
}

function stage(session, ids, action = 'shorten') {
  return stageContextEdit(session, { action, revision: contextCandidates(session).revision, ids });
}

async function send(session, request, reason = 'stop') {
  let sent;
  const stream = dispatchContextRequest(session, request, async function* (input) {
    sent = input;
    yield { type: 'finish', reason: { kind: reason } };
  });
  for await (const _chunk of stream) { /* Drain to observe stream completion. */ }
  return sent;
}

test('only selected old text results change at dispatch, with original history and new input intact', async () => {
  const { session, result, messages, request } = fixture();
  assert.deepEqual(contextCandidates(session).candidates.map(({ id }) => id), [result.id]);
  assert.ok(stage(session, [result.id]).staged);
  messages.push(user('A concurrent user message'));
  const original = request();
  const sent = await send(session, original);
  assert.equal(sent.messages[2].toolCallId, original.messages[2].toolCallId);
  assert.match(sent.messages[2].content[0].text, /Middle omitted/);
  assert.equal(original.messages[2], result);
  assert.deepEqual(sent.messages.filter((_, i) => i !== 2), original.messages.filter((_, i) => i !== 2));
  assert.deepEqual(contextCandidates(session).shortened, [result.id]);
  assert.ok(stage(session, [result.id], 'restore').staged);
  assert.deepEqual((await send(session, original)).messages, original.messages);
});

test('a real DSH session derives the original tool result after a shorter request', async () => {
  const { messages, result } = fixture();
  const session = Session.create('freehand-context-test');
  for (const message of messages) {
    const type = message.role === 'tool' ? 'tool/result' : `${message.role}/message`;
    const data = message.role === 'user' ? message : { message, turn: 1, step: 1 };
    if (message.role === 'assistant') data.stream = [];
    session.append(type, data, { surfaceOp: 'append' });
  }
  const original = session.snapshotEvents();
  assert.ok(stage(session, [result.id]).staged);
  const sent = await send(session, { provider: 'test', model: 'test', messages: session.deriveMessages() });
  assert.match(sent.messages[2].content[0].text, /Middle omitted/);
  const saved = session.snapshotEvents();
  assert.deepEqual(saved.slice(0, -1), original);
  assert.equal(saved.at(-1).type, 'plugin:firefly/freehand-context');
  assert.equal(session.deriveMessages()[2].content[0].text, result.content[0].text);

  const resumed = Session.create(session.id, saved, session.header);
  const signal = new AbortController().signal;
  admitContextTurn(resumed, signal);
  assert.deepEqual(contextCandidates(resumed).shortened, [result.id]);
  const request = { provider: 'test', model: 'test', messages: resumed.deriveMessages(), signal };
  assert.match((await send(resumed, request)).messages[2].content[0].text, /Middle omitted/);
  const resumedEvents = resumed.snapshotEvents();
  assert.ok(stage(resumed, [result.id], 'restore').staged);
  await send(resumed, request, 'error');
  assert.deepEqual(resumed.snapshotEvents(), resumedEvents);
  assert.deepEqual(contextCandidates(resumed).shortened, [result.id]);
  assert.ok(stage(resumed, [result.id], 'restore').staged);
  await send(resumed, request);
  const restored = Session.create(resumed.id, resumed.snapshotEvents(), resumed.header);
  assert.deepEqual(contextCandidates(restored).shortened, []);
});

test('failed and interrupted candidates leave the last accepted projection intact', async () => {
  const { session, result, request } = fixture();
  assert.ok(stage(session, [result.id]).staged);
  const rejected = await send(session, request(), 'error');
  assert.match(rejected.messages[2].content[0].text, /Middle omitted/);
  const original = request();
  assert.equal(await send(session, original), original);
  assert.ok(stage(session, [result.id]).staged);
  const controller = new AbortController();
  controller.abort();
  await send(session, { ...original, signal: controller.signal });
  assert.equal(await send(session, original), original);
});

test('stale revisions cannot cross DSH compaction and alternate models get the unedited request', async () => {
  const { session, result, request } = fixture();
  const { revision } = contextCandidates(session);
  session.surface.contentGeneration++;
  assert.equal(stageContextEdit(session, { action: 'shorten', revision, ids: [result.id] }).staged, false);
  assert.ok(stage(session, [result.id]).staged);
  await send(session, request());
  const otherModel = { ...request(), model: 'other' };
  assert.equal(await send(session, otherModel), otherModel);
});

test('pinned real agent loop loads the dispatch seam and unknown bytes are untouched', async () => {
  const url = import.meta.resolve('@deepseek-ai/dsh-agent-loop');
  const original = { format: 'module', source: readFileSync(new URL(url)) };
  const patched = patchInstalledModule(url, original);
  assert.match(patched.source, /dispatchContextRequest\(this\.session, request/);
  const unknown = { ...original, source: Buffer.concat([original.source, Buffer.from('\n// newer build')]) };
  assert.equal(patchInstalledModule(url, unknown), unknown);
  installModuleRedirects();
  await import('@deepseek-ai/dsh-agent-loop');
  const { hasContextDispatch } = await import('../runtime/freehand-context.mjs');
  assert.equal(hasContextDispatch(), true);
});

test('plugin stages through the native tool contract and drops a cancelled turn’s unapplied edit', async () => {
  const { default: FreehandContext } = await import('../plugins/freehand-context/index.mjs');
  const { markContextDispatchAvailable } = await import('../runtime/freehand-context.mjs');
  markContextDispatchAvailable();
  const { session, result, request } = fixture();
  const agent = { session };
  let hook;
  let tool;
  const ctx = {
    on: (_name, handler) => { hook = handler; },
    effect: (install) => install(),
    tools: { register: (definition, options) => {
      assert.equal(options.when({ agent }), true);
      assert.equal(options.when({ agent: { session: { header: { origin: 'subagent' } } } }), false);
      tool = definition;
    } },
  };
  new FreehandContext(ctx);
  assert.equal(tool, undefined);
  new FreehandContext(ctx, { enabled: true });
  const first = new AbortController();
  hook({ agent, signal: first.signal, step: 1, messages: [user('Continue the task')] }, () => {});
  const invocation = { agent, signal: AbortSignal.any([first.signal]) };
  const inspect = await tool.execute({ action: 'inspect' }, invocation);
  assert.ok((await tool.execute({ action: 'shorten', revision: inspect.revision, ids: [result.id] }, invocation)).staged);
  first.abort();
  const next = Object.freeze({ ...request(), signal: new AbortController().signal });
  assert.equal(await send(session, next), next);
  assert.equal(contextCandidates(session).pending, false);

  hook({ agent, signal: next.signal, step: 1, messages: [user('Continue')] }, () => {});
  const revision = contextCandidates(session).revision;
  assert.ok((await tool.execute({ action: 'shorten', revision, ids: [result.id] }, { agent, signal: next.signal })).staged);
  assert.match((await send(session, next)).messages[2].content[0].text, /Middle omitted/);

  const background = { ...next, signal: new AbortController().signal };
  hook({ agent, signal: background.signal, step: 1, messages: [createUserMessage({ source: { kind: 'heartbeat' }, content: [text('Check in')] })] }, () => {});
  assert.equal(await send(session, background), background);
});

test('experimental usage shows the last provider counters without inventing missing values', async () => {
  const { session, request } = fixture();
  const signal = new AbortController().signal;
  admitContextTurn(session, signal);
  const stream = dispatchContextRequest(session, { ...request(), signal }, async function* () {
    yield { type: 'usage', usage: { inputTokens: 32, outputTokens: 5, cacheReadTokens: 0 } };
    yield { type: 'finish', reason: { kind: 'stop' } };
  });
  for await (const _chunk of stream) { /* Drain the provider stream. */ }
  const { lastRequest } = contextCandidates(session);
  assert.ok(lastRequest.elapsedMs >= 0);
  assert.deepEqual(lastRequest.usage, { inputTokens: 32, cacheReadTokens: 0,
    cacheWriteTokens: null, outputTokens: 5, reasoningTokens: null, totalTokens: null });
});
