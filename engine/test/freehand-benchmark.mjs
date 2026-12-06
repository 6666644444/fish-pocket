// Run with node --expose-gc test/freehand-benchmark.mjs. This is a local
// projection/serialization measurement, not a provider or iPhone benchmark.
import assert from 'node:assert/strict';
import { createAssistantMessage, createToolResultMessage, createUserMessage } from '@deepseek-ai/dsh-llm';
import { admitContextTurn, contextCandidates, dispatchContextRequest, stageContextEdit } from '../runtime/freehand-context.mjs';

const text = (text) => ({ type: 'text', text });
const messages = [];
const route = { provider: 'bench', model: 'bench' };
const selected = [];
const pairCount = Number(process.argv[2] ?? 120);
assert.ok(Number.isSafeInteger(pairCount) && pairCount >= 16 && pairCount <= 800, 'Choose 16–800 tool pairs.');
for (let i = 0; i < pairCount; i++) {
  const callId = `bench_${i}`;
  messages.push(createAssistantMessage({ source: route,
    content: [{ type: 'tool-call', id: callId, name: 'read', arguments: '{}' }] }));
  const marker = `evidence-${i}-keep`;
  const body = `${'front '.repeat(6000)}\n${marker}\n${'tail '.repeat(6000)}`;
  const result = createToolResultMessage({ callId, isError: false, content: [text(body)] });
  if (i >= pairCount - 16) selected.push({ id: result.id, marker });
  messages.push(result);
}
for (let i = 0; i < 13; i++) messages.push(createUserMessage({ source: { kind: 'user' }, content: [text(`Request ${i}`)] }));
const session = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
const controlSession = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
const signal = new AbortController().signal;
const request = Object.freeze({ ...route, signal, messages: Object.freeze(messages) });
const send = async (edited, capture) => {
  const provider = async function* (input) { capture(input); yield { type: 'finish', reason: { kind: 'stop' } }; };
  const stream = dispatchContextRequest(edited ? session : controlSession, request, provider, { turn: 1, step: 1 });
  for await (const _ of stream) { /* Drain. */ }
};
admitContextTurn(session, signal, 1);
admitContextTurn(controlSession, signal, 1, 'meter');
await send(false, (input) => assert.equal(input, request));
for (const { id, marker } of selected) {
  const { revision } = contextCandidates(session);
  assert.ok(stageContextEdit(session, { action: 'retain_excerpt', revision, ids: [id], excerpt: marker }, signal).staged);
  await send(true, () => {});
}
const expected = new Map(selected.map(({ id, marker }) => [id, marker]));
await send(true, (input) => {
  assert.equal(input.messages.length, messages.length);
  input.messages.forEach((message, index) => {
    assert.equal(message.id, messages[index].id);
    if (expected.has(message.id)) assert.ok(message.content[0].text.includes(expected.get(message.id)));
    else assert.equal(message, messages[index]);
  });
});

const samples = { baseline: [], projected: [] };
for (let trial = 0; trial < 12; trial++) {
  for (const edited of trial % 2 ? [true, false] : [false, true]) {
    globalThis.gc?.();
    const started = performance.now();
    let bytes;
    let transientHeapDelta;
    const beforeHeap = process.memoryUsage().heapUsed;
    await send(edited, (input) => {
      const encoded = JSON.stringify(input);
      bytes = Buffer.byteLength(encoded);
      transientHeapDelta = process.memoryUsage().heapUsed - beforeHeap;
    });
    samples[edited ? 'projected' : 'baseline'].push({ bytes, elapsedMs: performance.now() - started, transientHeapDelta });
  }
}
const median = (values) => {
  const ascending = values.slice().sort((a, b) => a - b);
  return (ascending[5] + ascending[6]) / 2;
};
const summarize = (rows) => {
  assert.ok(rows.every(({ bytes }) => bytes === rows[0].bytes));
  return { samples: rows.length, bytes: rows[0].bytes, medianMs: median(rows.map(({ elapsedMs }) => elapsedMs)),
    medianHeapDeltaDuringEncoding: median(rows.map(({ transientHeapDelta }) => transientHeapDelta)) };
};
assert.ok(samples.projected[0].bytes < samples.baseline[0].bytes);
console.log(JSON.stringify({ platform: process.platform, node: process.version, toolPairs: pairCount,
  control: 'meter-only, through the same dispatch entry', baseline: summarize(samples.baseline),
  projected: summarize(samples.projected), preservedEvidence: selected.length }, null, 2));
