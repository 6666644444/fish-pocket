// Shell workers (runtime/shell-pool.mjs): scripts run off this thread, one per
// worker, and the commands that need the engine come back here.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { threadId, Worker } from 'node:worker_threads';
import { defineCommand } from 'just-bash';
import { ShellPool } from '../runtime/shell-pool.mjs';
import { currentActionCaller, withActionCaller } from '../runtime/action-command.mjs';
import { admitContextTurn, contextCandidates, measureContextToolBatch, measureContextToolDispatch } from '../runtime/freehand-context.mjs';

const tmp = fs.realpathSync(os.tmpdir());
const opts = (extra = {}) => ({ cwd: tmp, env: { PATH: '/bin:/usr/bin', HOME: tmp }, replaceEnv: true, ...extra });
// A bash loop: computes without yielding until it ends (about 0.3 s here, seconds on a phone).
const LOOP = 'i=0; while [ $i -lt 30000 ]; do i=$((i+1)); done; echo $i';

/** A pool whose engine commands are these, by name. */
const poolWith = (commands, options) => new ShellPool({ engineCommands: () => new Map(commands.map((c) => [c.name, c])), ...options });

test('a closed pool cannot start scripts submitted during or after shutdown', async () => {
  const pool = new ShellPool();
  await pool.exec(undefined, 'true', opts());
  const closing = pool.close();
  try {
    assert.equal((await pool.exec(undefined, 'echo during', opts())).exitCode, 124);
    await closing;
    assert.equal((await pool.exec(undefined, 'echo after', opts())).exitCode, 124);
    assert.equal(pool.workers.size, 0);
    assert.equal(pool.waiting.length, 0);
  } finally { await closing; }
});

test('queued Bash jobs alternate conversations without reordering their own work', { timeout: 5000 }, async () => {
  const entered = Promise.withResolvers();
  const release = Promise.withResolvers();
  const starts = [];
  const record = defineCommand('record', async ([label]) => {
    starts.push(label);
    if (label === 'hold') {
      entered.resolve();
      await release.promise;
    }
    return { stdout: '', stderr: '', exitCode: 0 };
  });
  const pool = poolWith([record], { max: 1 });
  try {
    const running = pool.exec(undefined, 'record hold', opts());
    await entered.promise;
    const submit = (id, label) => withActionCaller({ agent: { session: { id } } }, () =>
      pool.exec(undefined, `record ${label}`, opts()));
    const jobs = [submit('a', 'a1'), submit('a', 'a2'), submit('a', 'a3'), submit('b', 'b1'), submit('b', 'b2')];
    release.resolve();
    assert.ok((await Promise.all([running, ...jobs])).every(({ exitCode }) => exitCode === 0));
    assert.deepEqual(starts, ['hold', 'a1', 'b1', 'a2', 'b2', 'a3']);
  } finally {
    release.resolve();
    await pool.close();
  }
});

test('worker queue time and cancelled jobs belong to the submitting turn', async () => {
  const entered = Promise.withResolvers();
  const release = Promise.withResolvers();
  const hold = defineCommand('hold', async () => {
    entered.resolve();
    await release.promise;
    return { stdout: '', stderr: '', exitCode: 0 };
  });
  const pool = poolWith([hold], { max: 1 });
  const session = { surface: { contentGeneration: 0 }, deriveMessages: () => [] };
  const signal = new AbortController().signal;
  const cancel = new AbortController();
  try {
    admitContextTurn(session, signal);
    const occupied = pool.exec(undefined, 'hold', opts());
    await entered.promise;
    const submit = (script, jobSignal) => measureContextToolBatch(session, signal, 1, () =>
      measureContextToolDispatch(session, () => withActionCaller({ agent: { session } }, () =>
        pool.exec(undefined, script, opts({ signal: jobSignal })))));
    const next = submit('echo next', signal);
    const cancelled = submit('echo never', cancel.signal);
    assert.equal(pool.waiting.length, 2);
    cancel.abort();
    assert.equal((await cancelled).exitCode, 124);
    await new Promise((resolve) => setTimeout(resolve, 20));
    release.resolve();
    await occupied;
    assert.equal((await next).stdout, 'next\n');
    const { turnMeter } = contextCandidates(session);
    assert.equal(turnMeter.toolDispatches, 2);
    assert.equal(turnMeter.shellJobs, 2);
    assert.equal(turnMeter.shellJobsCancelledInQueue, 1);
    assert.ok(turnMeter.shellQueueElapsedMs >= 15);
  } finally {
    release.resolve();
    await pool.close();
  }
});

