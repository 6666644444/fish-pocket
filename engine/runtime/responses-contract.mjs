// Per-stream checks for the pinned pi-ai Responses adapter. Do not store raw
// events, arguments or message text, alter requests, or synthesize tool calls.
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
  throw new Error('OpenAI Responses：工具调用标识缺失、重复或冲突，本次响应的工具未执行。');
}

function sameCall(previous, item) {
  return previous.type === item.type && previous.name === item.name && previous.call_id === item.call_id
    && (!previous.id || !item.id || previous.id === item.id);
}

export function createResponsesContract() {
  const slots = new Map(), calls = new Map(), items = new Set(), phases = new Map();
  let usage;

  function rememberPhase(item) {
    if (item?.type === 'message' && validId(item.id)
        && (item.phase === 'commentary' || item.phase === 'final_answer')) phases.set(item.id, item.phase);
  }

  function observe(event) {
    const { type, item, output_index: index } = event;
    if (typeof type !== 'string') return;
    if (type === 'response.output_item.added' || type === 'response.output_item.done') {
      rememberPhase(item);
      const prior = slots.get(index);
      const done = type === 'response.output_item.done';
      if (prior) {
        if (!done || prior.done || !sameCall(prior, item)) rejectCall();
        prior.done = true;
      } else if (isCall(item)) {
        if (count(index) === null || !validId(item.call_id) || !validId(item.name)
            || calls.has(item.call_id) || (item.id && items.has(item.id))) rejectCall();
        const call = { type: item.type, id: item.id, name: item.name, call_id: item.call_id, done };
        slots.set(index, call);
        calls.set(call.call_id, call);
        if (call.id) items.add(call.id);
      }
    } else if (type.startsWith('response.function_call_arguments.') || type.startsWith('response.custom_tool_call_input.')) {
      const call = slots.get(index);
      if (call && (call.done || (event.item_id && call.id && event.item_id !== call.id))) rejectCall();
    } else if (type === 'response.completed' || type === 'response.incomplete') {
      usage = counters(event.response?.usage);
      const output = event.response?.output;
      if (!Array.isArray(output)) return;
      const final = new Set();
      for (const terminal of output) {
        rememberPhase(terminal);
        if (!isCall(terminal) || type !== 'response.completed') continue;
        const call = calls.get(terminal.call_id);
        if (!call?.done || !sameCall(call, terminal) || final.has(terminal.call_id)) rejectCall();
        final.add(terminal.call_id);
      }
      if (type === 'response.completed' && final.size !== calls.size) rejectCall();
    }
  }

  function phaseOf(block) {
    if (block.type !== 'text' || !block.textSignature?.startsWith('{')) return block;
    let signature;
    try { signature = JSON.parse(block.textSignature); } catch { return block; }
    // Only fill a missing field for the exact message id. Do not replace a
    // phase already present in a completed item's durable text signature.
    if (signature?.v !== 1 || signature.phase != null || !phases.has(signature.id)) return block;
    return { ...block, textSignature: JSON.stringify({ ...signature, phase: phases.get(signature.id) }) };
  }

  function project(chunk) {
    if (chunk.type === 'usage') observedUsage.set(chunk.usage, usage ?? counters());
    if (chunk.type !== 'finish' || !phases.size || !chunk.replayState?.blocks) return chunk;
    const replay = chunk.replayState;
    return { ...chunk, replayState: { ...replay, blocks: replay.blocks.map(phaseOf) } };
  }

  return { observe, project };
}
