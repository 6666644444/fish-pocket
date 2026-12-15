import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { createScope } from '@deepseek-ai/dsh-scope';
import { SystemPrompt } from '@deepseek-ai/dsh-system-prompt';
import ToolsService, { defineTool } from '@deepseek-ai/dsh-tools';
import * as nativeExecutor from '@deepseek-ai/dsh-tool-executor-native';
import { createAssistantMessage, createToolResultMessage, createUserMessage } from '@deepseek-ai/dsh-llm';
import { Session } from '@deepseek-ai/dsh-session';
import { activeContextTurnSignal, admitContextTurn, contextCandidates, contextTaskMeter, contextTurnMeter, dispatchContextRequest, limitContextToolDispatch, measureContextToolBatch, settleContextTurn, stageContextEdit, suggestContextToolTimeout } from '../runtime/freehand-context.mjs';
import { freehandTurnMode } from '../runtime/freehand-admission.mjs';
import { observedPromptTokens } from '../runtime/freehand-rates.mjs';
import { patchInstalledModule } from '../runtime/package-compatibility.mjs';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';
import { bindFreehandRoute, preparedFreehandRoute } from '../runtime/freehand-route.mjs';
import { observeWorkspaceChanges, previewWorkspaceChanges } from '../runtime/freehand-workspace.mjs';

const text = (value) => ({ type: 'text', text: value });
const user = (value) => createUserMessage({ source: { kind: 'user' }, content: [text(value)] });

test('DSH native executor applies a shorter turn timeout and waits for cleanup before recording cancellation', { timeout: 1600 }, async (t) => {
  const ctx = new Context();
  await ctx.plugin(SystemPrompt, {});
  await ctx.plugin(ToolsService, {});
  await ctx.plugin(nativeExecutor);
  const { session } = fixture();
  const signal = new AbortController().signal;
  const modelSelection = { provider: 'local', model: 'test' };
  const agent = { id: 'timeout-agent', session, model: { current: () => modelSelection } };
  const scope = createScope(ctx, agent);
  agent.ctx = scope.ctx;
  t.after(() => scope.rawDispose());
  const tools = ctx.get('tools');
  const limits = new Map([['test_deadline', 2500]]);
  let settled = false;
  let abortReason;
  ctx.on('tools/execute', (exec, next) => limitContextToolDispatch(exec, limits, next));
  tools.register(defineTool({ name: 'test_deadline', description: 'Test local cancellation', parameters: {},
    output: { schema: { type: 'string' }, render: (_args, value) => [text(value)] },
    async execute(_args, execution) {
      if (!execution.signal.aborted) await new Promise((resolve) => execution.signal.addEventListener('abort', resolve, { once: true }));
      await new Promise((resolve) => setTimeout(resolve, 10));
      abortReason = execution.signal.reason.name;
      settled = true;
      return 'body returned after cancellation';
    },
  }));
  const toolSet = await tools.resolve({ agent, modelSelection, signal });
  t.after(() => toolSet.dispose());
  admitContextTurn(session, signal, 1);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'other', timeoutMs: 100 }).applied, false);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'test_deadline', timeoutMs: -1 }).applied, false);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'test_deadline', timeoutMs: 5000 }).effectiveTimeoutMs, 2500);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'test_deadline', timeoutMs: 100 }).applied, true);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'test_deadline', timeoutMs: 300 }).effectiveTimeoutMs, 100);
  const batch = await measureContextToolBatch(session, signal, 1, () => tools.execute({ agent, signal, toolSet,
    calls: [{ type: 'tool-call', id: 'test_deadline_call', name: 'test_deadline', arguments: '{}' }] }));
  assert.equal(settled, true);
  assert.equal(abortReason, 'TimeoutError');
  assert.equal(signal.aborted, false);
  assert.equal(batch.results[0].result.error.info.code, 'ABORTED');
  assert.equal(contextTurnMeter(session).toolTimeoutSignals, 1);
  settleContextTurn(session, { turn: 1 });
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'test_deadline', timeoutMs: 100 }).applied, false);
  admitContextTurn(session, new AbortController().signal, 2);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'test_deadline', timeoutMs: 5000 }).effectiveTimeoutMs, 2500);
});

test('a configured tool deadline waits for cleanup and preserves caller cancellation', async () => {
  const { session } = fixture();
  const caller = new AbortController();
  admitContextTurn(session, caller.signal, 1);
  const execution = { agent: { session }, name: 'read', signal: caller.signal };
  const limits = new Map([['read', 15]]);
  const run = () => measureContextToolBatch(session, caller.signal, 1, () => limitContextToolDispatch(execution, limits, async () => {
    const signal = execution.signal;
    if (!signal.aborted) await new Promise((resolve) => signal.addEventListener('abort', resolve, { once: true }));
    await new Promise((resolve) => setTimeout(resolve, 5));
    return signal.reason.name;
  }));
  assert.equal(await run(), 'TimeoutError');
  assert.equal(execution.signal, caller.signal);
  const cancelled = run();
  caller.abort();
  assert.equal(await cancelled, 'AbortError');
  assert.equal(contextTurnMeter(session).toolTimeoutSignals, 1);
  assert.equal(execution.signal, caller.signal);
  const control = new AbortController();
  admitContextTurn(session, control.signal, 2, 'meter');
  execution.signal = control.signal;
  await measureContextToolBatch(session, control.signal, 1, () => limitContextToolDispatch(execution, limits, async () => {
    assert.equal(execution.signal, control.signal);
    await new Promise((resolve) => setTimeout(resolve, 25));
    assert.equal(execution.signal.aborted, false);
  }));
  assert.equal(contextTurnMeter(session).toolTimeoutSignals, 0);
});