test('a computing script holds neither this thread nor another script', async () => {
  const pool = new ShellPool();
  try {
    await pool.exec(undefined, 'true', opts());
    let gap = 0;
    let last = performance.now();
    const tick = setInterval(() => { const now = performance.now(); gap = Math.max(gap, now - last); last = now; }, 5);
    let heavyDone = 0;
    const heavy = pool.exec(undefined, LOOP, opts()).then((r) => { heavyDone = performance.now(); return r; });
    await new Promise((r) => setTimeout(r, 30));
    const light = await pool.exec(undefined, 'echo light', opts());
    const lightDone = performance.now();
    const result = await heavy;
    clearInterval(tick);
    assert.equal(light.stdout, 'light\n');
    assert.equal(result.stdout, '30000\n');
    assert.ok(lightDone < heavyDone, 'the second script finished while the first was still computing');
    assert.ok(gap < 100, `this thread's timers ran on time (longest gap ${Math.round(gap)} ms)`);
  } finally {
    await pool.close();
  }
});

test('stopping a computing script ends its worker; the next script gets a fresh one', { timeout: 5000 }, async () => {
  const pool = new ShellPool({ abortGraceMs: 20 });
  // Use a worker that is demonstrably stuck, rather than timing cancellation
  // against the speed of a Bash loop on the current CI host.
  const worker = new Worker(`
    const { parentPort } = require('node:worker_threads');
    parentPort.once('message', () => {
      parentPort.postMessage('computing');
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0);
    });
  `, { eval: true });
  worker.n = 'blocked-fixture';
  pool.workers.add(worker);
  pool.idle.push(worker);
  worker.on('exit', () => pool.lost(worker));
  try {
    const abort = new AbortController();
    const computing = once(worker, 'message', { signal: AbortSignal.timeout(2000) });
    const running = pool.exec(undefined, LOOP, opts({ signal: abort.signal }));
    assert.deepEqual(await computing, ['computing']);
    const exited = once(worker, 'exit', { signal: AbortSignal.timeout(2000) });
    void exited.catch(() => {});
    const started = performance.now();
    abort.abort();
    const result = await running;
    assert.deepEqual(result, { stdout: '', stderr: 'bash: execution aborted\n', exitCode: 124 });
    assert.ok(performance.now() - started < 250, 'stopped without waiting for the loops');
    await exited;
    assert.equal(pool.workers.size, 0, 'its worker was ended');
    assert.equal((await pool.exec(undefined, 'echo next', opts())).stdout, 'next\n');
  } finally {
    await pool.close();
  }
});

test('a script between commands stops on its own, as on the engine thread', async () => {
  const pool = new ShellPool();
  try {
    await pool.exec(undefined, 'true', opts());
    const abort = new AbortController();
    setTimeout(() => abort.abort(), 50);
    const result = await pool.exec(undefined, 'echo before; sleep 5; echo after', opts({ signal: abort.signal }));
    assert.equal(result.exitCode, 124);
    assert.match(result.stderr, /execution aborted/);
    assert.equal(pool.workers.size, 1, 'the worker is kept');
    const already = new AbortController();
    already.abort();
    assert.equal((await pool.exec(undefined, 'echo never', opts({ signal: already.signal }))).exitCode, 124);
  } finally {
    await pool.close();
  }
});

