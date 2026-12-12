// The on-disk `node` (runtime/node-entry.mjs): programs that search PATH for
// node before spawning it find /usr/bin/node, and spawning it runs Node.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { placeNodeEntry } from '../runtime/node-entry.mjs';
import { planDirect } from '../runtime/direct.mjs';
import { installChildProcess } from '../runtime/child-process.mjs';

installChildProcess();
const cp = await import('node:child_process');

test('the placeholder is written and regenerated if changed', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-node-entry-'));
  const file = placeNodeEntry(root);
  assert.equal(file, path.join(root, 'usr/bin/node'));
  const initialMode = fs.statSync(file).mode;
  const content = fs.readFileSync(file, 'utf8');
  fs.writeFileSync(file, 'broken');
  fs.chmodSync(file, 0o644);
  placeNodeEntry(root);
  assert.equal(fs.readFileSync(file, 'utf8'), content);
  await t.test('the initial and regenerated placeholder are executable', { skip: process.platform === 'win32' && 'POSIX execute bits are not exposed on Windows' }, () => {
    assert.ok(initialMode & 0o100);
    assert.ok(fs.statSync(file).mode & 0o100);
  });
});

test('spawning the placeholder runs a Node program', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-node-entry-'));
  const node = placeNodeEntry(root);
  assert.ok(planDirect([node, '-e', '1'], { cwd: root, env: {} }));
  const out = await new Promise((resolve, reject) => {
    cp.execFile(node, ['-e', 'console.log(6 * 7)'], { cwd: root }, (error, stdout) => (error ? reject(error) : resolve(stdout)));
  });
  assert.equal(out.trim(), '42');
});

test('node options reach the worker, not just the argv parser', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-node-entry-'));
  const out = await new Promise((resolve, reject) => {
    cp.execFile(process.execPath, ['--experimental-vm-modules', '-e', 'console.log(typeof require("node:vm").SourceTextModule)'], { cwd: root }, (error, stdout) => (error ? reject(error) : resolve(stdout)));
  });
  assert.equal(out.trim(), 'function');
});

test('a heap cap lowers the worker limit and never raises it', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-node-entry-'));
  const limit = (flags) => new Promise((resolve, reject) => {
    cp.execFile(process.execPath, [...flags, '-e', 'console.log(require("node:v8").getHeapStatistics().heap_size_limit)'], { cwd: root }, (error, stdout) => (error ? reject(error) : resolve(Number(stdout.trim()))));
  });
  const plain = await limit([]);
  const capped = await limit(['--max-old-space-size=64']);
  // The young generation counts too, so the capped limit is above 64 MB; it is still well under the default.
  assert.ok(Number.isSafeInteger(capped) && capped > 0 && capped < plain, `${capped} vs ${plain}`);
  assert.equal(await limit([`--max-old-space-size=${Math.ceil(plain / 2 ** 20) * 4}`]), plain);
});

test('inline ESM uses the emulated cwd and full module loader without creating a script file', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-node-esm-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, 'value.mjs'), 'export const value = 42;');
  const invoke = (args) => new Promise((resolve, reject) => {
    cp.execFile(process.execPath, args, { cwd: root }, (err, out) => err ? reject(err) : resolve(out.trim()));
  });
  const code = 'import {value} from "./value.mjs"; console.log(await Promise.resolve(value) + process.argv.at(-1));';
  for (const flags of [['--input-type=module'], ['--input-type', 'module']]) {
    assert.equal(await invoke([...flags, '-e', code, '!']), '42!');
  }
  assert.deepEqual(fs.readdirSync(root), ['value.mjs']);
  assert.equal(await invoke(['--input-type=commonjs', '-p', 'typeof require']), 'function');
  await assert.rejects(invoke(['--input-type=module', '-p', '1']), (error) => /does not support --print/.test(error.stderr));
});

test('Worker fetch diagnostics require opt-in and omit URL and headers', async t => {
  const { createServer } = await import('node:http');
  const server = createServer((_req, res) => res.end('ok'));
  await new Promise(ok => server.listen(0, '127.0.0.1', ok));
  t.after(() => server.close());
  const url = 'http://127.0.0.1:' + server.address().port + '/private-sample';
  for (const trace of ['0', '1']) {
    const code = 'console.log(await (await fetch(process.argv.at(-1), {headers: {"x-example":"hidden-example"},signal:AbortSignal.timeout(4000)})).text())';
    const err = await new Promise((ok, fail) => cp.execFile(process.execPath,
      ['--input-type=module', '-e', code, url], { env: { ...process.env, FIREFLY_FETCH_TRACE: trace } },
      (error, out, stderr) => error ? fail(error) : ok(stderr)));
    assert.equal(err.includes('request:headers'), trace === '1');
    assert.doesNotMatch(err, /private-sample|hidden-example|127\.0\.0\.1/);
  }
});