test('prompt occupancy uses provider totals without assuming missing cache buckets', () => {
  const usage = { inputTokens: 10, outputTokens: 3, cacheReadTokens: 5 };
  assert.equal(observedPromptTokens(usage), null);
  assert.equal(observedPromptTokens({ ...usage, totalTokens: 20 }), 17);
  assert.equal(observedPromptTokens({ ...usage, totalTokens: 17 }), null);
  assert.equal(observedPromptTokens({ ...usage, cacheWriteTokens: 0 }), 15);
  assert.equal(observedPromptTokens({ ...usage, cacheWriteTokens: 0, totalTokens: 20 }), null);
});

test('task usage combines settled user turns only once, ignores meter-only turns, and freezes on finish', async () => {
  const { session, request } = fixture();
  const other = fixture().session;
  async function dispatch(turn, inputTokens, mode = 'edit') {
    const signal = new AbortController().signal;
    admitContextTurn(session, signal, turn, mode);
    for await (const _ of dispatchContextRequest(session, { ...request(), signal }, async function* () {
      yield { type: 'usage', usage: { inputTokens } };
      yield { type: 'finish', reason: { kind: 'stop' } };
    }, { turn, step: 1 })) { /* drain provider */ }
  }
  await dispatch(1, 12);
  assert.deepEqual(contextTaskMeter(session, 'start').usage.inputTokens, { reportedAttempts: 1, observed: 12 });
  settleContextTurn(session, { turn: 1 });
  settleContextTurn(session, { turn: 1 });
  await dispatch(2, 100, 'meter');
  assert.equal(contextTaskMeter(session).available, false);
  settleContextTurn(session, { turn: 2 });
  await dispatch(3, 5);
  assert.equal(contextTaskMeter(other).available, false);
  const closed = contextTaskMeter(session, 'finish');
  assert.equal(closed.partialLastTurn, true);
  assert.equal(closed.attempts, 2);
  assert.deepEqual(closed.usage.inputTokens, { reportedAttempts: 2, observed: 17 });
  assert.deepEqual(closed.usage.outputTokens, { reportedAttempts: 0, observed: null });
  settleContextTurn(session, { turn: 3 });
  await dispatch(4, 30);
  assert.deepEqual(contextTaskMeter(session), closed);
  assert.equal(contextTaskMeter(session, 'start').usage.inputTokens.observed, 30);
});

test('a context edit cannot persist after ownership changes during the provider stream', async () => {
  const { session, request, result } = fixture();
  const signal = new AbortController().signal;
  let ordinary = true;
  admitContextTurn(session, signal, 1, 'edit', undefined, () => ordinary);
  assert.ok(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision, ids: [result.id] }, signal).staged);
  const input = { ...request(), signal };
  for await (const _ of dispatchContextRequest(session, input, async function* (candidate) {
    assert.match(candidate.messages[2].content[0].text, /Middle omitted/);
    yield { type: 'finish', reason: { kind: 'stop' } };
    ordinary = false;
  })) { /* drain to the ownership recheck */ }
  assert.equal(activeContextTurnSignal(session), undefined);
  assert.equal(contextCandidates(session).pending, false);
  assert.deepEqual(contextCandidates(session).shortened, []);
});

test('ownership loss inside a tool batch drops FreeHand state without changing DSH tool execution', async () => {
  const { session, request } = fixture();
  const signal = new AbortController().signal;
  const execution = { agent: { session }, name: 'read', signal };
  let owned = true;
  admitContextTurn(session, signal, 1, 'edit', undefined, () => owned);
  for await (const _ of dispatchContextRequest(session, { ...request(), signal }, async function* () {
    yield { type: 'usage', usage: { inputTokens: 12 } };
    yield { type: 'finish', reason: { kind: 'tool-calls' } };
  })) { /* drain provider */ }
  assert.equal(contextTaskMeter(session, 'start').attempts, 1);
  await measureContextToolBatch(session, signal, 1, async () => {
    owned = false;
    const result = await limitContextToolDispatch(execution, new Map([['read', 100]]), () => execution.signal);
    assert.equal(result, signal, 'a stale FreeHand timeout must not wrap the native tool');
    owned = true;
  });
  assert.equal(settleContextTurn(session, { turn: 1 }), undefined);
  admitContextTurn(session, signal, 2);
  assert.equal(contextTaskMeter(session).available, false);
});

test('ownership loss before turn end discards metrics for Bot and group meter-only admissions', async () => {
  for (const kind of ['bot', 'member']) {
    const { session, request } = fixture();
    const signal = new AbortController().signal;
    let owner = { kind, botId: 'old', roomId: kind === 'member' ? 'room' : undefined };
    const admitted = owner;
    admitContextTurn(session, signal, 1, 'meter', undefined, () => owner === admitted);
    for await (const _ of dispatchContextRequest(session, { ...request(), signal }, async function* () {
      yield { type: 'usage', usage: { inputTokens: 12 } };
      yield { type: 'finish', reason: { kind: 'stop' } };
    })) { /* drain provider */ }
    owner = { ...owner, botId: 'new' };
    assert.equal(settleContextTurn(session, { turn: 1 }), undefined, kind);
    assert.equal(contextTurnMeter(session), null, kind);
  }
});

test('an accepted context projection cannot return after a detected ownership change', async () => {
  const { session, result, request } = fixture();
  const signal = new AbortController().signal;
  let owned = true;
  admitContextTurn(session, signal, 1, 'edit', undefined, () => owned);
  assert.ok(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).staged);
  assert.match((await send(session, { ...request(), signal })).messages[2].content[0].text, /Middle omitted/);
  const accepted = contextCandidates(session);
  assert.deepEqual(accepted.shortened, [result.id]);
  owned = false;
  assert.equal(activeContextTurnSignal(session), undefined);
  owned = true;
  const next = new AbortController().signal;
  admitContextTurn(session, next, 2, 'edit', undefined, () => owned);
  assert.ok(contextCandidates(session).revision > accepted.revision);
  assert.equal((await send(session, { ...request(), signal: next })).messages[2], result);
});

