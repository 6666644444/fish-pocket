import { lstat, realpath } from 'node:fs/promises';
import { isAbsolute, relative, sep } from 'node:path';
import {
  captureWorkspaceFile, exportWorkspaceCheckpoint, loadWorkspaceCheckpoint, saveWorkspaceCheckpoint, workspaceCheckpointStatus,
} from './freehand-file-checkpoint.mjs';

function inside(parent, child) {
  const path = relative(parent, child);
  return !isAbsolute(path) && path !== '..' && !path.startsWith(`..${sep}`);
}

// Use this from a trusted host command, never directly from a model argument
// or an HTTP request. The workspace and storage come from the host context.
export async function createWorkspaceCheckpointHost(fs, { workspace, storage }) {
  if (!isAbsolute(workspace) || !isAbsolute(storage)) throw new Error('Checkpoint host needs absolute directories');
  const [cwd, directory] = await Promise.all([realpath(workspace), realpath(storage)]);
  if (inside(cwd, directory) || inside(directory, cwd)) throw new Error('Checkpoint storage must be separate from the workspace');
  const storageInfo = await lstat(storage);
  if (!storageInfo.isDirectory() || (process.platform !== 'win32' && (storageInfo.mode & 0o077) !== 0)) {
    throw new Error('Checkpoint storage must be a private directory');
  }

  let tail = Promise.resolve();
  function ordered(action, signal) {
    const result = tail.then(async () => {
      signal?.throwIfAborted();
      const current = await lstat(directory);
      if (!current.isDirectory() || current.dev !== storageInfo.dev || current.ino !== storageInfo.ino) {
        throw new Error('Checkpoint storage directory changed');
      }
      return action();
    });
    tail = result.catch(() => {});
    return result;
  }
  const describe = ({ path, sha256, content }) => ({ path, sha256, bytes: Buffer.byteLength(content, 'base64') });
  return {
    create(path, signal) {
      return ordered(async () => {
        const record = await captureWorkspaceFile(fs, cwd, path, signal);
        await saveWorkspaceCheckpoint(directory, record, signal);
        return describe(record);
      }, signal);
    },
    inspect(signal) {
      return ordered(async () => {
        let record;
        try { record = await loadWorkspaceCheckpoint(directory); }
        catch (error) { if (error.code === 'ENOENT') return { available: false }; throw error; }
        return { available: true, ...describe(record), status: await workspaceCheckpointStatus(fs, cwd, record, signal) };
      }, signal);
    },
    exportCopy(signal) {
      return ordered(async () => {
        const record = await loadWorkspaceCheckpoint(directory);
        const file = await exportWorkspaceCheckpoint(directory, record, 'recovered-workspace-file.bin', signal);
        return { ...describe(record), file };
      }, signal);
    },
  };
}
