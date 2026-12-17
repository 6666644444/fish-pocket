// Per-stream checks for the pinned pi-ai Responses adapter. Never log raw
// events, arguments or message text, alter requests, or synthesize tool calls.
import { createHash } from 'node:crypto';

const observedUsage = new WeakMap();

// The engine requires concrete usage counters even when the provider omitted
// them. Keep a separate, ephemeral provenance view for Firefly's own meter.
export function reportedUsage(usage) {
  return observedUsage.get(usage) ?? usage;
}

const count = value => Number.isSafeInteger(value) && value >= 0 ? value : null;

function counters(raw) {
  const input = count(raw?.input_tokens);
  const read = count(raw?.input_tokens_details?.cached_tokens);
  const write = count(raw?.input_tokens_details?.cache_write_tokens);
  const cached = (read ?? 0) + (write ?? 0);
  return {
    inputTokens: input !== null && input >= cached ? input - cached : null,
    cacheReadTokens: read,
    cacheWriteTokens: write,
    outputTokens: count(raw?.output_tokens),
    reasoningTokens: count(raw?.output_tokens_details?.reasoning_tokens),
    totalTokens: count(raw?.total_tokens),
  };
}

const isCall = item => item?.type === 'function_call' || item?.type === 'custom_tool_call';
const validId = value => typeof value === 'string' && value.trim().length > 0;

function rejectCall() {
  throw new Error('OpenAI Responses：工具调用标识或参数缺失、重复或冲突，本次响应的工具未执行。');
}

// Some relays repeat completed arguments with different spacing/key order.
// Compare only final representations; never keep the raw payload in a record.
function verifyArguments(call, item) {
  let text = item.type === 'function_call' ? item.arguments : item.input;
  // A done item without arguments makes pi-ai use the deltas, which can
  // disagree with the terminal. Never authorize such a call on completion.
  if (text === undefined) { call.missingArguments = true; return; }
  if (typeof text !== 'string') rejectCall();
  if (item.type === 'function_call') {
    try {
      const parsed = JSON.parse(text);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) call.invalidJson = true;
      text = JSON.stringify(parsed, (_key, value) => {
        if (typeof value === 'number' && !Number.isFinite(value)) call.invalidJson = true;
        if (!value || typeof value !== 'object' || Array.isArray(value)) return value;
        return Object.fromEntries(Object.keys(value).sort().map(key => [key, value[key]]));
      });
    } catch {
      // The SDK echoes malformed arguments in its error. Defer a redacted
      // rejection to the terminal so a real token-limit stop can still resume.
      call.invalidJson = true;
    }
  }
  const digest = createHash('sha256').update(text).digest('hex');
  if (call.digest && call.digest !== digest) rejectCall();
  call.digest = digest;
}