test('a pending tool deadline from an old admission cannot abort a tool or clear the new turn', async () => {
  const { session } = fixture();
  const oldSignal = new AbortController().signal;
  const nextSignal = new AbortController().signal;
  admitContextTurn(session, oldSignal, 1);
  const execution = { agent: { session }, name: 'read', signal: oldSignal };
  await measureContextToolBatch(session, oldSignal, 1, () =>
    limitContextToolDispatch(execution, new Map([['read', 10]]), async () => {
      admitContextTurn(session, nextSignal, 2);
      await new Promise((resolve) => setTimeout(resolve, 25));
      assert.equal(execution.signal.aborted, false);
      assert.equal(activeContextTurnSignal(session), nextSignal);
    }));
  assert.equal(execution.signal, oldSignal);
  assert.equal(contextTurnMeter(session).toolBatches, 0);
});

test('workspace previews are dropped with the former owner’s admission', () => {
  const { session } = fixture();
  session.isOwnSeq = (seq) => seq === 10;
  const signal = new AbortController().signal;
  let owned = true;
  admitContextTurn(session, signal, 1, 'edit', undefined, () => owned);
  observeWorkspaceChanges(session, { type: 'workspace/changes', seq: 10, data: { turn: 1 } });
  const service = { summary: () => ({ turn: 1, files: [], total: 0 }) };
  assert.equal(previewWorkspaceChanges(service, session, {}).available, true);
  owned = false;
  assert.equal(activeContextTurnSignal(session), undefined);
  assert.equal(previewWorkspaceChanges(service, session, {}).available, false);
});

test('a provider stream with conflicting terminal frames never commits the edit', async () => {
  const { session, request, result } = fixture();
  assert.ok(stage(session, [result.id]).staged);
  for await (const _ of dispatchContextRequest(session, request(), async function* () {
    yield { type: 'finish', reason: { kind: 'error' } };
    yield { type: 'finish', reason: { kind: 'stop' } };
  })) { /* malformed provider response */ }
  assert.equal(contextCandidates(session).pending, false);
  assert.deepEqual(contextCandidates(session).shortened, []);
});

test('Bot and group metering stays opt-in and rejects replay, work, memory and other relays', () => {
  const privateChat = { kind: 'bot' };
  const member = { kind: 'member', roomId: 'r' };
  const flags = { measureBot: true, measureGroup: true };
  const source = { kind: 'bot', form: 'relay', role: 'room', roomId: 'r', userOriginated: true };
  const relay = (overrides = {}, body = 'This round so far (oldest first):\nUser: Hello') => ({
    role: 'user', source: { ...source, ...overrides }, content: [text(body)],
  });
  assert.equal(freehandTurnMode({}, privateChat, [user('Hello')]), undefined);
  assert.equal(freehandTurnMode({}, undefined, [user('Hello')]), 'edit');
  assert.equal(freehandTurnMode({}, undefined, [user('Hello')], { contextEdits: false }), 'meter');
  assert.equal(freehandTurnMode({}, privateChat, [user('Hello')], flags), 'meter');
  assert.equal(freehandTurnMode({}, member, [relay()]), undefined);
  assert.equal(freehandTurnMode({}, member, [relay()], flags), 'meter');
  for (const overrides of [{ askedBy: 'b' }, { resumed: true }, { resumedUpstream: true }, { retried: true },
    { deferred: true }, { work: 'w' }, { resultRef: 'w' }, { silent: true }, { userOriginated: false },
    { roomId: 'other' }, { form: 'snapshot' }, { kind: 'heartbeat' }]) {
    assert.equal(freehandTurnMode({}, member, [relay(overrides)], flags), undefined);
  }
  assert.equal(freehandTurnMode({}, member, [relay({}, 'Quoted history:\nUser: Hello')], flags), undefined);
  assert.equal(freehandTurnMode({}, { kind: 'task' }, [user('Hello')], flags), undefined);
  assert.equal(freehandTurnMode({ header: { delegationDepth: 1 } }, privateChat, [user('Hello')], flags), undefined);
});

test('meter-only admission preserves the original request even when a previous edit exists', async () => {
  const { session, result, request } = fixture();
  assert.ok(stage(session, [result.id]).staged);
  await send(session, request());
  const signal = new AbortController().signal;
  admitContextTurn(session, signal, 2, 'meter');
  const original = { ...request(), signal };
  assert.equal(await send(session, original), original);
  assert.equal(contextTurnMeter(session).attempts, 1);
  assert.equal(contextTurnMeter(session).requestsWithProjection, 0);
  assert.equal(contextTurnMeter(session).projectedToolResultCharactersRemoved, 0);
  assert.equal(activeContextTurnSignal(session), undefined);
  assert.deepEqual(contextCandidates(session).shortened, [result.id]);
});

test('observational metering stops if the admitted Bot changes owner', async () => {
  const { session, request } = fixture();
  const signal = new AbortController().signal;
  let currentOwner = 'original';
  admitContextTurn(session, signal, 1, 'meter', undefined, () => currentOwner === 'original');
  const input = { ...request(), signal };
  assert.equal(await send(session, input), input);
  assert.equal(contextTurnMeter(session).attempts, 1);
  currentOwner = 'different';
  let meterAtDispatch;
  for await (const _chunk of dispatchContextRequest(session, input, async function* (sent) {
    assert.equal(sent, input);
    meterAtDispatch = contextTurnMeter(session);
    yield { type: 'finish', reason: { kind: 'stop' } };
  })) { /* Drain. */ }
  assert.equal(meterAtDispatch, null);
  assert.equal(contextTurnMeter(session), null);
});

