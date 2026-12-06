import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdir, mkdtemp, readdir, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { Context } from '@deepseek-ai/cordis';
import { LocalFileSystem } from '@deepseek-ai/dsh-fs-local';
import { captureWorkspaceFile, exportWorkspaceCheckpoint, loadWorkspaceCheckpoint, saveWorkspaceCheckpoint, workspaceCheckpointStatus } from '../runtime/freehand-file-checkpoint.mjs';

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'freehand-file-checkpoint-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const cwd = join(root, 'workspace');
  const store = join(root, 'private');
  await Promise.all([mkdir(cwd), mkdir(store, { mode: 0o700 })]);
  return { cwd, store, fs: new LocalFileSystem(new Context(), { cwd, diffBasisMaxBytes: 4096 }) };
}

test('checkpoint reload preserves exact bytes, detects later edits, and rejects tampering', async (t) => {
  const { cwd, store, fs } = await fixture(t);
  const source = join(cwd, 'notes.txt');
  const bytes = Buffer.concat([Buffer.from('\ufeff第一行\r\nsecond\n'), Buffer.from([0, 255])]);
  await writeFile(source, bytes);
  const original = await captureWorkspaceFile(fs, cwd, 'notes.txt');
  await saveWorkspaceCheckpoint(store, original);
  const reloaded = await loadWorkspaceCheckpoint(store);
  assert.deepEqual(Buffer.from(reloaded.content, 'base64'), bytes);
  assert.equal(await workspaceCheckpointStatus(fs, cwd, reloaded), 'unchanged');
  await writeFile(join(store, 'notes.txt'), bytes);
  assert.equal(await workspaceCheckpointStatus(fs, store, reloaded), 'different-target');

  await writeFile(source, 'a later user edit');
  assert.equal(await workspaceCheckpointStatus(fs, cwd, reloaded), 'changed');
  const later = await captureWorkspaceFile(fs, cwd, 'notes.txt');
  await assert.rejects(saveWorkspaceCheckpoint(store, later, AbortSignal.abort()), { name: 'AbortError' });
  assert.deepEqual(await loadWorkspaceCheckpoint(store), original);
  assert.equal(await readFile(source, 'utf8'), 'a later user edit');

  await writeFile(join(store, 'workspace-checkpoint.json'), JSON.stringify({ ...original, content: 'AAAA' }));
  await assert.rejects(loadWorkspaceCheckpoint(store), /contents failed verification/);
});

test('checkpoint refuses nested repositories, unsafe paths, links and oversized files', async (t) => {
  const { cwd, fs } = await fixture(t);
  await mkdir(join(cwd, 'nested'));
  await writeFile(join(cwd, 'nested', '.git'), 'gitdir: somewhere\n');
  await writeFile(join(cwd, 'nested', 'notes.txt'), 'nested');
  await writeFile(join(cwd, 'big.txt'), Buffer.alloc(256 * 1024 + 1));
  await symlink(join(cwd, 'nested'), join(cwd, 'alias'), process.platform === 'win32' ? 'junction' : 'dir');
  for (const path of ['../private/notes.txt', '.env', 'nested/.GIT /notes.txt', 'COM1.txt', '~/notes.txt']) {
    await assert.rejects(captureWorkspaceFile(fs, cwd, path), /Invalid checkpoint path/);
  }
  for (const path of ['nested/notes.txt', 'alias/notes.txt']) {
    await assert.rejects(captureWorkspaceFile(fs, cwd, path), /crosses a link, missing directory, or nested repository/);
  }
  await assert.rejects(captureWorkspaceFile(fs, cwd, 'big.txt'), /exceeds the size limit/);
});

test('concurrent recovery copies never overwrite each other or the live workspace file', async (t) => {
  const { cwd, store, fs } = await fixture(t);
  const source = join(cwd, 'notes.txt');
  const before = Buffer.from([0xff, 0x0d, 0x0a, 0x00]);
  await writeFile(source, before);
  const first = await captureWorkspaceFile(fs, cwd, 'notes.txt');
  await saveWorkspaceCheckpoint(store, first);
  await writeFile(source, 'later contents');
  const second = await captureWorkspaceFile(fs, cwd, 'notes.txt');
  await writeFile(source, 'live user edit');
  const result = await Promise.allSettled([first, second].map((record) => exportWorkspaceCheckpoint(store, record, 'recovered.txt')));
  const winner = result.findIndex(({ status }) => status === 'fulfilled');
  assert.notEqual(winner, -1);
  assert.equal(result[1 - winner].reason.code, 'EEXIST');
  assert.deepEqual(await readFile(join(store, 'recovered.txt')), winner === 0 ? before : Buffer.from('later contents'));
  assert.equal(await readFile(source, 'utf8'), 'live user edit');
  await assert.rejects(exportWorkspaceCheckpoint(store, first, 'cancelled.txt', AbortSignal.abort()), { name: 'AbortError' });
  await assert.rejects(exportWorkspaceCheckpoint(store, second, 'WORKSPACE-CHECKPOINT.JSON'), /separate filename/);
  await assert.rejects(exportWorkspaceCheckpoint(store, second, '../workspace/notes.txt'), /Invalid checkpoint path/);
  assert.deepEqual(await loadWorkspaceCheckpoint(store), first);
  assert.deepEqual((await readdir(store)).sort(), ['recovered.txt', 'workspace-checkpoint.json']);
});

test('local host command persists across invocations and never restores in place', async (t) => {
  const { cwd, store } = await fixture(t);
  const cli = fileURLToPath(new URL('../freehand-checkpoint-cli.mjs', import.meta.url));
  const invoke = (storage, ...args) => promisify(execFile)(process.execPath,
    [cli, '--workspace', cwd, '--storage', storage, ...args], { timeout: 5000 });
  const source = join(cwd, 'draft.txt');
  await writeFile(source, 'before\r\n');
  assert.deepEqual(JSON.parse((await invoke(store, 'inspect')).stdout), { available: false });
  await assert.rejects(invoke(cwd, 'create', 'draft.txt'), /storage must be separate/);
  const created = JSON.parse((await invoke(store, 'create', 'draft.txt')).stdout);
  assert.deepEqual(Object.keys(created).sort(), ['bytes', 'path', 'sha256']);
  await writeFile(source, 'user work\n');
  assert.deepEqual(JSON.parse((await invoke(store, 'inspect')).stdout), { available: true, ...created, status: 'changed' });
  const exported = JSON.parse((await invoke(store, 'export')).stdout);
  assert.equal(await readFile(exported.file, 'utf8'), 'before\r\n');
  await assert.rejects(invoke(store, 'export'), /EEXIST/);
  assert.equal(await readFile(source, 'utf8'), 'user work\n');
});
