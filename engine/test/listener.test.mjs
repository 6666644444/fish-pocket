import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import { createServer } from 'node:http';
import { watchListener } from '../plugins/ios-host/listener.mjs';

const check = { type: 'dsh-ios/check-listener' };

test('a refused loopback port is restored on the same server, and a healthy listener is left alone', { timeout: 5000 }, async (t) => {
  const parent = new EventEmitter();
  const server = createServer((req, res) => res.end('same worker'));
  const host = '127.0.0.1';
  server.listen(0, host);
  await once(server, 'listening');
  const { port } = server.address();
  const dispose = watchListener(parent, { host, port, server });
  t.after(() => {
    dispose();
    server.close();
    server.closeAllConnections();
  });

  // A late check and a second one in flight do not cycle a working listener.
  let connections = 0;
  server.on('connection', () => connections++);
  const accepted = once(server, 'connection');
  parent.emit('message', check);
  parent.emit('message', check);
  const [socket] = await accepted;
  await once(socket, 'close');
  assert.equal(connections, 1);
  assert.ok(server.listening);

  // Destroy only the listener, leaving its handlers and the worker alive.
  server.close();
  await once(server, 'close');
  const restored = once(server, 'listening');
  parent.emit('message', check);
  await restored;
  assert.equal(server.address().port, port);
  const response = await fetch(`http://${host}:${port}/`);
  assert.equal(await response.text(), 'same worker');

  dispose();
  assert.equal(parent.listenerCount('message'), 0);
});

test('non-local, stale, invalid and disposed listener probes never rebind', async () => {
  const parent = new EventEmitter();
  const host = '127.0.0.1';
  const socket = createServer();
  socket.listen(0, host);
  await once(socket, 'listening');
  const { port } = socket.address();
  socket.close();
  await once(socket, 'close');
  let calls = 0;
  const server = { listen() { calls++; } };
  const web = { host, port, server };
  const dispose = watchListener(parent, web);
  parent.emit('message', { ...check, port: port + 1 });
  web.host = '0.0.0.0';
  parent.emit('message', check);
  web.host = host;
  web.port = -1;
  parent.emit('message', check);
  web.port = port;
  parent.emit('message', check);
  web.server = {};
  await new Promise(resolve => setTimeout(resolve, 60));
  web.server = server;
  parent.emit('message', check);
  dispose();
  parent.emit('message', check);
  await new Promise(resolve => setTimeout(resolve, 60));
  assert.equal(calls, 0);
  assert.equal(parent.listenerCount('message'), 0);
});