test('a prepared route change cannot reuse accepted or pending edits for the same provider and model names', async () => {
  const { session, result, request } = fixture();
  const signal = new AbortController().signal;
  const control = { ...request(), signal };
  const makeRoute = (snapshot, baseUrl) => preparedFreehandRoute(bindFreehandRoute({}, snapshot,
    { provider: control.provider, id: control.model, api: 'openai-responses', baseUrl }, 'fixture-v1'));
  const drain = async (route) => {
    let sent;
    for await (const _ of dispatchContextRequest(session, control, async function* (input) {
      sent = input;
      yield { type: 'finish', reason: { kind: 'stop' } };
    }, { route })) { /* drain */ }
    return sent;
  };
  const first = {};
  admitContextTurn(session, signal, 1);
  assert.equal(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision, ids: [result.id] }, signal).staged, true);
  assert.notEqual(await drain(makeRoute(first, 'https://a.invalid/v1')), control);
  assert.notEqual(await drain(makeRoute(first, 'https://a.invalid/v1')), control);
  assert.equal(await drain(makeRoute({}, 'https://a.invalid/v1')), control, 'a new configuration snapshot is a different route');
  assert.deepEqual(contextCandidates(session).shortened, []);
  assert.equal(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision, ids: [result.id] }, signal).staged, true);
  assert.equal(await drain(null), control, 'unknown prepared calls retain the full request');
  assert.equal(contextCandidates(session).pending, false);
  assert.match(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).reason, /not verified/);
});

test('an unbound adapter retains native tool timing and cannot carry a timeout suggestion back to a bound route', async () => {
  const { session, request } = fixture();
  const signal = new AbortController().signal;
  const execution = { agent: { session }, name: 'read', signal };
  const limits = new Map([['read', 4000]]);
  const makeRoute = (snapshot) => preparedFreehandRoute(bindFreehandRoute({}, snapshot,
    { provider: 'test', id: 'test', api: 'openai-responses', baseUrl: 'https://a.invalid/v1' }, 'fixture'));
  const snapshot = {};
  const bound = makeRoute(snapshot);
  admitContextTurn(session, signal, 1);
  async function dispatch(route) {
    for await (const _ of dispatchContextRequest(session, { ...request(), signal }, async function* () {
      yield { type: 'finish', reason: { kind: 'tool-calls' } };
    }, { route })) { /* drain */ }
  }
  await dispatch(bound);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'read', timeoutMs: 100 }).applied, true);
  await dispatch(makeRoute(snapshot));
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'read', timeoutMs: 200 }).effectiveTimeoutMs, 100);
  await dispatch(makeRoute({}));
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'read', timeoutMs: 200 }).effectiveTimeoutMs, 200);
  await dispatch(null);
  await measureContextToolBatch(session, signal, 1, () => limitContextToolDispatch(execution, limits,
    () => assert.equal(execution.signal, signal)));
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'read', timeoutMs: 200 }).applied, false);
  await dispatch(bound);
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'read', timeoutMs: 200 }).effectiveTimeoutMs, 200);
});

test('an explicit route allowlist gates projections and tool limits without disabling observation', async () => {
  const { session, request, result } = fixture();
  const signal = new AbortController().signal;
  const snapshot = {};
  const makeRoute = (baseUrl) => preparedFreehandRoute(bindFreehandRoute({}, snapshot,
    { provider: 'test', id: 'test', api: 'openai-responses', baseUrl }, 'fixture'));
  const allowed = makeRoute('https://allowed.invalid/v1');
  const unlisted = makeRoute('https://unlisted.invalid/v1');
  admitContextTurn(session, signal, 1, 'edit', undefined, undefined,
    { experimentalRoutes: new Set([allowed.digest]) });
  const input = { ...request(), signal };
  let sent;
  async function dispatch(route) {
    for await (const _ of dispatchContextRequest(session, input, async function* (value) {
      sent = value;
      yield { type: 'finish', reason: { kind: 'tool-calls' } };
    }, { route })) { /* drain */ }
  }
  await dispatch(allowed);
  assert.equal(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).staged, true);
  await dispatch(allowed);
  assert.notEqual(sent, input);
  await dispatch(unlisted);
  assert.equal(sent, input);
  const limits = new Map([['read', 4000]]);
  const execution = { agent: { session }, name: 'read', signal };
  assert.equal(suggestContextToolTimeout(session, limits, { tool: 'read', timeoutMs: 100 }).applied, false);
  await measureContextToolBatch(session, signal, 1, () => limitContextToolDispatch(execution, limits,
    () => assert.equal(execution.signal, signal)));
  await dispatch(allowed);
  assert.equal(sent, input, 'an unlisted route discards the previous projection');
  assert.equal(contextTurnMeter(session).attempts, 4);
});

function fixture() {
  const callId = 'call-1';
  const call = createAssistantMessage({ source: { provider: 'test', model: 'test' },
    content: [{ type: 'tool-call', id: callId, name: 'read', arguments: '{}' }] });
  const result = createToolResultMessage({ callId, isError: false, content: [text('start' + 'a'.repeat(5000) + 'end')] });
  const error = createToolResultMessage({ callId: 'call-2', isError: true, content: [text('failure'.repeat(900))] });
  const messages = [user('Preserve this instruction'), call, result, error,
    ...Array.from({ length: 12 }, () => user('recent'))];
  const session = { id: 'freehand-fixture', surface: { contentGeneration: 0 }, deriveMessages: () => [...messages] };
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
  assert.equal(await send(session, original), original);
});

test('an unrelated request cannot discard a pending edit from an admitted turn', async () => {
  const { session, result, request } = fixture();
  const signal = new AbortController().signal;
  admitContextTurn(session, signal, 1);
  assert.ok(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).staged);
  const unrelated = { ...request(), signal: new AbortController().signal };
  assert.equal(await send(session, unrelated), unrelated);
  assert.equal(contextCandidates(session).pending, true);
  const projected = (await send(session, { ...request(), signal })).messages[2].content[0].text;
  assert.match(projected, /Middle omitted/);
  assert.equal(contextTurnMeter(session).requestsWithProjection, 1);
  assert.equal(contextTurnMeter(session).projectedToolResultCharactersRemoved, result.content[0].text.length - projected.length);
});