test('engine commands run on this thread, for the conversation that started the script', async () => {
  const probe = defineCommand('probe', async (args, ctx) => ({
    stdout: `${JSON.stringify({
      owner: currentActionCaller()?.name,
      thread: threadId,
      args,
      cwd: ctx.cwd,
      stdin: ctx.stdin,
      fromEnv: ctx.env.get('GREETING'),
      exported: ctx.exportedEnv?.EXPORTED,
    })}\n`,
    stderr: '',
    exitCode: 0,
  }));
  const pool = poolWith([probe]);
  try {
    const script = 'export EXPORTED=yes; cd /; echo piped | probe one "two words" | cat';
    const run = (name) => withActionCaller({ name }, () => pool.exec(undefined, script, opts({ env: { PATH: '/bin', GREETING: name } })));
    const [a, b] = await Promise.all([run('alice'), run('bob')]);
    for (const [result, name] of [[a, 'alice'], [b, 'bob']]) {
      assert.equal(result.exitCode, 0, result.stderr);
      assert.deepEqual(JSON.parse(result.stdout), {
        owner: name, thread: threadId, args: ['one', 'two words'], cwd: '/', stdin: 'piped\n', fromEnv: name, exported: 'yes',
      });
    }
  } finally {
    await pool.close();
  }
});

test('an engine command that fails reads as it did on the engine thread', async () => {
  const fail = defineCommand('fail', async () => { throw new Error('no conversation'); });
  const pool = poolWith([fail]);
  try {
    const result = await pool.exec(undefined, 'fail; echo $?', opts());
    assert.match(result.stdout + result.stderr, /no conversation/);
  } finally {
    await pool.close();
  }
});

test('engine commands write through the confined filesystem view', async () => {
  const write = defineCommand('write', async (args, ctx) => {
    await ctx.fs.writeFile(path.posix.resolve(ctx.cwd, args[0]), 'written');
    return { stdout: 'ok\n', stderr: '', exitCode: 0 };
  });
  const pool = poolWith([write]);
  const ws = fs.mkdtempSync(path.join(tmp, 'dsh-pool-ws-'));
  const outside = fs.mkdtempSync(path.join(tmp, 'dsh-pool-out-'));
  try {
    assert.equal((await pool.exec([ws], 'write inside.txt', opts({ cwd: ws }))).stdout, 'ok\n');
    assert.equal(fs.readFileSync(path.join(ws, 'inside.txt'), 'utf8'), 'written');
    // Use the shell's path syntax so Windows backslashes are not parsed as escapes.
    const escape = await pool.exec([ws], `write ../${path.basename(outside)}/x.txt`, opts({ cwd: ws }));
    assert.notEqual(escape.exitCode, 0);
    assert.match(escape.stderr, /EROFS/);
    assert.equal(fs.existsSync(path.join(outside, 'x.txt')), false);
  } finally {
    await pool.close();
    fs.rmSync(ws, { recursive: true, force: true });
    fs.rmSync(outside, { recursive: true, force: true });
  }
});

test('stopping a script stops the engine command it is waiting on', async () => {
  let sawAbort = false;
  let started;
  const running = new Promise((resolve) => { started = resolve; });
  const hold = defineCommand('hold', (args, ctx) => new Promise((resolve) => {
    ctx.signal.addEventListener('abort', () => { sawAbort = true; resolve({ stdout: '', stderr: '', exitCode: 130 }); }, { once: true });
    started();
  }));
  const pool = poolWith([hold]);
  try {
    const abort = new AbortController();
    const pending = pool.exec(undefined, 'hold; echo after', opts({ signal: abort.signal }));
    await running;
    abort.abort();
    const result = await pending;
    assert.equal(result.exitCode, 124);
    assert.equal(sawAbort, true);
  } finally {
    await pool.close();
  }
});

test('scripts beyond the limit wait for a free worker', async () => {
  const pool = new ShellPool({ max: 2 });
  try {
    const results = await Promise.all([1, 2, 3, 4, 5].map((n) => pool.exec(undefined, `sleep 0.05; echo ${n}`, opts())));
    assert.deepEqual(results.map((r) => r.stdout), ['1\n', '2\n', '3\n', '4\n', '5\n']);
    assert.ok(pool.workers.size <= 2);
    // One waiting for a worker is stopped without one.
    const blockers = [pool.exec(undefined, 'sleep 0.2', opts()), pool.exec(undefined, 'sleep 0.2', opts())];
    const abort = new AbortController();
    const queued = pool.exec(undefined, 'echo never', opts({ signal: abort.signal }));
    abort.abort();
    assert.equal((await queued).exitCode, 124);
    await Promise.all(blockers);
  } finally {
    await pool.close();
  }
});

