// Model-selected request projection. DSH retains the original events and tools.
const RECENT_MESSAGES = 12;
const MIN_RESULT_LENGTH = 4096;
const MAX_EDITS = 16;
const KEEP = 512;
const editsBySession = new WeakMap();
const eligibleTurns = new WeakMap();
let dispatchAvailable = false;

export function markContextDispatchAvailable() { dispatchAvailable = true; }
export function hasContextDispatch() { return dispatchAvailable; }

export function admitContextTurn(session, signal) { eligibleTurns.set(session, signal); }
export function forgetContextTurn(session) { eligibleTurns.delete(session); }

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
  editsBySession.set(session, state);
  return state;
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
  return { revision: state.revision, candidates, shortened: [...state.accepted], pending: Boolean(state.pending) };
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
    state.route = undefined;
    state.accepted.clear();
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
    if (!pending) return undefined;
    state.pending = undefined;
    state.revision++;
    return projectContextRequest(session, request);
  }
  return {
    request: Object.freeze({ ...request, messages: Object.freeze(messages) }),
    settle(accepted) {
      if (!pending || state.pending !== pending) return;
      if (accepted && state.generation === session.surface.contentGeneration) {
        state.accepted = pending.ids;
        state.route = { provider: request.provider, model: request.model };
      }
      state.pending = undefined;
      state.revision++;
    },
  };
}

async function* streamContextRequest(session, request, stream) {
  const edit = projectContextRequest(session, request);
  let accepted = false;
  try {
    for await (const chunk of stream(edit?.request ?? request)) {
      if (chunk.type === 'finish') accepted = ['stop', 'tool-calls', 'max-tokens'].includes(chunk.reason?.kind);
      yield chunk;
    }
    edit?.settle(accepted && !request.signal?.aborted);
  } finally {
    edit?.settle(false);
  }
}

export function dispatchContextRequest(session, request, stream) {
  const state = editsBySession.get(session);
  if (!state || state.generation !== session.surface.contentGeneration || (!state.pending && !state.accepted.size)) {
    return stream(request);
  }
  if (request.signal && eligibleTurns.get(session) !== request.signal) {
    if (state.pending) {
      state.pending = undefined;
      state.revision++;
    }
    return stream(request);
  }
  return streamContextRequest(session, request, stream);
}