test('a delayed stream from a previous turn cannot discard a newer staged edit', async () => {
  const { session, result, request } = fixture();
  const first = new AbortController().signal;
  const second = new AbortController().signal;
  admitContextTurn(session, first, 1);
  const original = { ...request(), signal: first };
  const delayed = dispatchContextRequest(session, original, async function* (input) {
    assert.equal(input, original);
    yield { type: 'finish', reason: { kind: 'stop' } };
  }, { turn: 1, step: 1 });
  admitContextTurn(session, second, 2);
  assert.ok(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, second).staged);
  for await (const _ of delayed) { /* Drain the old stream. */ }
  assert.equal(contextCandidates(session).pending, true);
  assert.equal(contextTurnMeter(session).attempts, 0);
  assert.match((await send(session, { ...request(), signal: second })).messages[2].content[0].text, /Middle omitted/);
});

test('a delayed dispatch cannot consume a later turn edit even with a shared signal', async () => {
  const { session, result, request } = fixture();
  const signal = new AbortController().signal;
  admitContextTurn(session, signal, 1);
  const oldRequest = { ...request(), signal };
  const seen = [];
  const provider = async function* (input) {
    seen.push(input);
    yield { type: 'finish', reason: { kind: 'stop' } };
  };
  const delayed = dispatchContextRequest(session, oldRequest, provider, { turn: 1, step: 1 });
  settleContextTurn(session, { turn: 1 });
  admitContextTurn(session, signal, 2);
  assert.ok(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).staged);
  for await (const _ of delayed) { /* Drain the late request without changing its input. */ }
  assert.equal(seen.length, 1);
  assert.ok(seen[0] === oldRequest, 'a previous turn must dispatch its original request');
  assert.equal(contextCandidates(session).pending, true);
  assert.equal(contextTurnMeter(session).attempts, 0);
  for await (const _ of dispatchContextRequest(session, oldRequest, provider, { turn: 1, step: 2 })) { /* drain */ }
  assert.ok(seen[1] === oldRequest, 'an old turn position must also be rejected at dispatch');
  assert.equal(contextCandidates(session).pending, true);
  assert.equal(contextTurnMeter(session).attempts, 0);
  const newer = { ...request(), signal };
  for await (const _ of dispatchContextRequest(session, newer, provider, { turn: 2, step: 1 })) { /* drain */ }
  assert.match(seen[2].messages[2].content[0].text, /Middle omitted/);
  assert.equal(contextTurnMeter(session).attempts, 1);
});

test('ending the owning turn discards unapplied edits even when no model request follows', async () => {
  const { session, result, request } = fixture();
  const signal = new AbortController().signal;
  admitContextTurn(session, signal, 4);
  assert.ok(stageContextEdit(session, { action: 'shorten', revision: contextCandidates(session).revision,
    ids: [result.id] }, signal).staged);
  settleContextTurn(session, { turn: 3, reason: { kind: 'completed' } });
  assert.equal(contextCandidates(session).pending, true);
  settleContextTurn(session, { turn: 4, reason: { kind: 'completed' } });
  assert.equal(contextCandidates(session).pending, false);
  const unscoped = request();
  assert.equal(await send(session, unscoped), unscoped);
});

test('ambiguous tool results are neither offered nor projected after staging', async () => {
  const { session, result, messages, request } = fixture();
  assert.ok(stage(session, [result.id]).staged);
  messages.splice(3, 0, createToolResultMessage({ callId: result.toolCallId, isError: false,
    content: [text('A second result for the same call')] }));
  assert.deepEqual(contextCandidates(session).candidates, []);
  const original = request();
  assert.equal(await send(session, original), original);
  assert.deepEqual(contextCandidates(session).shortened, []);
});

test('a projected tool result never alters nearby attachment or opaque replay metadata', async () => {
  const { session, result, messages, request } = fixture();
  const image = Object.freeze({ type: 'image', attachment: Object.freeze({
    attachmentId: 'fixture-image', mediaType: 'image/png', bytes: 40, width: 2, height: 2,
  }) });
  const withImage = createUserMessage({ source: { kind: 'user' }, content: [text('Read this too'), image] });
  messages.push(withImage);
  const replayMessage = Object.freeze({ ...messages[1], source: Object.freeze({ ...messages[1].source,
    replayState: Object.freeze({ fixture: 'opaque' }),
  }) });
  messages[1] = replayMessage;
  assert.ok(stage(session, [result.id]).staged);
  const sent = await send(session, request());
  assert.equal(sent.messages[1], replayMessage);
  assert.equal(sent.messages.at(-1), withImage);
  assert.deepEqual(sent.messages.at(-1).content[1], image);
  assert.notEqual(sent.messages[2], result);
});

test('an invalidated accepted edit changes the revision before another edit can be staged', async () => {
  const { session, result, messages, request } = fixture();
  assert.ok(stage(session, [result.id]).staged);
  await send(session, request());
  const prior = contextCandidates(session).revision;
  messages.splice(2, 1);
  const original = request();
  assert.equal(await send(session, original), original);
  assert.ok(contextCandidates(session).revision > prior);
  assert.deepEqual(contextCandidates(session).shortened, []);
});