test('a worker that dies takes only its own script with it', async () => {
  const pool = new ShellPool();
  try {
    const dying = pool.exec(undefined, 'sleep 5', opts());
    await new Promise((r) => setTimeout(r, 50));
    const [worker] = pool.workers;
    await worker.terminate();
    const result = await dying;
    assert.equal(result.exitCode, 127);
    assert.match(result.stderr, /shell worker stopped/);
    assert.equal((await pool.exec(undefined, 'echo still', opts())).stdout, 'still\n');
  } finally {
    await pool.close();
  }
});

test('three real workers overlap even when idle retirement precedes the final result', { timeout: 15000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const gates = Array.from({ length: 3 }, () => ({
    entered: Promise.withResolvers(), release: Promise.withResolvers(),
  }));
  const hold = defineCommand('hold', async ([index]) => {
    const gate = gates[Number(index)];
    gate.entered.resolve();
    await gate.release.promise;
    return { stdout: index + '\n', stderr: '', exitCode: 0 };
  });
  const pool = poolWith([hold], { max: 3, idleMs: 30 });
  const idleMs = pool.idleMs;
  try {
    const jobs = gates.map((_, index) => pool.exec(undefined, 'hold ' + index, opts()));
    await Promise.all(gates.map(({ entered }) => entered.promise));
    assert.equal(pool.workers.size, 3);
    assert.equal([...pool.workers].filter(({ job }) => Boolean(job)).length, 3);
    assert.equal(pool.idle.length, 0);

    gates[0].release.resolve();
    assert.equal((await jobs[0]).stdout, '0\n');
    const kept = pool.idle[0];
    gates[1].release.resolve();
    assert.equal((await jobs[1]).stdout, '1\n');
    const expired = once(pool.idle[1], 'exit');
    t.mock.timers.tick(idleMs);
    await expired;
    assert.equal(pool.workers.size, 2);
    assert.deepEqual(pool.idle, [kept]);
    assert.equal([...pool.workers].filter(({ job }) => Boolean(job)).length, 1);

    gates[2].release.resolve();
    assert.equal((await jobs[2]).stdout, '2\n');
    const finalExtra = once(pool.idle[1], 'exit');
    t.mock.timers.tick(idleMs);
    await finalExtra;
    assert.equal(pool.workers.size, 1);
    assert.deepEqual(pool.idle, [kept]);
  } finally {
    for (const gate of gates) gate.release.resolve();
    await pool.close();
  }
});

test('retained worker exit promotes an idle worker, and close cancels idle deadlines', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const pool = new ShellPool({ idleMs: 30 });
  const exited = [];
  const worker = (n) => {
    const fixture = { n, unref() {}, terminate() { exited.push(n); pool.lost(fixture); } };
    pool.workers.add(fixture);
    pool.release(fixture);
    return fixture;
  };
  const first = worker(1);
  const promoted = worker(2);
  worker(3);
  first.terminate();
  t.mock.timers.tick(30);
  assert.deepEqual(exited, [1, 3]);
  assert.deepEqual(pool.idle, [promoted]);
  assert.equal(pool.workers.size, 1);
  // Losing the last idle worker does not create a replacement without work.
  promoted.terminate();
  t.mock.timers.tick(30);
  assert.equal(pool.workers.size, 0);
  worker(4);
  worker(5);
  await pool.close();
  t.mock.timers.tick(30);
  assert.equal(pool.workers.size, 0);
  assert.deepEqual(pool.idle, []);
  assert.deepEqual(exited, [1, 3, 2, 4, 5]);
});

