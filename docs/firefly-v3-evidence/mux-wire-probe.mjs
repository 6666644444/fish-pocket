// Run with Node 24.20.0 after installing engine/package-lock.json dependencies.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire, registerHooks, stripTypeScriptTypes } from 'node:module';
import { pathToFileURL } from 'node:url';

const requireEngine = createRequire(new URL('../../engine/package.json', import.meta.url));
const gateway = '@deepseek-ai/dsh-api-gateway';
assert.equal(requireEngine(`${gateway}/package.json`).version, '0.2.2-rc.5');
const files = new Set(['stream-server', 'stream-protocol'].map((name) =>
  pathToFileURL(requireEngine.resolve(`${gateway}/src/${name}.ts`)).href));
const hook = registerHooks({
  load(url, context, nextLoad) {
    if (!files.has(url)) return nextLoad(url, context);
    return {
      shortCircuit: true, format: 'module',
      source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8'), { mode: 'transform' }),
    };
  },
});
const { RemoteStreamMuxServer } = await import(pathToFileURL(requireEngine.resolve(`${gateway}/src/stream-server.ts`)).href);
hook.deregister();

const opened = new Map();
const mux = new RemoteStreamMuxServer(async (endpoint, _payload, uplink, _peer, control) => {
  opened.set(endpoint, control);
  return (async function* () {
    yield 'ready';
    for await (const value of uplink) yield value;
  }());
}, (error) => ({ code: 'probe-error', message: String(error) }), {
  heartbeatIntervalMs: 10_000, streamInboxBytes: 8192, compression: false,
});
const server = createServer();
const peer = { ctx: { effect: (init) => init() } };
server.on('upgrade', (request, socket, head) => mux.handleUpgrade(request, socket, head, peer));
server.listen(0, '127.0.0.1');
await once(server, 'listening');

try {
  const ws = new WebSocket(`ws://127.0.0.1:${server.address().port}/api/remote.mux`);
  await once(ws, 'open', { signal: AbortSignal.timeout(3000) });
  const follow = 'df356886-6cb1-4d1d-ad98-fb707365039a';
  const term = 'd3da0e39-8024-4ff7-89c4-c8bf943a5b3f';
  const send = (frame) => ws.send(JSON.stringify(frame));
  const open = (endpoint, streamId) => send({ type: 'open', endpoint, streamId, payload: { args: {} } });
  const read = async () => {
    const [event] = await once(ws, 'message', { signal: AbortSignal.timeout(3000) });
    return JSON.parse(event.data);
  };
  let item = read();
  open('session/follow', follow);
  assert.deepEqual(await item, { type: 'item', streamId: follow, value: 'ready' });
  item = read();
  open('terminal/attach', term);
  assert.deepEqual(await item, { type: 'item', streamId: term, value: 'ready' });

  // The echoed item also proves the server consumed the preceding cancels.
  item = read();
  send({ type: 'cancel', streamId: follow });
  send({ type: 'cancel', streamId: follow });
  send({ type: 'item', streamId: term, value: 'still writable' });
  assert.deepEqual(await item, { type: 'item', streamId: term, value: 'still writable' });
  assert.equal(opened.get('session/follow').signal.aborted, true);
  assert.equal(opened.get('terminal/attach').signal.aborted, false);
  console.log('Pinned mux: duplicate follower cancel did not close or interrupt sibling duplex stream');
} finally {
  await mux.close();
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
}