test('retained evidence is copied verbatim from the original and survives session reload', async () => {
  const { messages, result } = fixture();
  const evidence = '合同编号：火萤-𠮷-2026；保留这一行。';
  const replacement = createToolResultMessage({ callId: result.toolCallId, isError: false,
    content: [text(`${'a'.repeat(2000)}\n${evidence}\n${'b'.repeat(2600)}`)] });
  messages[2] = replacement;
  const session = Session.create('freehand-evidence');
  for (const message of messages) {
    const type = message.role === 'tool' ? 'tool/result' : `${message.role}/message`;
    const data = message.role === 'user' ? message : { message, turn: 1, step: 1 };
    if (message.role === 'assistant') data.stream = [];
    session.append(type, data, { surfaceOp: 'append' });
  }
  const input = (s) => ({ provider: 'test', model: 'test', messages: s.deriveMessages() });
  const edit = { action: 'retain_excerpt', revision: contextCandidates(session).revision, ids: [replacement.id] };
  for (const excerpt of ['invented', 'aaaa', '\udfB7-2026']) {
    assert.equal(stageContextEdit(session, { ...edit, excerpt }).staged, false);
  }
  assert.ok(stageContextEdit(session, { ...edit, excerpt: evidence }).staged);
  const sent = await send(session, input(session));
  const shown = sent.messages[2].content[0].text;
  assert.ok(shown.includes(`\n${evidence}\n`));
  assert.ok(shown.length < replacement.content[0].text.length);
  assert.equal(session.deriveMessages()[2].content[0].text, replacement.content[0].text);
  const events = session.snapshotEvents();
  assert.ok(!JSON.stringify(events.at(-1)).includes(evidence));
  const reopened = Session.create(session.id, events, session.header);
  contextCandidates(reopened);
  assert.equal((await send(reopened, input(reopened))).messages[2].content[0].text, shown);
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

  const writeFailure = Session.create(session.id, saved, session.header);
  admitContextTurn(writeFailure, signal);
  assert.deepEqual(contextCandidates(writeFailure).shortened, [result.id]);
  writeFailure.append = () => { throw new Error('checkpoint append failed'); };
  const switched = { ...request, messages: writeFailure.deriveMessages(), model: 'alternate' };
  assert.equal(await send(writeFailure, switched), switched);
  const originalRoute = { ...request, messages: writeFailure.deriveMessages() };
  assert.equal(await send(writeFailure, originalRoute), originalRoute);
  assert.deepEqual(contextCandidates(writeFailure).shortened, []);
});

