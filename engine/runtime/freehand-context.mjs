// Model-selected request projection. DSH retains the original events and tools.
import { appendPluginRecord, pluginRecordOf } from '@deepseek-ai/dsh-session';
import { AsyncLocalStorage } from 'node:async_hooks';
import { estimateRequestCost } from './freehand-rates.mjs';

const RECORD = 'plugin:firefly/freehand-context';
const RECENT_MESSAGES = 12;
const MIN_RESULT_LENGTH = 4096;
const MAX_EDITS = 16;
const KEEP = 512;
const USAGE_FIELDS = ['inputTokens', 'cacheReadTokens', 'cacheWriteTokens', 'outputTokens', 'reasoningTokens', 'totalTokens'];
const editsBySession = new WeakMap();
const eligibleTurns = new WeakMap();
const metersBySession = new WeakMap();
const activeToolBatches = new AsyncLocalStorage();
let dispatchAvailable = false;

export function markContextDispatchAvailable() { dispatchAvailable = true; }
export function hasContextDispatch() { return dispatchAvailable; }
export function activeContextTurnSignal(session) {
  const signal = eligibleTurns.get(session);
  return signal?.aborted || metersBySession.get(session)?.mode !== 'edit' ? undefined : signal;
}

export function admitContextTurn(session, signal, turn, mode = 'edit', rates) {
  eligibleTurns.set(session, signal);
  metersBySession.set(session, { signal, turn, mode, rates, cost: new Map(), pricedAttempts: 0,
    started: performance.now(), attempts: 0, retries: 0,
    finished: 0, failed: 0, cancelled: 0, modelElapsedMs: 0, lastPosition: undefined,
    toolBatches: 0, toolCallsRequested: 0, toolBatchElapsedMs: 0,
    toolDispatches: 0, toolDispatchElapsedMs: 0, shellJobs: 0, shellQueueElapsedMs: 0, shellJobsCancelledInQueue: 0,
    usage: Object.fromEntries(USAGE_FIELDS.map((field) => [field, { total: 0, reported: 0 }])) });
  if (mode === 'edit') stateFor(session);
}
export function forgetContextTurn(session) {
  eligibleTurns.delete(session);
  metersBySession.delete(session);
}

function meterView(meter) {
  if (!meter) return null;
  const { attempts, retries, finished, failed, cancelled, modelElapsedMs, usage,
    toolBatches, toolCallsRequested, toolBatchElapsedMs } = meter;
  return { attempts, retries, finished, failed, cancelled, modelElapsedMs: Math.round(modelElapsedMs),
    toolBatches, toolCallsRequested, toolBatchElapsedMs: Math.round(toolBatchElapsedMs),
    toolDispatches: meter.toolDispatches, toolDispatchElapsedMs: Math.round(meter.toolDispatchElapsedMs),
    shellJobs: meter.shellJobs, shellQueueElapsedMs: Math.round(meter.shellQueueElapsedMs),
    shellJobsCancelledInQueue: meter.shellJobsCancelledInQueue,
    elapsedMs: Math.round((meter.ended ?? performance.now()) - meter.started),
    turnOutcome: meter.outcome ?? null,
    estimatedCost: meter.pricedAttempts ? { pricedAttempts: meter.pricedAttempts,
      complete: meter.pricedAttempts === attempts, totals: Object.fromEntries(meter.cost) } : null,
    usage: Object.fromEntries(USAGE_FIELDS.map((field) => {
      const { total, reported } = usage[field];
      return [field, { observed: reported ? total : null, reportedAttempts: reported }];
    })) };
}

export function contextTurnMeter(session) { return meterView(metersBySession.get(session)); }

export function settleContextTurn(session, { turn, reason }) {
  const meter = metersBySession.get(session);
  if (meter && meter.turn === turn && meter.ended === undefined) {
    meter.ended = performance.now();
    meter.outcome = reason?.kind ?? null;
    if (eligibleTurns.get(session) === meter.signal) eligibleTurns.delete(session);
    if (meter.attempts > 0) return meterView(meter);
  }
}

export function measureContextToolBatch(session, signal, size, run) {
  const meter = metersBySession.get(session);
  if (!meter || meter.signal !== signal) return run();
  return runMeasuredBatch(session, meter, size, run);
}

async function runMeasuredBatch(session, meter, size, run) {
  const started = performance.now();
  meter.toolBatches++;
  meter.toolCallsRequested += size;
  const batch = { session, meter, open: true };
  try { return await activeToolBatches.run(batch, run); }
  finally {
    batch.open = false;
    meter.toolBatchElapsedMs += performance.now() - started;
  }
}

export function measureContextToolDispatch(session, run) {
  const batch = activeToolBatches.getStore();
  if (!batch?.open || batch.session !== session) return run();
  return runMeasuredToolDispatch(batch.meter, run);
}