test('an idle timer is cancelled on reuse and a fresh lease is used on release', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const entered = Promise.withResolvers();
  const unblock = Promise.withResolvers();
  const hold = defineCommand('hold', async () => {
    entered.resolve();
    await unblock.promise;
    return { stdout: 'reused\n', stderr: '', exitCode: 0 };
  });
  const pool = poolWith([hold], { idleMs: 30, max: 2 });
  try {
    // No real time need elapse for the first two scripts to become idle.
    await Promise.all([1, 2].map(() => pool.exec(undefined, 'true', opts())));
    const [kept, extra] = pool.idle;
    t.mock.timers.tick(29);
    const job = pool.exec(undefined, 'hold', opts());
    await entered.promise;
    assert.ok(extra.job, 'the newest idle Worker was reused');
    t.mock.timers.tick(10);
    assert.equal(pool.workers.size, 2);
    unblock.resolve();
    assert.equal((await job).stdout, 'reused\n');
    t.mock.timers.tick(29);
    assert.equal(pool.workers.size, 2, 'the previous deadline cannot shorten the new lease');
    const expired = once(extra, 'exit');
    t.mock.timers.tick(1);
    await expired;
    assert.deepEqual(pool.idle, [kept]);
    await pool.close();
    t.mock.timers.tick(30);
    assert.equal(pool.workers.size, 0);
    assert.deepEqual(pool.idle, []);
  } finally {
    unblock.resolve();
    await pool.close();
  }
});

test('a worker left with a large heap is ended, not kept; the next script gets a new one', async () => {
  const lines = [];
  // Any worker is over 1 MB: each script ends its worker.
  const pool = new ShellPool({ retireHeapMB: 1, log: (line) => lines.push(line) });
  try {
    const job = pool.exec(undefined, 'echo one', opts());
    const retired = once([...pool.workers][0], 'exit');
    assert.equal((await job).stdout, 'one\n');
    await retired;
    assert.equal(pool.workers.size, 0);
    assert.match(lines.at(-1), /^worker 1 ended \(heap \d+ MB; 0 left, rss \d+ MB\)$/);
    // Waiting scripts still run, each on a new worker.
    const two = new ShellPool({ max: 1, retireHeapMB: 1 });
    try {
      const results = await Promise.all([1, 2, 3].map((n) => two.exec(undefined, `echo ${n}`, opts())));
      assert.deepEqual(results.map((r) => r.stdout), ['1\n', '2\n', '3\n']);
    } finally {
      await two.close();
    }
  } finally {
    await pool.close();
  }
  // Under the limit the worker stays.
  const kept = new ShellPool();
  try {
    await kept.exec(undefined, 'echo one', opts());
    assert.equal(kept.idle.length, 1);
  } finally {
    await kept.close();
  }
});

test('the default engine commands are this world\'s: node runs from a script', async () => {
  const pool = new ShellPool();
  try {
    const result = await pool.exec(undefined, 'node -e "console.log(6*7)" | cat', opts());
    assert.equal(result.stdout, '42\n', result.stderr);
  } finally {
    await pool.close();
  }
});

test('the log says when a worker starts and ends and what ran long, never the script itself', async () => {
  const lines = [];
  const pool = new ShellPool({ log: (line) => lines.push(line), slowMs: 200, abortGraceMs: 20 });
  try {
    // Cold worker startup can by itself exceed slowMs on a loaded host. Check
    // startup separately and measure the fast command on the already warm worker.
    await pool.exec(undefined, ':', opts());
    await pool.exec(undefined, 'echo secret-token-1 >/dev/null', opts());
    await pool.exec(undefined, `${LOOP} >/dev/null; echo secret-token-2`, opts());
    const abort = new AbortController();
    setTimeout(() => abort.abort(), 30);
    await pool.exec(undefined, `${LOOP}; ${LOOP}`, opts({ signal: abort.signal }));
    await new Promise((r) => setTimeout(r, 50));
    assert.match(lines[0], /^worker 1 ready in \d+ ms, heap \d+ MB \(1 workers, rss \d+ MB\)$/);
    assert.ok(lines.some((l) => /^#2 i \d+ ms, exit 0 \(waited 0 ms, worker 1, heap \d+ MB\)$/.test(l)), lines.join('\n'));
    assert.ok(!lines.some((l) => l.startsWith('#1 ')), 'a quick script on a warm worker is not logged');
    assert.ok(lines.some((l) => /^#3 i still running 20 ms after stop: ending worker 1$/.test(l)), lines.join('\n'));
    assert.ok(lines.some((l) => /^worker 1 ended \(stopped mid-command; 0 left, rss \d+ MB\)$/.test(l)), lines.join('\n'));
    assert.ok(!lines.some((l) => l.includes('secret')), 'no script text');
  } finally {
    await pool.close();
  }
});
