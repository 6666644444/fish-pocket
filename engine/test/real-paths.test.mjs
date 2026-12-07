import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { PRELOAD, installRealPaths } from '../runtime/real-paths.mjs';

// A view like native/root's: a reserved host-shaped path maps to a scratch tree.
const scratch = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-real-paths-')));
const virtualRoot = path.join(path.dirname(scratch), `virtual-${path.basename(scratch).slice('dsh-real-paths-'.length)}`);
const virtualPath = (...parts) => path.join(virtualRoot, ...parts);
const remap = (p, from, to) => p === from || p.startsWith(from + path.sep) ? to + p.slice(from.length) : p;
const view = {
  real: (p) => remap(p, virtualRoot, scratch),
  virtual: (p) => remap(p, scratch, virtualRoot),
};
const originals = { rmSync: fs.rmSync, cpSync: fs.cpSync, rmdirSync: fs.rmdirSync };
installRealPaths(view);
test.after(() => { Object.assign(fs, originals); originals.rmSync(scratch, { recursive: true, force: true }); });

test('rmSync removes what the engine path names', () => {
  fs.mkdirSync(`${scratch}/r/s`, { recursive: true });
  fs.writeFileSync(`${scratch}/r/s/f`, 'x');
  fs.rmSync(virtualPath('r'), { recursive: true });
  assert.equal(fs.existsSync(`${scratch}/r`), false);
});

test('rmSync takes URLs and Buffers, and paths outside the view as they are', () => {
  for (const [name, target] of [['u', pathToFileURL(virtualPath('u'))], ['b', Buffer.from(virtualPath('b'))]]) {
    fs.writeFileSync(path.join(scratch, name), 'x');
    fs.rmSync(target);
    assert.equal(fs.existsSync(path.join(scratch, name)), false);
  }
  fs.writeFileSync(`${scratch}/plain`, 'x');
  fs.rmSync(`${scratch}/plain`);
  assert.equal(fs.existsSync(`${scratch}/plain`), false);
});

test('an invalid argument fails the way Node fails it', () => {
  assert.throws(() => fs.rmSync(undefined), { code: 'ERR_INVALID_ARG_TYPE' });
});

test('errors name the path the caller gave', () => {
  fs.mkdirSync(`${scratch}/d`);
  assert.throws(() => fs.rmSync(virtualPath('d')), (error) => {
    assert.equal(error.message.includes(scratch), false, error.message);
    assert.equal(error.message.includes(virtualPath('d')), true, error.message);
    return true;
  });
  fs.rmdirSync(`${scratch}/d`);
});

test('recursive rmdirSync takes the view; plain rmdirSync goes through libc', () => {
  fs.mkdirSync(`${scratch}/rd/s`, { recursive: true });
  fs.rmdirSync(virtualPath('rd'), { recursive: true });
  assert.equal(fs.existsSync(`${scratch}/rd`), false);
  assert.throws(() => fs.rmdirSync(virtualPath('none')), { code: 'ENOENT' });
});

test('cpSync copies between engine paths and filters on them', () => {
  fs.mkdirSync(`${scratch}/c/s`, { recursive: true });
  fs.writeFileSync(`${scratch}/c/s/f`, 'x');
  fs.writeFileSync(`${scratch}/c/skip`, 'x');
  const seen = [];
  fs.cpSync(virtualPath('c'), virtualPath('c2'), {
    recursive: true,
    filter: (source) => { seen.push(source); return !source.endsWith('skip'); },
  });
  assert.equal(fs.readFileSync(`${scratch}/c2/s/f`, 'utf8'), 'x');
  assert.equal(fs.existsSync(`${scratch}/c2/skip`), false);
  assert.ok(seen.includes(virtualPath('c', 's', 'f')), seen.join());
});

test('a relative path is resolved before the view sees it', () => {
  const cwd = process.cwd();
  process.chdir(scratch);
  try {
    fs.writeFileSync('rel', 'x');
    fs.rmSync('rel');
    assert.equal(fs.existsSync(`${scratch}/rel`), false);
  } finally {
    process.chdir(cwd);
  }
});

test('named ESM imports see the wrappers', async () => {
  const { rmSync } = await import('node:fs');
  assert.equal(rmSync, fs.rmSync);
});

test('PRELOAD loads in a worker', async () => {
  assert.deepEqual(PRELOAD, [
    `--import=${new URL('../runtime/real-paths.mjs', import.meta.url).href}`,
    `--require=${fileURLToPath(new URL('../runtime/self-signal.cjs', import.meta.url))}`,
  ]);
  const worker = new Worker('require("worker_threads").parentPort.postMessage("up")', { eval: true, execArgv: PRELOAD });
  assert.equal(await new Promise((resolve, reject) => { worker.once('message', resolve); worker.once('error', reject); }), 'up');
  await worker.terminate();
});
