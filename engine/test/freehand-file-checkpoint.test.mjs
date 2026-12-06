import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { LocalFileSystem } from '@deepseek-ai/dsh-fs-local';
import { captureWorkspaceFile, loadWorkspaceCheckpoint, saveWorkspaceCheckpoint, workspaceCheckpointStatus } from '../runtime/freehand-file-checkpoint.mjs';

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
