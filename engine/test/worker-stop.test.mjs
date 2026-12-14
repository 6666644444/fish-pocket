import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Worker } from 'node:worker_threads';
import { STOP_MESSAGE, answerStop, stopWorker } from '../runtime/worker-stop.mjs';

const module = new URL('../runtime/worker-stop.mjs', import.meta.url).href;

/// A worker standing in for the engine: like DSH, on SIGTERM it takes a moment to write out
/// what it holds, then exits. `handles: false` leaves SIGTERM unanswered.
async function engine(t, { handles = true } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-worker-stop-'));
  const file = path.join(dir, 'session.jsonl');
  let worker;
  t.after(async () => {
    await worker?.terminate();
    fs.rmSync(dir, { recursive: true, force: true });
  });
  worker = new Worker(`
    const { parentPort, workerData } = require('node:worker_threads');
    const fs = require('node:fs');
    (async () => {
      const { answerStop } = await import(workerData.module);
      if (workerData.handles) {
        process.on('SIGTERM', async () => {
          await new Promise((resolve) => setTimeout(resolve, 100));
          fs.writeFileSync(workerData.file, 'held\\n');
          process.exit(0);
        });
      }
      answerStop(parentPort);
      parentPort.postMessage('ready');
    })();
  `, { eval: true, workerData: { module, file, handles } });
  const beforeReady = new AbortController();
  const options = { signal: AbortSignal.any([beforeReady.signal, AbortSignal.timeout(5000)]) };
  try {
    await Promise.race([
      once(worker, 'message', options).then(([message]) => assert.equal(message, 'ready')),
      once(worker, 'exit', options).then(([code]) => { throw new Error(`Test engine exited before ready: ${code}`); }),
    ]);
  } catch (error) {
    await worker.terminate();
    throw error;
  } finally {
    beforeReady.abort();
  }
  return { worker, file };
}

test('asked to stop, the engine writes out what it holds before it exits', { timeout: 12000 }, async (t) => {
  const { worker, file } = await engine(t);
  const { outcome, ms } = await stopWorker(worker, { grace: 5000 });
  assert.equal(outcome, 'stopped');
  assert.ok(ms >= 100, `stopped after ${ms} ms, before it had written`);
  assert.equal(fs.readFileSync(file, 'utf8'), 'held\n');
  await worker.terminate();
});

test('cut off with terminate() alone, as restarting used to, it writes nothing', { timeout: 12000 }, async (t) => {
  const { worker, file } = await engine(t);
  await worker.terminate();
  assert.equal(fs.existsSync(file), false);
});

test('an engine that does not stop in time is late, and is then cut off', { timeout: 12000 }, async (t) => {
  const { worker, file } = await engine(t, { handles: false });
  const { outcome, ms } = await stopWorker(worker, { grace: 150 });
  assert.equal(outcome, 'late');
  assert.ok(ms >= 150 && ms < 2000, `late after ${ms} ms`);
  await worker.terminate();
  assert.equal(worker.threadId, -1);
  assert.equal(fs.existsSync(file), false);
});

test('a worker that has exited already is stopped at once', { timeout: 12000 }, async (t) => {
  const worker = new Worker('process.exit(3)', { eval: true });
  t.after(() => worker.terminate());
  await once(worker, 'exit');
  const started = Date.now();
  assert.equal((await stopWorker(worker, { grace: 5000 })).outcome, 'stopped');
  assert.ok(Date.now() - started < 1000);
});

test('only the stop message is raised as SIGTERM', () => {
  const port = new EventEmitter();
  const target = new EventEmitter();
  let terms = 0;
  target.on('SIGTERM', () => { terms += 1; });
  answerStop(port, target);
  port.emit('message', { type: 'dsh-ios/restart' });
  port.emit('message', 'ready');
  port.emit('message', null);
  assert.equal(terms, 0);
  port.emit('message', { type: STOP_MESSAGE });
  assert.equal(terms, 1);
});

test('no port, as on a desktop run outside a worker: nothing to answer', () => {
  assert.doesNotThrow(() => answerStop(null));
});

test('an early timeout callback does not cut into the worker grace period', async (t) => {
  let monotonic = 10;
  t.mock.method(performance, 'now', () => monotonic);
  const pending = [];
  t.mock.method(globalThis, 'setTimeout', (callback, delay) => {
    const timer = { callback, delay };
    pending.push(timer);
    return timer;
  });
  t.mock.method(globalThis, 'clearTimeout', () => {});
  const worker = new EventEmitter();
  worker.threadId = 1;
  worker.postMessage = (message) => assert.equal(message.type, STOP_MESSAGE);

  const result = stopWorker(worker, { grace: 150 });
  assert.equal(pending.length, 1);
  assert.equal(pending[0].delay, 150);
  monotonic = 159.25;
  pending.shift().callback();
  assert.equal(pending.length, 1, 'an early callback must rearm the deadline, not resolve late');
  assert.equal(pending[0].delay, 1);
  monotonic = 160;
  pending.shift().callback();
  assert.deepEqual(await result, { outcome: 'late', ms: 150 });
  assert.equal(worker.listenerCount('exit'), 0);
});

test('elapsed stop time is monotonic even when the wall clock changes', async (t) => {
  let monotonic = 50;
  let wall = 10_000;
  t.mock.method(performance, 'now', () => monotonic);
  t.mock.method(Date, 'now', () => wall);
  const worker = new EventEmitter();
  worker.threadId = 1;
  worker.postMessage = () => {};

  const result = stopWorker(worker, { grace: 5000 });
  wall -= 3600;
  monotonic += 17;
  worker.emit('exit', 0);
  assert.deepEqual(await result, { outcome: 'stopped', ms: 17 });
  assert.equal(worker.listenerCount('exit'), 0);
});