async function runMeasuredToolDispatch(meter, run) {
  const started = performance.now();
  meter.toolDispatches++;
  try { return await run(); }
  finally { meter.toolDispatchElapsedMs += performance.now() - started; }
}

// Capture the submitting batch, since the eventual worker may be released by another conversation.
export function captureShellQueueMeter(session) {
  const batch = activeToolBatches.getStore();
  if (!batch?.open || batch.session !== session) return undefined;
  return (elapsedMs, cancelledInQueue) => {
    batch.meter.shellJobs++;
    batch.meter.shellQueueElapsedMs += elapsedMs;
    if (cancelledInQueue) batch.meter.shellJobsCancelledInQueue++;
  };
}

function eligible(message, index, length) {
  return index < length - RECENT_MESSAGES
    && message.role === 'tool' && message.isError !== true
    && message.content.length === 1 && message.content[0].type === 'text'
    && message.content[0].text.length >= MIN_RESULT_LENGTH;
}

function precedingCalls(messages) {
  const calls = new Map();
  for (let index = 0; index < messages.length; index++) {
    const message = messages[index];
    if (message.role !== 'assistant') continue;
    for (const block of message.content) {
      if (block.type !== 'tool-call') continue;
      calls.set(block.id, calls.has(block.id) ? Infinity : index);
    }
  }
  return calls;
}

function stateFor(session) {
  const existing = editsBySession.get(session);
  const generation = session.surface.contentGeneration;
  if (existing?.generation === generation) return existing;
  const state = { generation, revision: (existing?.revision ?? -1) + 1, accepted: new Set(), pending: undefined };
  if (!existing && typeof session.ownEvents === 'function') {
    const events = session.ownEvents();
    for (let i = events.length - 1; i >= 0; i--) {
      const event = events[i];
      if (event.type !== RECORD) continue;
      const saved = pluginRecordOf(event)?.data;
      if (saved?.version === 1 && saved.sessionId === session.id && saved.generation === generation
        && Array.isArray(saved.ids) && saved.ids.length <= MAX_EDITS && saved.ids.every((id) => typeof id === 'string')
        && new Set(saved.ids).size === saved.ids.length && typeof saved.provider === 'string' && typeof saved.model === 'string') {
        state.accepted = new Set(saved.ids);
        state.route = { provider: saved.provider, model: saved.model };
      }
      break;
    }
  }
  editsBySession.set(session, state);
  return state;
}

function commitEdit(session, state, request, ids) {
  const route = { provider: request.provider, model: request.model };
  if (typeof session.ownEvents === 'function') {
    try {
      appendPluginRecord(session, RECORD, { version: 1, sessionId: session.id,
        generation: state.generation, ...route, ids: [...ids] });
    } catch {
      return;
    }
  }
  state.accepted = ids;
  state.route = route;
}

export function contextCandidates(session) {
  const state = stateFor(session);
  const messages = session.deriveMessages();
  const calls = precedingCalls(messages);
  const candidates = [];
  for (let i = messages.length - RECENT_MESSAGES - 1; i >= 0 && candidates.length < MAX_EDITS; i--) {
    const message = messages[i];
    if (state.accepted.has(message.id) || !eligible(message, i, messages.length)
      || !(calls.get(message.toolCallId) < i)) continue;
    candidates.push({ id: message.id, characters: message.content[0].text.length, preview: message.content[0].text.slice(0, 160) });
  }
  return { revision: state.revision, candidates, shortened: [...state.accepted], pending: Boolean(state.pending),
    lastRequest: state.lastRequest ?? null, turnMeter: contextTurnMeter(session) };
}

export function stageContextEdit(session, { action, revision, ids }, signal) {
  const state = stateFor(session);
  if (state.revision !== revision || state.pending) return { staged: false, reason: 'View the current context again before editing.' };
  if (!Array.isArray(ids) || ids.length === 0 || ids.length > MAX_EDITS || new Set(ids).size !== ids.length) {
    return { staged: false, reason: 'Provide unique result IDs from the current context view.' };
  }
  const available = action === 'shorten' ? new Set(contextCandidates(session).candidates.map(({ id }) => id)) : state.accepted;
  if (!['shorten', 'restore'].includes(action) || !ids.every((id) => available.has(id))) {
    return { staged: false, reason: 'Some selected results are no longer available for this edit.' };
  }
  const next = new Set(state.accepted);
  for (const id of ids) {
    if (action === 'shorten') next.add(id);
    else next.delete(id);
  }
  if (next.size > MAX_EDITS) return { staged: false, reason: 'Restore some results before shortening more.' };
  state.pending = { ids: next, signal };
  state.revision++;
  return { staged: true, revision: state.revision };
}