test('an output limit is not approval for a newly shortened projection', async () => {
  const { session, result, request } = fixture();
  assert.ok(stage(session, [result.id]).staged);
  const first = await send(session, request(), 'max-tokens');
  assert.match(first.messages[2].content[0].text, /Middle omitted/);
  const original = request();
  assert.equal(await send(session, original), original);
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
  const { packages } = JSON.parse(readFileSync(new URL('../package-lock.json', import.meta.url)));
  const checkPin = (name, parent = import.meta.url) => {
    const manifest = findPackageJSON(name, parent);
    const installed = JSON.parse(readFileSync(manifest));
    assert.equal(installed.name, name);
    assert.equal(installed.version, packages[`node_modules/${name}`].version, `${name} differs from the engine lock`);
    return manifest;
  };
  // The adapter's patch digest cannot detect a different transitive wire serializer.
  const adapter = '@deepseek-ai/dsh-llm-pi-ai';
  const serializer = checkPin('@earendil-works/pi-ai', import.meta.resolve(adapter));
  checkPin('openai', serializer);
  const patchedSource = (name) => {
    checkPin(name);
    const url = import.meta.resolve(name);
    const original = { format: 'module', source: readFileSync(new URL(url)) };
    const patched = patchInstalledModule(url, original);
    assert.notEqual(patched, original, `required compatibility patch skipped: ${name}`);
    const unknown = { ...original, source: Buffer.concat([original.source, Buffer.from('\n// newer build')]) };
    assert.equal(patchInstalledModule(url, unknown), unknown);
    return patched.source;
  };
  assert.match(patchedSource('@deepseek-ai/dsh-agent-loop'), /dispatchContextRequest\(this\.session, request/);
  const llm = patchedSource('@deepseek-ai/dsh-llm');
  assert.match(llm, /carryFreehandRoute\(/);
  assert.match(llm, /const projected = projectLearningMemory\(options\)/);
  assert.match(llm, /isAgentLoopRequest\(options\) \? markAgentLoopRequest\(projected\)/);
  const bound = patchedSource(adapter);
  assert.match(bound, /bindFreehandRoute\(/);
  assert.match(bound, /model\.api === "openai-responses" \? createResponsesContract\(\) : null/);
  assert.match(bound, /onProviderStreamEvent: native\.observe/);
  const revision = bound.match(/["']pi-ai:([^"']+)["']/)?.[1];
  assert.equal(revision, packages[`node_modules/${adapter}`].version, 'stale adapter route revision');
  installModuleRedirects();
  await import('@deepseek-ai/dsh-agent-loop');
  const { hasContextDispatch } = await import('../runtime/freehand-context.mjs');
  assert.equal(hasContextDispatch(), true);
});

test('plugin stages through the native tool contract and drops a cancelled turn’s unapplied edit', async (t) => {
  const home = mkdtempSync(join(tmpdir(), 'freehand-plugin-'));
  const priorHome = process.env.DSH_HOME;
  process.env.DSH_HOME = home;
  t.after(() => {
    if (priorHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = priorHome;
    rmSync(home, { recursive: true, force: true });
  });
  const { default: FreehandContext } = await import('../plugins/freehand-context/index.mjs');
  const { markContextDispatchAvailable } = await import('../runtime/freehand-context.mjs');
  markContextDispatchAvailable();
  const { session, result, request } = fixture();
  const agent = { session };
  let hook;
  let sessionEvent;
  let tool;
  let preview;
  let timeoutTool;
  let taskTool;
  session.isOwnSeq = (seq) => seq === 11 || seq === 12;
  const changes = { summary: (_sessionId, seq) => {
    assert.equal(seq, 11, 'background changes are never exposed');
    return { turn: 4, total: 1, files: [{ path: 'notes.md', display: 'notes.md', added: 1, deleted: 0 }] };
  } };
  const ctx = {
    on: (name, handler) => {
      if (name === 'agent/pre-step') hook = handler;
      if (name === 'session/event') sessionEvent = handler;
    },
    effect: (install) => install(),
    inject: (dependencies, apply) => {
      assert.deepEqual(dependencies, ['workspaceChanges']);
      apply({ ...ctx, workspaceChanges: changes });
    },
    tools: { register: (definition, options) => {
      assert.equal(options.when({ agent }), true);
      assert.equal(options.when({ agent: { session: { header: { origin: 'subagent' } } } }), false);
      assert.equal(options.when({ agent: { session: { header: { delegationDepth: 1 } } } }), false);
      if (definition.name === 'preview_workspace_changes') preview = definition;
      else if (definition.name === 'suggest_tool_timeout') timeoutTool = definition;
      else if (definition.name === 'track_task_usage') taskTool = definition;
      else tool = definition;
    } },
  };
  new FreehandContext(ctx);
  assert.equal(tool, undefined);
  assert.equal(preview, undefined);
  new FreehandContext(ctx, { enabled: true, contextEdits: false });
  const controlSignal = new AbortController().signal;
  hook({ agent, signal: controlSignal, turn: 1, step: 1, messages: [user('Control trial')] }, () => {});
  const control = { ...request(), signal: controlSignal };
  assert.equal(await send(session, control), control);
  assert.equal(contextTurnMeter(session).attempts, 1);
  assert.equal(tool, undefined);
  assert.equal(preview, undefined);
  assert.equal(timeoutTool, undefined);
  assert.equal(taskTool, undefined);
  new FreehandContext(ctx, { enabled: true, contextEdits: false, taskUsage: true, workspacePreview: true,
    toolTimeouts: false, toolTimeoutsMs: { read: 4000 } });
  const isolated = new AbortController().signal;
  hook({ agent, signal: isolated, turn: 4, step: 1, messages: [user('Observe without rewriting')] }, () => {});
  const untouched = { ...request(), signal: isolated };
  assert.equal(await send(session, untouched), untouched);
  assert.equal(tool, undefined);
  assert.equal(timeoutTool, undefined);
  assert.equal((await taskTool.execute({ action: 'start' }, { agent, signal: isolated })).available, true);
  sessionEvent(session, { type: 'workspace/changes', seq: 11, data: { turn: 4 } });
  assert.equal((await preview.execute({}, { agent, signal: isolated })).available, true);
  const unchangedExecution = { agent, name: 'read', signal: isolated };
  await measureContextToolBatch(session, isolated, 1, () =>
    limitContextToolDispatch(unchangedExecution, new Map([['read', 100]]), () => {
      assert.equal(unchangedExecution.signal, isolated);
    }));
  sessionEvent(session, { type: 'turn/end', data: { turn: 4, reason: { kind: 'completed' } } });
  const observation2 = new AbortController().signal;
  hook({ agent, signal: observation2, turn: 5, step: 1, messages: [user('Inspect the previous usage')] }, () => {});
  assert.equal((await taskTool.execute({ action: 'inspect' }, { agent, signal: observation2 })).attempts, 1);
  new FreehandContext(ctx, { enabled: true, toolTimeoutsMs: { read: 4000 } });
  hook({ agent, signal: isolated, turn: 6, step: 1, messages: [] }, () => {});
  assert.equal((await timeoutTool.execute({ tool: 'read', timeoutMs: 200 }, { agent })).applied, false);
  assert.match((await preview.execute({}, { agent })).reason, /user-started/);
  const first = new AbortController();
  hook({ agent, signal: first.signal, step: 1, messages: [user('Continue the task')] }, () => {});
  const invocation = { agent, signal: AbortSignal.any([first.signal]) };
  assert.equal((await taskTool.execute({ action: 'start' }, invocation)).available, true);
  assert.equal((await timeoutTool.execute({ tool: 'read', timeoutMs: 200 }, invocation)).effectiveTimeoutMs, 200);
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
  const returned = { ...request(), signal: new AbortController().signal };
  hook({ agent, signal: returned.signal, turn: 8, step: 1, messages: [user('Review the earlier report')] }, () => {});
  mkdirSync(join(home, 'bot'));
  const teamFile = join(home, 'bot', 'state.json');
  writeFileSync(teamFile, JSON.stringify({ bots: { b: { sessionId: session.id } } }));
  sessionEvent(session, { type: 'user/message', data: { source: { kind: 'user' } } });
  writeFileSync(teamFile, JSON.stringify({ bots: {} }));
  assert.equal(await send(session, returned), returned, 'a live ownership change permanently drops the projection');
  assert.deepEqual(contextCandidates(session).shortened, []);
  assert.equal(contextTaskMeter(session).available, false);

  const background = { ...next, signal: new AbortController().signal };
  hook({ agent, signal: background.signal, step: 1, messages: [createUserMessage({ source: { kind: 'heartbeat' }, content: [text('Check in')] })] }, () => {});
  assert.equal(await send(session, background), background);
  assert.match((await preview.execute({}, { agent })).reason, /user-started/);
  assert.equal((await timeoutTool.execute({ tool: 'read', timeoutMs: 200 }, { agent })).applied, false);
  assert.match((await tool.execute({ action: 'inspect' }, { agent })).reason, /user-started/);
  const last = new AbortController();
  hook({ agent, signal: last.signal, turn: 4, step: 1, messages: [user('Next task')] }, () => {});
  assert.ok((await tool.execute({ action: 'inspect' }, { agent })).candidates);
  sessionEvent(session, { type: 'workspace/changes', seq: 11, data: { turn: 4 } });
  sessionEvent(session, { type: 'turn/end', data: { turn: 4, reason: { kind: 'blocked' } } });
  assert.match((await tool.execute({ action: 'inspect' }, { agent })).reason, /user-started/);
  sessionEvent(session, { type: 'workspace/changes', seq: 12, data: { turn: 5 } });
  const migrated = new AbortController();
  hook({ agent, signal: migrated.signal, turn: 6, step: 1, messages: [user('Read another report')] }, () => {});
  assert.equal((await preview.execute({}, { agent })).turn, 4);
  assert.equal((await preview.execute({ turn: 5 }, { agent })).available, false);
  assert.ok(activeContextTurnSignal(session));
  writeFileSync(teamFile, JSON.stringify({ bots: { b: { sessionId: session.id } } }));
  // A tool can already be in the request's catalog when ownership changes.
  assert.match((await tool.execute({ action: 'inspect' }, { agent })).reason, /user-started/);
  assert.match((await preview.execute({}, { agent })).reason, /user-started/);
  hook({ agent, signal: migrated.signal, turn: 6, step: 2, messages: [] }, () => {});
  assert.equal(activeContextTurnSignal(session), undefined);
  const afterMigration = { ...request(), signal: migrated.signal };
  assert.equal(await send(session, afterMigration), afterMigration);
});

test('experimental usage shows the last provider counters without inventing missing values', async () => {
  const { session, request } = fixture();
  const signal = new AbortController().signal;
  admitContextTurn(session, signal);
  const stream = dispatchContextRequest(session, { ...request(), signal }, async function* () {
    yield { type: 'usage', usage: { inputTokens: 32, outputTokens: 5, cacheReadTokens: 0 } };
    yield { type: 'text-delta', index: 0, text: 'Reply' };
    yield { type: 'finish', reason: { kind: 'stop' } };
  });
  for await (const _chunk of stream) { /* Drain the provider stream. */ }
  const { lastRequest } = contextCandidates(session);
  assert.ok(lastRequest.elapsedMs >= 0);
  assert.ok(Number.isInteger(lastRequest.firstOutputMs) && lastRequest.firstOutputMs >= 0 && lastRequest.firstOutputMs <= lastRequest.elapsedMs);
  assert.deepEqual(lastRequest.usage, { inputTokens: 32, cacheReadTokens: 0,
    cacheWriteTokens: null, outputTokens: 5, reasoningTokens: null, totalTokens: null });
});

test('turn meter counts each dispatch once across a failed attempt, retry and later step', async () => {
  const { session, request } = fixture();
  const controller = new AbortController();
  const signal = controller.signal;
  const input = { ...request(), signal };
  session.requestContext = () => ({ provider: input.provider, model: input.model, contextWindow: 65_536 });
  admitContextTurn(session, signal);
  async function finish(step, kind, ...usages) {
    const stream = dispatchContextRequest(session, input, async function* () {
      for (const usage of usages) yield { type: 'usage', usage };
      yield { type: 'finish', reason: { kind } };
    }, { turn: 1, step });
    for await (const _chunk of stream) { /* Drain the provider stream. */ }
  }
  await finish(1, 'error', { inputTokens: 10 });
  await finish(1, 'tool-calls', { inputTokens: 20 }, { inputTokens: 20, outputTokens: 5, cacheReadTokens: 0 });
  session.surface.contentGeneration++;
  await finish(2, 'aborted');
  const { turnMeter } = contextCandidates(session);
  assert.equal(turnMeter.lastAdvertisedContextWindow, 65_536);
  assert.equal(turnMeter.lastFirstOutputMs, null);
  assert.deepEqual([turnMeter.attempts, turnMeter.retries, turnMeter.finished, turnMeter.failed, turnMeter.cancelled], [3, 1, 1, 1, 1]);
  assert.deepEqual(turnMeter.usage.inputTokens, { observed: 30, reportedAttempts: 2 });
  assert.deepEqual(turnMeter.usage.cacheReadTokens, { observed: 0, reportedAttempts: 1 });
  assert.deepEqual(turnMeter.usage.cacheWriteTokens, { observed: null, reportedAttempts: 0 });
  assert.ok(turnMeter.modelElapsedMs <= turnMeter.elapsedMs);
  await assert.rejects(measureContextToolBatch(session, signal, 2, async () => { throw new Error('batch failed'); }), /batch failed/);
  settleContextTurn(session, { turn: 1, reason: { kind: 'error' } });
  const settled = contextCandidates(session).turnMeter;
  assert.equal(settled.turnOutcome, 'error');
  assert.equal(settled.toolBatches, 1);
  assert.equal(settled.toolCallsRequested, 2);
  admitContextTurn(session, new AbortController().signal);
  await finish(2, 'stop', { inputTokens: 200 });
  assert.equal(contextCandidates(session).turnMeter.attempts, 0);
  assert.equal(contextCandidates(session).turnMeter.lastAdvertisedContextWindow, null);
});

test('estimates use explicit route and long-prompt prices, with incomplete attempts marked', async () => {
  const { session, request } = fixture();
  const signal = new AbortController().signal;
  const tier = { minPromptTokens: 0, input: 1, cacheRead: 1, cacheWrite: 1, output: 1 };
  const snapshot = {};
  const binding = (baseUrl) => preparedFreehandRoute(bindFreehandRoute({}, snapshot,
    { provider: 'test', id: 'test', api: 'openai-responses', baseUrl }, 'fixture'));
  const intended = binding('https://example.invalid/v1');
  const otherEndpoint = binding('https://another.invalid/v1');
  const rates = [{ provider: 'test', model: 'test', routeDigest: intended.digest, currency: 'USD', tiers: [tier,
    { ...tier, minPromptTokens: 5_000, cacheRead: 2, output: 4 }] }];
  admitContextTurn(session, signal, 1, 'edit', rates);
  const usage = { inputTokens: 0, cacheReadTokens: 5_000, cacheWriteTokens: 0, outputTokens: 5_000, reasoningTokens: 1_000 };
  async function dispatch(route, counters, prepared = intended) {
    for await (const _ of dispatchContextRequest(session, { ...request(), signal, ...route }, async function* () {
      yield { type: 'usage', usage: counters };
      yield { type: 'finish', reason: { kind: 'stop' } };
    }, { turn: 1, step: 1, route: prepared })) { /* Drain. */ }
  }
  await dispatch({}, usage);
  session.requestContext = () => ({ provider: 'test', model: 'test', contextWindow: 65_536 });
  await dispatch({ model: 'other' }, usage);
  assert.equal(contextTurnMeter(session).lastAdvertisedContextWindow, null);
  await dispatch({}, { ...usage, cacheWriteTokens: undefined });
  await dispatch({}, usage, otherEndpoint);
  await dispatch({}, usage, null);
  assert.deepEqual(contextTurnMeter(session).estimatedCost, { pricedAttempts: 1, complete: false, totals: { USD: 0.03 } });
});