export function createResponsesContract() {
  const slots = new Map(), calls = new Map(), items = new Map(), phases = new Map();
  const nonToolSlots = new Set();
  let usage, responseId;
  let terminated = false;
  let unfinishedTool = false;

  // item.id is optional on some added frames. Bind it as soon as a delta,
  // done frame or terminal item supplies it, and never let it change owners.
  function bindItem(index, id) {
    if (id == null) return;
    if (!validId(id) || (items.has(id) && items.get(id) !== index)) rejectCall();
    items.set(id, index);
    const call = slots.get(index);
    if (!call) return;
    // pi-ai joins call_id and item.id with a vertical bar for replay.
    if (id.includes('|') || (call.id && call.id !== id)) rejectCall();
    call.id = id;
  }

  function rememberMessage(item) {
    if (isCall(item) || !validId(item?.id)) return;
    bindItem(-1, item.id); // non-tool items cannot supply a tool's identity
    if (item.type === 'message' && (item.phase === 'commentary' || item.phase === 'final_answer')) {
      phases.set(item.id, item.phase);
    }
  }

  function bindNamespace(call, value) {
    if (value === undefined) return;
    if (!validId(value) || (call.namespace !== undefined && call.namespace !== value)) rejectCall();
    call.namespace = value;
  }

  function verifyCall(call, item) {
    if (call.type !== item?.type || call.name !== item.name || call.call_id !== item.call_id) rejectCall();
    // Defer until the response terminal so a real length stop remains resumable.
    bindItem(call.index, item.id);
    bindNamespace(call, item.namespace);
    verifyArguments(call, item);
    if (call.missingArguments || call.invalidJson || (item.status != null && item.status !== 'completed')) unfinishedTool = true;
  }

  function observe(event) {
    const { type, item, output_index: index } = event;
    if (typeof type !== 'string') return;
    if (terminated && type.startsWith('response.')) rejectCall();
    for (const id of [event.response_id, event.response?.id]) {
      if (id == null) continue;
      if (!validId(id) || (responseId != null && id !== responseId)) rejectCall();
      responseId = id;
    }
    if (type === 'response.output_item.added' || type === 'response.output_item.done') {
      if (!isCall(item)) {
        if (slots.has(index)) rejectCall();
        if (count(index) !== null) nonToolSlots.add(index);
      } else if (nonToolSlots.has(index)) rejectCall();
      rememberMessage(item);
      const done = type === 'response.output_item.done';
      let call = slots.get(index);
      if (call?.call_id) {
        if (!done || call.done) rejectCall();
      } else {
        // A sparse stream can supply final arguments before the first item.
        if (call && (call.type !== item?.type || (call.name != null && call.name !== item.name))) rejectCall();
        if (!isCall(item)) return;
        if (count(index) === null || !validId(item.call_id) || item.call_id.includes('|') ||
            !validId(item.name) || calls.has(item.call_id)) rejectCall();
        call ??= { index, type: item.type };
        call.name = item.name;
        call.call_id = item.call_id;
        slots.set(index, call);
        calls.set(call.call_id, call);
      }
      if (done) {
        verifyCall(call, item);
        call.done = true;
      } else {
        bindItem(index, item.id);
        bindNamespace(call, item.namespace);
      }
    } else if (type.startsWith('response.function_call_arguments.') || type.startsWith('response.custom_tool_call_input.')) {
      const kind = type.startsWith('response.function_call_arguments.') ? 'function_call' : 'custom_tool_call';
      if (nonToolSlots.has(index) || count(index) === null) rejectCall();
      let call = slots.get(index);
      if (!call) {
        call = { index, type: kind };
        slots.set(index, call);
      }
      if (call.done || call.argumentsDone || call.type !== kind) rejectCall();
      bindItem(index, event.item_id);
      // Only compare complete representations. Partial deltas can be revised.
      if (type.endsWith('.done')) {
        if (event.name != null) {
          if (call.name != null && call.name !== event.name) rejectCall();
          call.name = event.name;
        }
        verifyArguments(call, { type: kind, arguments: event.arguments, input: event.input });
        call.argumentsDone = true;
      }
    } else if (type === 'response.completed' || type === 'response.incomplete') {
      // The adapter maps the response status (not the event name) to a
      // stop reason. A mismatched incomplete event can otherwise run tools.
      if (type === 'response.incomplete' ? event.response?.status !== 'incomplete'
        : event.response?.status != null && event.response.status !== 'completed') rejectCall();
      terminated = true;
      usage = counters(event.response?.usage);
      const output = event.response?.output;
      if (type === 'response.completed' && (unfinishedTool || slots.size !== calls.size ||
          (calls.size && (!Array.isArray(output) || event.response.error != null ||
            event.response.incomplete_details != null)))) rejectCall();
      if (!Array.isArray(output)) return;
      const final = new Set();
      for (const [position, terminal] of output.entries()) {
        rememberMessage(terminal);
        if (!isCall(terminal) || type !== 'response.completed') continue;
        const call = calls.get(terminal.call_id);
        if (!call?.done || call.index !== position || final.has(terminal.call_id)) rejectCall();
        verifyCall(call, terminal);
        final.add(terminal.call_id);
      }
      if (type === 'response.completed' && (unfinishedTool || final.size !== calls.size)) rejectCall();
    }
  }

  // SDK content indices reflect the order in which blocks start, not the
  // provider's output_index. Join the two by the verified call_id only.
  const contentCalls = new Map();
  const pendingEnds = [];

  function replayBlock(block, index) {
    if (block.type === 'tool-call') {
      const namespace = contentCalls.get(index)?.namespace;
      return namespace === undefined || namespace === block.namespace ? block : { ...block, namespace };
    }
    if (block.type !== 'text' || !block.textSignature?.startsWith('{')) return block;
    let signature;
    try { signature = JSON.parse(block.textSignature); } catch { return block; }
    // Only fill a missing field for the exact message id. Do not replace a
    // phase already present in a completed item's durable text signature.
    if (signature?.v !== 1 || signature.phase != null || !phases.has(signature.id)) return block;
    return { ...block, textSignature: JSON.stringify({ ...signature, phase: phases.get(signature.id) }) };
  }

  function toolIdentity(call) {
    return call.id ? call.call_id + '|' + call.id : call.call_id;
  }

  function toolEnd(chunk, call) {
    const id = toolIdentity(call);
    return chunk.block.id === id ? chunk : { ...chunk, block: { ...chunk.block, id } };
  }

  function* project(chunk) {
    const end = chunk.type === 'block-end' && chunk.block.type === 'tool-call';
    if (end || chunk.type === 'tool-call-delta') {
      // pi-ai freezes "call_id|undefined" if the first item omits its id.
      const block = end ? chunk.block : chunk;
      const call = calls.get(block.id.split('|', 1)[0]);
      if (!call || (block.name !== undefined && block.name !== call.name)) rejectCall();
      if (end) {
        contentCalls.set(chunk.index, call);
        // Only an unidentified end must wait for the terminal. Don't delay
        // text, reasoning, argument deltas or ordinary completed tool calls.
        if (!call.id && !terminated) pendingEnds.push(chunk);
        else yield toolEnd(chunk, call);
      } else {
        const id = toolIdentity(call);
        yield chunk.id === id ? chunk : { ...chunk, id };
      }
      return;
    }
    if (chunk.type === 'usage' || chunk.type === 'finish') {
      for (const pending of pendingEnds) yield toolEnd(pending, contentCalls.get(pending.index));
      pendingEnds.length = 0;
    }
    if (chunk.type === 'usage') observedUsage.set(chunk.usage, usage ?? counters());
    if (chunk.type === 'finish' && (phases.size || contentCalls.size) && chunk.replayState?.blocks) {
      const replay = chunk.replayState;
      yield { ...chunk, replayState: { ...replay, blocks: replay.blocks.map(replayBlock) } };
    } else yield chunk;
  }

  return { observe, project };
}