function projectContextRequest(session, request) {
  const state = editsBySession.get(session);
  if (!state || state.generation !== session.surface.contentGeneration) return undefined;
  if (state.route && (state.route.provider !== request.provider || state.route.model !== request.model)) {
    commitEdit(session, state, request, new Set());
    state.pending = undefined;
    state.revision++;
    return undefined;
  }
  const pending = state.pending;
  if (pending?.signal?.aborted || (pending?.signal && pending.signal !== request.signal)) {
    state.pending = undefined;
    state.revision++;
    return projectContextRequest(session, request);
  }
  const filter = pending?.ids ?? state.accepted;
  if (!pending && filter.size === 0) return undefined;
  const calls = filter.size ? precedingCalls(request.messages) : undefined;
  let applied = 0;
  const messages = request.messages.map((message, index, all) => {
    if (!filter.has(message.id) || !eligible(message, index, all.length) || !(calls.get(message.toolCallId) < index)) return message;
    applied++;
    const text = message.content[0].text;
    const shortened = `${text.slice(0, KEEP)}\n[Middle omitted by context edit. Restore result ${message.id} to read it.]\n${text.slice(-KEEP)}`;
    return Object.freeze({ ...message, content: Object.freeze([Object.freeze({ ...message.content[0], text: shortened })]) });
  });
  if (applied !== filter.size) {
    if (!pending) {
      commitEdit(session, state, request, new Set());
      return undefined;
    }
    state.pending = undefined;
    state.revision++;
    return projectContextRequest(session, request);
  }
  return {
    request: Object.freeze({ ...request, messages: Object.freeze(messages) }),
    settle(accepted) {
      if (!pending || state.pending !== pending) return;
      if (accepted && state.generation === session.surface.contentGeneration) {
        commitEdit(session, state, request, pending.ids);
      }
      state.pending = undefined;
      state.revision++;
    },
  };
}

async function* streamContextRequest(session, request, stream, position) {
  const meter = metersBySession.get(session);
  const edit = meter?.mode === 'meter' ? undefined : projectContextRequest(session, request);
  const count = meter && request.signal === meter.signal && request.signal && !request.signal.aborted;
  if (count) {
    meter.attempts++;
    meter.turn ??= position?.turn;
    if (position && meter.lastPosition?.turn === position.turn && meter.lastPosition?.step === position.step) meter.retries++;
    meter.lastPosition = position;
  }
  let accepted = false;
  let aborted = false;
  let drained = false;
  let usage = null;
  const started = performance.now();
  try {
    for await (const chunk of stream(edit?.request ?? request)) {
      if (chunk.type === 'finish') {
        accepted = ['stop', 'tool-calls', 'max-tokens'].includes(chunk.reason?.kind);
        aborted = chunk.reason?.kind === 'aborted';
      }
      if (chunk.type === 'usage') {
        usage = Object.fromEntries(USAGE_FIELDS.map((field) => {
          const value = chunk.usage?.[field];
          return [field, Number.isSafeInteger(value) && value >= 0 ? value : null];
        }));
      }
      yield chunk;
    }
    drained = true;
    edit?.settle(accepted && !request.signal?.aborted);
  } finally {
    edit?.settle(false);
    const elapsedMs = performance.now() - started;
    if (count) {
      meter.modelElapsedMs += elapsedMs;
      if (aborted || request.signal.aborted) meter.cancelled++;
      else if (drained && accepted) meter.finished++;
      else meter.failed++;
      // One final usage frame per attempt, even if a provider emits cumulative updates.
      for (const field of USAGE_FIELDS) {
        const value = usage?.[field];
        if (value == null) continue;
        meter.usage[field].total += value;
        meter.usage[field].reported++;
      }
      const cost = estimateRequestCost(meter.rates, request, usage);
      if (cost) {
        const total = (meter.cost.get(cost.currency) ?? 0) + cost.amount;
        if (Number.isFinite(total)) {
          meter.pricedAttempts++;
          meter.cost.set(cost.currency, total);
        }
      }
    }
    const state = editsBySession.get(session);
    if (state?.generation === session.surface.contentGeneration && metersBySession.get(session) === meter) {
      state.lastRequest = { elapsedMs: Math.round(elapsedMs), usage };
    }
  }
}

export function dispatchContextRequest(session, request, stream, position) {
  const meter = metersBySession.get(session);
  if (meter?.mode === 'meter') {
    return request.signal && eligibleTurns.get(session) === request.signal
      ? streamContextRequest(session, request, stream, position) : stream(request);
  }
  const state = request.signal && eligibleTurns.get(session) === request.signal
    ? stateFor(session) : editsBySession.get(session);
  if (!state || state.generation !== session.surface.contentGeneration) {
    return stream(request);
  }
  if (request.signal && eligibleTurns.get(session) !== request.signal) {
    if (state.pending) {
      state.pending = undefined;
      state.revision++;
    }
    return stream(request);
  }
  return streamContextRequest(session, request, stream, position);
}
