// Synthetic paired model trial through the deployed projection and pinned adapter.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
import { installModuleRedirects } from '../../engine/runtime/module-redirects.mjs';
import { preparedFreehandRoute } from '../../engine/runtime/freehand-route.mjs';
import { admitContextTurn, contextCandidates, dispatchContextRequest, stageContextEdit } from '../../engine/runtime/freehand-context.mjs';

const endpoint = new URL(process.env.FIREFLY_EVAL_API ?? 'http://127.0.0.1:19145/v1');
assert.equal(endpoint.origin, `http://127.0.0.1:${endpoint.port}`);
assert.equal(endpoint.pathname, '/v1');
installModuleRedirects();
const requireEngine = createRequire(new URL('../../engine/package.json', import.meta.url));
const load = (name) => import(pathToFileURL(requireEngine.resolve(`@deepseek-ai/dsh-${name}`)).href);
const { createUserMessage, createAssistantMessage, createToolResultMessage } = await load('llm');
const { apply } = await load('llm-pi-ai');
const provider = 'firefly-local-freehand-probe', model = 'qwen';
let adapter;
apply({ inject() {}, on() {}, get() {}, fiber: {}, logger: { warn() {}, debug() {} },
  waterfall: (_event, _request, headers) => headers,
  llm: { registerConfigurableProviders() {}, registerModelDiscovery() {}, registerAdapter(_routes, value) { adapter = value; } },
}, { providers: { get: () => ({ [provider]: { api: 'openai-completions', baseURL: endpoint.href,
  apiKeyEnv: 'FIREFLY_EVAL_LOOPBACK', models: [{ id: model, contextWindow: 8192 }] } }) } });
process.env.FIREFLY_EVAL_LOOPBACK = 'synthetic-fixture';

const text = text => ({ type: 'text', text });
const ask = textValue => createUserMessage({ source: { kind: 'user' }, content: [text(textValue)] });
const excerpt = 'VERIFIED: drawer=amber; count=17. VERIFIED: crate=cedar; count=28.';
const noise = Array.from({ length: 40 }, (_, i) => `ARCHIVED row ${i}: drawer=blue; count=${i + 70}; historical crate=pine.`).join('\n');
const result = createToolResultMessage({ callId: 'call_inventory', isError: false,
  content: [text(`${noise}\n${excerpt}\n${noise}`)] });
const messages = [ask('Read the inventory notes.'), createAssistantMessage({ source: { provider, model },
  content: [{ type: 'tool-call', id: result.toolCallId, name: 'read_inventory', arguments: '{}' }] }), result,
  ...Array.from({ length: 12 }, (_, i) => ask(`Historical marker ${i}.`)),
  ask('Use the VERIFIED rows only. Return one JSON object with the drawer, the crate, and their combined count as total.')];
const signal = AbortSignal.timeout(270_000);
const prepared = await adapter.prepareCall(provider, model, signal);
const route = preparedFreehandRoute(prepared);
assert.ok(route);
const request = { provider, model, messages, signal, tools: [], maxTokens: 128, temperature: 0.2 };
const session = { surface: { contentGeneration: 0 }, deriveMessages: () => messages };
admitContextTurn(session, signal, 1);
for (const arm of ['control', 'projected']) {
  if (arm === 'projected') {
    const edit = stageContextEdit(session, { action: 'retain_excerpt', revision: contextCandidates(session).revision,
      ids: [result.id], excerpt }, signal);
    assert.ok(edit.staged, edit.reason);
  }
  let payload;
  const events = [];
  for await (const event of dispatchContextRequest(session, request, (input) => {
    payload = input.messages;
    assert.equal(payload.find(row => row.id === result.id).toolCallId, result.toolCallId);
    for (let i = 0; i < messages.length; i++) if (messages[i] !== result) assert.equal(payload[i], messages[i]);
    return prepared.stream(input);
  }, { route })) {
    if (['usage', 'finish', 'block-end'].includes(event.type)) events.push(event);
  }
  assert.equal(payload.length, messages.length);
  const projected = payload.find(row => row.id === result.id).content[0].text;
  assert.ok(projected.includes(excerpt));
  assert.equal(projected === result.content[0].text, arm === 'control');
  console.log(JSON.stringify({ arm, fixture: 'verified inventory counts', projectedBytes: Buffer.byteLength(projected), events }));
}
