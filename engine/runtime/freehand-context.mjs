// Model-selected request projection. DSH retains the original events and tools.
import { appendPluginRecord, pluginRecordOf } from '@deepseek-ai/dsh-session';
import { AsyncLocalStorage } from 'node:async_hooks';
import { createHash } from 'node:crypto';
import { estimateRequestCost, observedPromptTokens } from './freehand-rates.mjs';
import { reportedUsage } from './responses-contract.mjs';
import { projectLearningMemory } from './learning-memory.mjs';
import { forgetWorkspaceChanges } from './freehand-workspace.mjs';

const RECORD = 'plugin:firefly/freehand-context';
const RECENT_MESSAGES = 12;
const MIN_RESULT_LENGTH = 4096;
const MAX_EDITS = 16;
const KEEP = 512;
const MAX_EXCERPT = 2048;
const USAGE_FIELDS = ['inputTokens', 'cacheReadTokens', 'cacheWriteTokens', 'outputTokens', 'reasoningTokens', 'totalTokens'];
const editsBySession = new WeakMap();
const eligibleTurns = new WeakMap();
const metersBySession = new WeakMap();
const taskMeters = new WeakMap();
const MAX_TASK_TURNS = 32;
const activeToolBatches = new AsyncLocalStorage();
let dispatchAvailable = false;

export function markContextDispatchAvailable() { dispatchAvailable = true; }
export function hasContextDispatch() { return dispatchAvailable; }
export function activeContextTurnSignal(session, capability = 'contextEdits') {
  const signal = eligibleTurns.get(session);
  const meter = metersBySession.get(session);
  if (!signal || signal.aborted || !meter?.capabilities[capability] || !ownsContextMeter(session, meter)) return undefined;
  if ((capability === 'contextEdits' || capability === 'toolTimeouts') &&
    (meter.preparedRoute === null || (meter.experimentalRoutes && !meter.experimentalRoutes.has(meter.preparedRoute?.digest)))) return undefined;
  return signal;
}
export function ownsLiveWorkspaceTurn(session, turn) {
  return Boolean(activeContextTurnSignal(session, 'workspacePreview')) && metersBySession.get(session)?.turn === turn;
}

export function admitContextTurn(session, signal, turn, mode = 'edit', rates, stillOwned, controls = {}) {
  eligibleTurns.set(session, signal);
  const capabilities = { contextEdits: mode === 'edit', taskUsage: controls.taskUsage ?? mode === 'edit',
    toolTimeouts: controls.toolTimeouts ?? mode === 'edit', workspacePreview: controls.workspacePreview ?? mode === 'edit' };
  metersBySession.set(session, { signal, turn, mode, rates, stillOwned, capabilities,
    experimentalRoutes: controls.experimentalRoutes, cost: new Map(), pricedAttempts: 0,
    observeRoute: controls.observeRoute,
    // Only a consented native observation gets a turn-relative timeline.
    stages: controls.observeRoute ? {} : undefined,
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
  discardPendingEdit(session);
}

// Revoke only the matching admission. A late callback from an old batch must
// never drop a newer turn or its task window.
function ownsContextMeter(session, meter) {
  if (metersBySession.get(session) !== meter) return false;
  if (!meter.stillOwned || meter.stillOwned()) return true;
  revokeContextOwnership(session);
  return false;
}

export function revokeContextOwnership(session) {
  forgetContextTaskMeter(session);
  forgetContextTurn(session);
  forgetWorkspaceChanges(session);
  const state = editsBySession.get(session);
  if (state && (state.accepted.size || state.route || state.routeUnknown || state.lastRequest)) {
    state.accepted = new Map();
    state.route = undefined;
    state.routeUnknown = undefined;
    state.lastRequest = undefined;
    state.revision++;
  }
}

export function recheckContextTurnOwner(session) {
  const meter = metersBySession.get(session);
  if (meter) ownsContextMeter(session, meter);
}

function discardPendingEdit(session, signal) {
  const state = editsBySession.get(session);
  if (state?.pending && (signal === undefined || state.pending.signal === signal)) {
    state.pending = undefined;
    state.revision++;
  }
}

function meterView(meter) {
  if (!meter) return null;
  const { attempts, retries, finished, failed, cancelled, modelElapsedMs, usage,
    toolBatches, toolCallsRequested, toolBatchElapsedMs } = meter;
  return { attempts, retries, finished, failed, cancelled, modelElapsedMs: Math.round(modelElapsedMs),
    ...(meter.stages ? { stages: { ...meter.stages } } : {}),
    toolBatches, toolCallsRequested, toolBatchElapsedMs: Math.round(toolBatchElapsedMs),
    toolDispatches: meter.toolDispatches, toolDispatchElapsedMs: Math.round(meter.toolDispatchElapsedMs),
    toolTimeoutSignals: meter.toolTimeoutSignals ?? 0,
    shellJobs: meter.shellJobs, shellQueueElapsedMs: Math.round(meter.shellQueueElapsedMs),
    shellJobsCancelledInQueue: meter.shellJobsCancelledInQueue,
    elapsedMs: Math.round((meter.ended ?? performance.now()) - meter.started),
    turnOutcome: meter.outcome ?? null,
    lastObservedPromptTokens: meter.lastObservedPromptTokens ?? null,
    lastCacheReadTokens: meter.lastCacheReadTokens ?? null,
    lastAdvertisedContextWindow: meter.lastAdvertisedContextWindow ?? null,
    lastFirstOutputMs: meter.lastFirstOutputMs ?? null,
    requestsWithProjection: meter.requestsWithProjection ?? 0,
    projectedToolResultCharactersRemoved: meter.projectedToolResultCharactersRemoved ?? 0,
    estimatedCost: meter.pricedAttempts ? { pricedAttempts: meter.pricedAttempts,
      complete: meter.pricedAttempts === attempts, totals: Object.fromEntries(meter.cost) } : null,
    usage: Object.fromEntries(USAGE_FIELDS.map((field) => {
      const { total, reported } = usage[field];
      return [field, { observed: reported ? total : null, reportedAttempts: reported }];
    })) };
}

export function contextTurnMeter(session) {
  const meter = metersBySession.get(session);
  return meter && ownsContextMeter(session, meter) ? meterView(meter) : null;
}
export function forgetContextTaskMeter(session) { taskMeters.delete(session); }

// An explicitly started window on this live conversation; no heuristic based
// on user/model text and no change to DSH accounting or persisted chat events.
export function contextTaskMeter(session, action = 'inspect') {
  const current = metersBySession.get(session);
  if (!activeContextTurnSignal(session, 'taskUsage') || !current) return { available: false, reason: 'No eligible turn.' };
  let task = taskMeters.get(session);
  if (action === 'start' && (!task || task.closed)) {
    task = { turns: [], closed: false };
    taskMeters.set(session, task);
  }
  if (!task) return { available: false, reason: 'No task tracking window.' };
  const includeCurrent = !task.closed && current.attempts > 0;
  if (action === 'finish' && !task.closed) {
    if (includeCurrent) task.turns.push(meterView(current));
    task.closed = true;
    task.partialLastTurn = true;
  }
  const views = !task.closed && includeCurrent ? [...task.turns, meterView(current)] : task.turns;
  const sum = (key) => views.reduce((total, view) => total + view[key], 0);
  const usage = Object.fromEntries(USAGE_FIELDS.map((field) => {
    const reportedAttempts = views.reduce((total, view) => total + view.usage[field].reportedAttempts, 0);
    return [field, { reportedAttempts, observed: reportedAttempts
      ? views.reduce((total, view) => total + (view.usage[field].observed ?? 0), 0) : null }];
  }));
  const attempts = sum('attempts');
  const pricedAttempts = views.reduce((total, view) => total + (view.estimatedCost?.pricedAttempts ?? 0), 0);
  const totals = new Map();
  for (const view of views) for (const [currency, cost] of Object.entries(view.estimatedCost?.totals ?? {})) {
    if (totals.get(currency) === null) continue;
    const combined = (totals.get(currency) ?? 0) + cost;
    totals.set(currency, Number.isFinite(combined) ? combined : null);
  }
  return { available: true, closed: task.closed, turnLimit: MAX_TASK_TURNS, turns: views.length,
    partialLastTurn: task.partialLastTurn === true || (!task.closed && includeCurrent),
    attempts, retries: sum('retries'), toolDispatches: sum('toolDispatches'), usage,
    estimatedCost: pricedAttempts ? { pricedAttempts, complete: pricedAttempts === attempts && ![...totals.values()].includes(null),
      totals: Object.fromEntries(totals) } : null };
}

// Trusted session events distinguish a streamed suggestion from a completed
// tool. IDs are used for in-flight matching only, never in the sample.
export function observeCardEvent(session, { type, data }) {
  const meter = metersBySession.get(session);
  const stages = meter?.stages;
  if (!stages || meter.turn !== data?.turn || meter.ended !== undefined || meter.signal.aborted) return;
  const offset = () => Math.round(performance.now() - meter.started);
  // Count only later steps. Parallel tools may finish in a different order.
  if (type === 'tool/call' && meter.firstLimitStep !== undefined && Number.isSafeInteger(data.step)
    && data.step > meter.firstLimitStep) {
    stages.callsAfterLimit++;
  }
  if (type === 'assistant/message' && stages.inlineMarkerMs === undefined) {
    const content = data.message?.content;
    if (Array.isArray(content) && content.some(block => block?.type === 'text' && typeof block.text === 'string'
      && /(?:^|\n)[ \t]*(?:`{3,}|~{3,})[ \t]*firefly-view[ \t]*\r?(?:\n|$)/.test(block.text))) {
      // Presence of a marker, not an assertion of successful rendering.
      stages.inlineMarkerMs = offset();
    }
  } else if (type === 'tool/call' && data.name === 'show_view') {
    if (!Number.isSafeInteger(data.step) || data.step < 0) return;
    stages.viewCallMs ??= offset();
    stages.viewCalls = (stages.viewCalls ?? 0) + 1;
    const pending = meter.pendingViews ??= new Map();
    if (pending.size < 32 && typeof data.callId === 'string' && data.callId.length > 0 && data.callId.length <= 256) {
      const streamed = meter.cardStreams?.step === data.step ? meter.cardStreams.byId.get(data.callId) : undefined;
      meter.cardStreams?.byId.delete(data.callId);
      pending.set(data.callId, { step: data.step, start: offset(), streamed });
    }
  } else if (type === 'tool/result') {
    const call = meter.pendingViews?.get(data.message?.toolCallId);
    if (!call || call.step !== data.step) return;
    meter.pendingViews.delete(data.message.toolCallId);
    const { content } = data.message;
    const isError = data.message.isError ?? data.isError;
    const result = Array.isArray(content) && content.length === 1 && content[0]?.type === 'text' ? content[0].text : null;
    if (!isError && !data.error && result === 'The view is on screen.') {
      // The first streamed call may have failed. Only this pair refers to
      // the same view; count later receipts without moving either endpoint.
      stages.viewsAccepted = (stages.viewsAccepted ?? 0) + 1;
      if (stages.viewReceiptMs === undefined) {
        if (call.streamed) {
          stages.acceptedViewRequestMs = call.streamed.request;
          if (call.streamed.reasoning !== undefined) stages.acceptedViewReasoningMs = call.streamed.reasoning;
          stages.acceptedViewStreamMs = call.streamed.first;
          stages.acceptedViewLastDeltaMs = call.streamed.last;
        }
        stages.acceptedViewCallMs = call.start;
        stages.viewReceiptMs = offset();
      }
    }
    const refusal = typeof result === 'string' && /^The view is ([1-9]\d*) bytes; the limit is 8192\.$/.exec(result);
    if (!isError && !data.error && refusal && Number.isSafeInteger(+refusal[1]) && +refusal[1] > 8192) {
      stages.viewOverLimit = (stages.viewOverLimit ?? 0) + 1;
      if (stages.limitedViewResultMs === undefined) {
        meter.firstLimitStep = call.step;
        stages.callsAfterLimit = 0;
        stages.limitedViewResultMs = offset();
        if (call.streamed) {
          stages.limitedViewRequestMs = call.streamed.request;
          if (call.streamed.reasoning !== undefined) stages.limitedViewReasoningMs = call.streamed.reasoning;
          stages.limitedViewStreamMs = call.streamed.first;
          stages.limitedViewLastDeltaMs = call.streamed.last;
        }
      }
    }
  }
}

export function settleContextTurn(session, { turn, reason }) {
  const meter = metersBySession.get(session);
  if (meter && meter.turn === turn && meter.ended === undefined && ownsContextMeter(session, meter)) {
    meter.ended = performance.now();
    meter.pendingViews = undefined;
    meter.outcome = reason?.kind ?? null;
    if (eligibleTurns.get(session) === meter.signal) eligibleTurns.delete(session);
    discardPendingEdit(session, meter.signal);
    if (meter.attempts > 0) {
      const view = meterView(meter);
      const task = meter.capabilities.taskUsage && taskMeters.get(session);
      if (task && !task.closed) {
        task.turns.push(view);
        if (task.turns.length >= MAX_TASK_TURNS) task.closed = true;
      }
      return view;
    }
  }
}

export function measureContextToolBatch(session, signal, size, run) {
  const meter = metersBySession.get(session);
  if (!meter || meter.signal !== signal || meter.ended !== undefined || signal.aborted || !ownsContextMeter(session, meter)) return run();
  return runMeasuredBatch(session, meter, size, run);
}

async function runMeasuredBatch(session, meter, size, run) {
  const started = performance.now();
  meter.toolBatches++;
  meter.toolCallsRequested += size;
  const batch = { session, meter, open: true, routeEpoch: meter.routeEpoch,
    timeoutSuggestions: meter.toolTimeoutSuggestions && new Map(meter.toolTimeoutSuggestions) };
  try { return await activeToolBatches.run(batch, run); }
  finally {
    batch.open = false;
    meter.toolBatchElapsedMs += performance.now() - started;
  }
}

export function measureContextToolDispatch(session, run) {
  const batch = activeToolBatches.getStore();
  if (!batch?.open || batch.session !== session || batch.meter.ended !== undefined || batch.meter.signal.aborted
    || !ownsContextMeter(session, batch.meter)) return run();
  return runMeasuredToolDispatch(batch.meter, run);
}

// Suggestions can only tighten configured limits for the rest of this turn.
// They never grant a tool, affect another session, or alter a running call.
export function suggestContextToolTimeout(session, limits, { tool, timeoutMs }) {
  const meter = metersBySession.get(session);
  if (!activeContextTurnSignal(session, 'toolTimeouts') || meter?.ended !== undefined) return { applied: false, reason: 'No eligible turn.' };
  const ceiling = limits.get(tool);
  if (!ceiling) return { applied: false, reason: 'No configured limit for that tool.' };
  if (!Number.isSafeInteger(timeoutMs) || timeoutMs < 100) return { applied: false, reason: 'Use an integer timeout of at least 100 ms.' };
  const suggestions = meter.toolTimeoutSuggestions ??= new Map();
  const previous = suggestions.get(tool) ?? ceiling;
  const effective = Math.min(previous, timeoutMs);
  if (effective < previous) suggestions.set(tool, effective);
  return { applied: effective < previous, tool, effectiveTimeoutMs: effective, expires: 'turn-end' };
}

// This is a cooperative limit, never a Promise.race: the executor still waits
// until the tool stops, so an expired call cannot be mistaken for a safe retry.
export function limitContextToolDispatch(execution, limits, run) {
  const batch = activeToolBatches.getStore();
  if (!batch?.open || batch.session !== execution.agent?.session) return run();
  if (batch.meter.ended !== undefined || batch.meter.signal.aborted || !ownsContextMeter(batch.session, batch.meter)
    || !activeContextTurnSignal(batch.session, 'toolTimeouts') || batch.routeEpoch !== batch.meter.routeEpoch) return run();
  const configured = limits?.get(execution.name);
  const ms = Math.min(configured ?? 0, batch.timeoutSuggestions?.get(execution.name) ?? Infinity);
  if (!ms || execution.signal.aborted) return run();
  return runWithToolLimit(execution, batch, ms, run);
}

async function runWithToolLimit(execution, { session, meter, routeEpoch }, ms, run) {
  const original = execution.signal;
  const deadline = new AbortController();
  const timer = setTimeout(() => {
    if (original.aborted || meter.ended !== undefined || !ownsContextMeter(session, meter) || routeEpoch !== meter.routeEpoch) return;
    meter.toolTimeoutSignals = (meter.toolTimeoutSignals ?? 0) + 1;
    deadline.abort(new DOMException('Configured tool time limit reached', 'TimeoutError'));
  }, ms);
  execution.signal = AbortSignal.any([original, deadline.signal]);
  try { return await run(); }
  finally {
    clearTimeout(timer);
    execution.signal = original;
  }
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
  if (!batch?.open || batch.session !== session || batch.meter.ended !== undefined
    || !ownsContextMeter(session, batch.meter)) return undefined;
  return (elapsedMs, cancelledInQueue) => {
    if (!batch.open || batch.meter.ended !== undefined || !ownsContextMeter(session, batch.meter)) return;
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

function toolPairs(messages, wanted) {
  const calls = new Map();
  const results = new Map();
  for (let index = 0; index < messages.length; index++) {
    const message = messages[index];
    if (message.role === 'tool') {
      const id = message.toolCallId;
      if (wanted && !wanted.has(id)) continue;
      results.set(id, results.has(id) ? -1 : index);
      continue;
    }
    if (message.role !== 'assistant') continue;
    for (const block of message.content) {
      if (block.type !== 'tool-call' || (wanted && !wanted.has(block.id))) continue;
      calls.set(block.id, calls.has(block.id) ? Infinity : index);
    }
  }
  return (message, index) => results.get(message.toolCallId) === index && calls.get(message.toolCallId) < index;
}

function validExcerpt(range) {
  return range === null || (Array.isArray(range) && range.length === 3
    && Number.isSafeInteger(range[0]) && Number.isSafeInteger(range[1]) && range[0] >= KEEP && range[1] > range[0]
    && range[1] - range[0] <= MAX_EXCERPT && typeof range[2] === 'string' && /^[\da-f]{64}$/.test(range[2]));
}

const excerptDigest = (excerpt) => createHash('sha256').update(excerpt, 'utf16le').digest('hex');

function validBoundary(text, index) {
  const unit = text.charCodeAt(index);
  return !(unit >= 0xdc00 && unit <= 0xdfff);
}

function stateFor(session) {
  const existing = editsBySession.get(session);
  const generation = session.surface.contentGeneration;
  if (existing?.generation === generation) return existing;
  const state = { generation, revision: (existing?.revision ?? -1) + 1, accepted: new Map(), pending: undefined };
  if (!existing && typeof session.ownEvents === 'function') {
    const events = session.ownEvents();
    for (let i = events.length - 1; i >= 0; i--) {
      const event = events[i];
      if (event.type !== RECORD) continue;
      const saved = pluginRecordOf(event)?.data;
      const edits = saved?.version === 1 && Array.isArray(saved.ids) ? saved.ids.map((id) => [id, null])
        : saved?.version === 2 ? saved.edits : undefined;
      if (saved?.sessionId === session.id && saved.generation === generation
        && Array.isArray(edits) && edits.length <= MAX_EDITS && edits.every((entry) => Array.isArray(entry)
          && entry.length === 2 && typeof entry[0] === 'string' && validExcerpt(entry[1]))
        && new Set(edits.map(([id]) => id)).size === edits.length && typeof saved.provider === 'string' && typeof saved.model === 'string') {
        state.accepted = new Map(edits);
        state.route = { provider: saved.provider, model: saved.model };
      }
      break;
    }
  }
  editsBySession.set(session, state);
  return state;
}

function commitEdit(session, state, request, edits, binding) {
  const route = { provider: request.provider, model: request.model, ...(binding ? { binding } : {}) };
  // A prepared snapshot is process-local. Do not persist endpoints, credentials,
  // or an edit that a future process cannot tie to the same adapter configuration.
  if (!binding && typeof session.ownEvents === 'function') {
    try {
      appendPluginRecord(session, RECORD, { version: 2, sessionId: session.id,
        generation: state.generation, ...route, edits: [...edits] });
    } catch {
      return false;
    }
  }
  state.accepted = edits;
  state.route = route;
  return true;
}

function invalidateEdits(session, state, request, binding) {
  if (!commitEdit(session, state, request, new Map(), binding)) {
    // A failed journal append must not keep using an invalid projection in
    // this live session. A reload revalidates the old record against the route.
    state.accepted = new Map();
    state.route = undefined;
  }
  state.pending = undefined;
  state.revision++;
}

function candidateResults(state, messages) {
  const paired = toolPairs(messages);
  const candidates = [];
  for (let i = messages.length - RECENT_MESSAGES - 1; i >= 0 && candidates.length < MAX_EDITS; i--) {
    const message = messages[i];
    if (state.accepted.has(message.id) || !eligible(message, i, messages.length)
      || !paired(message, i)) continue;
    candidates.push(message);
  }
  return candidates;
}

export function contextCandidates(session) {
  const turnMeter = contextTurnMeter(session);
  const state = stateFor(session);
  const candidates = candidateResults(state, session.deriveMessages()).map(({ id, content }) => ({
    id, characters: content[0].text.length, preview: content[0].text.slice(0, 160),
  }));
  return { revision: state.revision, candidates, shortened: [...state.accepted.keys()], pending: Boolean(state.pending),
    lastRequest: state.lastRequest ?? null, turnMeter };
}

export function stageContextEdit(session, { action, revision, ids, excerpt }, signal) {
  const state = stateFor(session);
  if (state.routeUnknown) return { staged: false, reason: 'The current provider route is not verified for context editing.' };
  if (state.revision !== revision || state.pending) return { staged: false, reason: 'View the current context again before editing.' };
  if (!Array.isArray(ids) || ids.length === 0 || ids.length > MAX_EDITS || new Set(ids).size !== ids.length) {
    return { staged: false, reason: 'Provide unique result IDs from the current context view.' };
  }
  if (!['shorten', 'retain_excerpt', 'restore'].includes(action)) {
    return { staged: false, reason: 'Choose a supported context edit.' };
  }
  const available = action === 'restore' ? state.accepted
    : new Map(candidateResults(state, session.deriveMessages()).map((result) => [result.id, result]));
  if (!ids.every((id) => available.has(id))) {
    return { staged: false, reason: 'Some selected results are no longer available for this edit.' };
  }
  let range = null;
  if (action === 'retain_excerpt') {
    if (ids.length !== 1 || typeof excerpt !== 'string' || excerpt.length === 0 || excerpt.length > MAX_EXCERPT) {
      return { staged: false, reason: 'Provide one result ID and an exact excerpt of at most 2048 characters.' };
    }
    const text = available.get(ids[0]).content[0].text;
    const start = text.indexOf(excerpt);
    const end = start + excerpt.length;
    if (start < KEEP || end > text.length - KEEP || text.lastIndexOf(excerpt) !== start
      || !validBoundary(text, start) || !validBoundary(text, end)) {
      return { staged: false, reason: 'The excerpt must appear exactly once wholly within the middle of the original result.' };
    }
    range = [start, end, excerptDigest(excerpt)];
  }
  const next = new Map(state.accepted);
  for (const id of ids) {
    if (action === 'restore') next.delete(id);
    else next.set(id, range);
  }
  if (next.size > MAX_EDITS) return { staged: false, reason: 'Restore some results before shortening more.' };
  state.pending = { edits: next, signal };
  state.revision++;
  return { staged: true, revision: state.revision };
}

function projectContextRequest(session, request, binding) {
  const state = editsBySession.get(session);
  if (!state || state.generation !== session.surface.contentGeneration) return undefined;
  if (binding === null) {
    // Unknown adapters keep standard DSH behavior. Neither staged edits nor
    // accepted edits may carry across the unverified dispatch.
    if (state.pending || state.accepted.size) {
      state.accepted = new Map();
      state.pending = undefined;
      state.route = undefined;
      state.revision++;
    }
    state.route = undefined;
    state.routeUnknown = true;
    return undefined;
  }
  state.routeUnknown = false;
  if (state.route && (state.route.provider !== request.provider || state.route.model !== request.model ||
    state.route.binding?.digest !== binding?.digest || state.route.binding?.snapshot !== binding?.snapshot)) {
    invalidateEdits(session, state, request, binding);
    return undefined;
  }
  if (!state.route && binding) state.route = { provider: request.provider, model: request.model, binding };
  const pending = state.pending;
  if (pending?.signal?.aborted || (pending?.signal && pending.signal !== request.signal)) {
    state.pending = undefined;
    state.revision++;
    return projectContextRequest(session, request, binding);
  }
  const filter = pending?.edits ?? state.accepted;
  if (!pending && filter.size === 0) return undefined;
  const wanted = new Set();
  if (filter.size) {
    for (const message of request.messages) {
      if (message.role === 'tool' && filter.has(message.id)) wanted.add(message.toolCallId);
    }
  }
  const paired = filter.size ? toolPairs(request.messages, wanted) : undefined;
  let applied = 0;
  let charactersRemoved = 0;
  const messages = filter.size ? request.messages.map((message, index, all) => {
    if (!filter.has(message.id) || !eligible(message, index, all.length) || !paired(message, index)) return message;
    const text = message.content[0].text;
    const range = filter.get(message.id);
    const excerpt = range ? text.slice(range[0], range[1]) : '';
    if (range && (range[1] > text.length - KEEP || !validBoundary(text, range[0]) || !validBoundary(text, range[1])
      || excerptDigest(excerpt) !== range[2])) return message;
    applied++;
    const head = validBoundary(text, KEEP) ? KEEP : KEEP + 1;
    const tail = validBoundary(text, text.length - KEEP) ? text.length - KEEP : text.length - KEEP - 1;
    const shortened = `${text.slice(0, head)}\n[Middle omitted by context edit. Restore result ${message.id} to read it.]\n`
      + (range ? `${excerpt}\n[Middle omission continues.]\n` : '') + text.slice(tail);
    charactersRemoved += text.length - shortened.length;
    return Object.freeze({ ...message, content: Object.freeze([Object.freeze({ ...message.content[0], text: shortened })]) });
  }) : request.messages;
  if (applied !== filter.size) {
    if (!pending) {
      invalidateEdits(session, state, request, binding);
      return undefined;
    }
    state.pending = undefined;
    state.revision++;
    return projectContextRequest(session, request, binding);
  }
  return {
    request: messages === request.messages ? request : Object.freeze({ ...request, messages: Object.freeze(messages) }),
    charactersRemoved,
    settle(accepted) {
      if (!pending || state.pending !== pending) return;
      if (accepted && state.generation === session.surface.contentGeneration) {
        commitEdit(session, state, request, pending.edits, binding);
      }
      state.pending = undefined;
      state.revision++;
    },
  };
}

function matchesContextPosition(meter, position) {
  return !meter || (meter.ended === undefined && (meter.turn === undefined || position?.turn === undefined
    || meter.turn === position.turn));
}

async function* streamContextRequest(session, request, stream, position, meter) {
  // Async generators start on first iteration, which can be after dispatch
  // returned. Bind it to the original admission even if the caller reuses a signal.
  if (metersBySession.get(session) !== meter || !matchesContextPosition(meter, position)
    || (request.signal && (eligibleTurns.get(session) !== request.signal || request.signal.aborted))) {
    yield* stream(request);
    return;
  }
  if (meter && !ownsContextMeter(session, meter)) {
    yield* stream(request);
    return;
  }
  const route = position?.route;
  if (meter?.observeRoute && !meter.observeRoute(route, request)) {
    // Revoking observation does not retry the request or affect provider selection.
    forgetContextTurn(session);
    yield* stream(request);
    return;
  }
  // Production dispatch supplies null for an adapter whose binding is unknown.
  // Do not let that adapter apply or inherit a deadline from a previous call.
  if (meter && route !== undefined) {
    const previous = meter.preparedRoute;
    if (previous !== route && (previous?.snapshot !== route?.snapshot || previous?.digest !== route?.digest)) {
      meter.toolTimeoutSuggestions = undefined;
      meter.routeEpoch = (meter.routeEpoch ?? 0) + 1;
    }
    meter.preparedRoute = route;
  }
  const editRoute = meter?.experimentalRoutes && !meter.experimentalRoutes.has(route?.digest) ? null : route;
  const edit = meter?.mode === 'meter' ? undefined : projectContextRequest(session, request, editRoute);
  const count = meter && request.signal === meter.signal && request.signal && !request.signal.aborted;
  let contextWindow = null;
  if (count) {
    const context = session.requestContext?.();
    if (context?.provider === request.provider && context.model === request.model
      && Number.isSafeInteger(context.contextWindow) && context.contextWindow > 0) contextWindow = context.contextWindow;
    meter.attempts++;
    if (edit?.request !== undefined && edit.request !== request) {
      meter.requestsWithProjection = (meter.requestsWithProjection ?? 0) + 1;
      meter.projectedToolResultCharactersRemoved = (meter.projectedToolResultCharactersRemoved ?? 0) + edit.charactersRemoved;
    }
    meter.turn ??= position?.turn;
    if (position && meter.lastPosition?.turn === position.turn && meter.lastPosition?.step === position.step) meter.retries++;
    meter.lastPosition = position;
  }
  let accepted = false;
  let terminalFrames = 0;
  let aborted = false;
  let drained = false;
  let usage = null;
  let firstOutputMs = null;
  let truncated = false;
  const started = performance.now();
  const stages = count && meter.stages;
  // Scope stream identifiers to the latest request of this step. Never
  // retain arguments, text, or export IDs. Bound both indexes like pendingViews.
  let cards;
  if (stages) {
    stages.requestStartMs ??= Math.round(started - meter.started);
    meter.cardStreams = undefined;
    if (Number.isSafeInteger(position?.step) && position.step >= 0) {
      cards = { step: position.step, byIndex: new Map(), byId: new Map() };
    }
  }
  try {
    for await (const chunk of stream(edit?.request ?? request)) {
      if (firstOutputMs === null && ((chunk.type === 'text-delta' || chunk.type === 'reasoning-delta') && chunk.text?.length
        || chunk.type === 'tool-call-delta' && (chunk.name?.length || chunk.argumentsDelta?.length))) {
        const output = performance.now();
        firstOutputMs = Math.round(output - started);
        if (stages && stages.firstOutputMs === undefined) {
          stages.firstOutputMs = Math.round(output - meter.started);
          stages.firstOutputWaitMs = firstOutputMs;
        }
      }
      // Only the endpoints of reasoning before this card, in this request.
      // The interval can include network gaps. Never retain the contents.
      if (cards && chunk.type === 'reasoning-delta' && chunk.text?.length) {
        const tick = Math.round(performance.now() - meter.started);
        cards.reasoningFirst ??= tick;
        cards.reasoningLast = tick;
      }
      if (stages && chunk.type === 'text-delta' && chunk.text?.length) {
        stages.firstTextMs ??= Math.round(performance.now() - meter.started);
      } else if (stages && chunk.type === 'tool-call-delta' && (chunk.name || chunk.argumentsDelta)) {
        const now = Math.round(performance.now() - meter.started);
        stages.firstToolMs ??= now;
        if (chunk.name === 'show_view') stages.viewStreamMs ??= now;
        if (cards && Number.isSafeInteger(chunk.index) && chunk.index >= 0) {
          const prior = cards.byIndex.get(chunk.index);
          if (prior) {
            if ((chunk.id && chunk.id !== prior.id) || (chunk.name && chunk.name !== 'show_view')) prior.ambiguous = true;
            prior.last = now;
          } else if (chunk.name === 'show_view' && typeof chunk.id === 'string' && chunk.id.length > 0
            && chunk.id.length <= 256 && cards.byIndex.size < 32) {
            const record = { id: chunk.id, first: now, last: now, request: Math.round(started - meter.started),
              reasoning: cards.reasoningFirst === undefined ? undefined : cards.reasoningLast - cards.reasoningFirst };
            cards.byIndex.set(chunk.index, record);
            cards.byId.set(chunk.id, cards.byId.has(chunk.id) ? null : record);
          }
        }
      }
      if (chunk.type === 'finish') {
        terminalFrames++;
        accepted = terminalFrames === 1 && ['stop', 'tool-calls', 'max-tokens'].includes(chunk.reason?.kind);
        truncated ||= chunk.reason?.kind === 'max-tokens';
        aborted = chunk.reason?.kind === 'aborted';
      }
      if (chunk.type === 'usage') {
        const reported = reportedUsage(chunk.usage);
        usage = Object.fromEntries(USAGE_FIELDS.map((field) => {
          const value = reported?.[field];
          return [field, Number.isSafeInteger(value) && value >= 0 ? value : null];
        }));
      }
      yield chunk;
    }
    drained = true;
    const stillOwned = matchesContextPosition(meter, position)
      && (meter ? ownsContextMeter(session, meter) : metersBySession.get(session) === undefined);
    if (cards && accepted && !truncated && stillOwned && !request.signal?.aborted && meter.lastPosition === position) {
      for (const [id, entry] of cards.byId) {
        if (!entry || entry.ambiguous) cards.byId.delete(id);
      }
      meter.cardStreams = { step: cards.step, byId: cards.byId };
    }
    edit?.settle(accepted && !truncated && stillOwned && !request.signal?.aborted);
  } finally {
    edit?.settle(false);
    const elapsedMs = performance.now() - started;
    if (count && matchesContextPosition(meter, position) && ownsContextMeter(session, meter)) {
      meter.modelElapsedMs += elapsedMs;
      meter.lastObservedPromptTokens = observedPromptTokens(usage);
      meter.lastCacheReadTokens = usage?.cacheReadTokens ?? null;
      meter.lastAdvertisedContextWindow = contextWindow;
      meter.lastFirstOutputMs = firstOutputMs;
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
      const cost = estimateRequestCost(meter.rates, request, usage, route);
      if (cost) {
        const total = (meter.cost.get(cost.currency) ?? 0) + cost.amount;
        if (Number.isFinite(total)) {
          meter.pricedAttempts++;
          meter.cost.set(cost.currency, total);
        }
      }
    }
    const state = editsBySession.get(session);
    if (state?.generation === session.surface.contentGeneration && metersBySession.get(session) === meter
      && matchesContextPosition(meter, position)) {
      state.lastRequest = { elapsedMs: Math.round(elapsedMs), firstOutputMs, usage };
    }
  }
}

export function dispatchContextRequest(session, request, send, position) {
  // Check on actual dispatch, including the delayed generator and meter-off paths.
  const stream = (input) => send(projectLearningMemory(input));
  const meter = metersBySession.get(session);
  if (!matchesContextPosition(meter, position)) return stream(request);
  if (meter?.mode === 'meter') {
    return request.signal && eligibleTurns.get(session) === request.signal
      ? streamContextRequest(session, request, stream, position, meter) : stream(request);
  }
  const state = request.signal && eligibleTurns.get(session) === request.signal
    ? stateFor(session) : editsBySession.get(session);
  if (!state || state.generation !== session.surface.contentGeneration) {
    return stream(request);
  }
  if (request.signal && eligibleTurns.get(session) !== request.signal) {
    if (state.pending && (!state.pending.signal || state.pending.signal.aborted)) {
      state.pending = undefined;
      state.revision++;
    }
    return stream(request);
  }
  return streamContextRequest(session, request, stream, position, meter);
}
