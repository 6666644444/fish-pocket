import { createHash, randomUUID } from 'node:crypto';
import { link, open, rename, unlink } from 'node:fs/promises';
import { join } from 'node:path';

const MAX_BYTES = 256 * 1024;
const MAX_RECORD_BYTES = 2 * MAX_BYTES;
const VERSION = 1;
const RECORD = 'workspace-checkpoint.json';
const hash = (bytes) => createHash('sha256').update(bytes).digest('hex');

// This is a host primitive, not a model tool. Only explicitly selected,
// regular workspace paths are eligible; no automatic collection or restore.
function segments(path) {
  if (typeof path !== 'string' || path.length > 1024) throw new Error('Invalid checkpoint path');
  const parts = path.split('/');
  if (!parts.every((part) => part && !/^[.~]|[. ]$|[\\:*?"<>|\x00-\x1f\x7f]/.test(part)
    && !/^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i.test(part))) {
    throw new Error('Invalid checkpoint path');
  }
  return parts;
}

async function locate(fs, cwd, path, signal) {
  const parts = segments(path);
  const root = await fs.resolve(cwd, { signal });
  const rootPath = fs.processPath(root);
  const opts = { cwd: rootPath, signal };
  for (let i = 0; i < parts.length; i++) {
    const name = parts.slice(0, i + 1).join('/');
    const entry = await fs.lstat(name, opts, signal);
    if (i < parts.length - 1) {
      if (entry?.type !== 'directory' || await fs.lstat(`${name}/.git`, opts, signal)) {
        throw new Error('Checkpoint path crosses a link, missing directory, or nested repository');
      }
    } else {
      const target = await fs.resolve(name, opts);
      if (entry?.type !== 'file' || target.targetKey === root.targetKey || !fs.contains(root, target)) {
        throw new Error('Checkpoint target is not a regular workspace file');
      }
      const current = await fs.stat(target, signal);
      if (current?.type !== 'file' || current.version !== entry.version || current.size > MAX_BYTES) {
        throw new Error('Checkpoint target changed or exceeds the size limit');
      }
      return { rootKey: root.targetKey, target, current };
    }
  }
}

export async function captureWorkspaceFile(fs, cwd, path, signal) {
  const before = await locate(fs, cwd, path, signal);
  const bytes = Buffer.from(await fs.readBytes(before.target, signal, MAX_BYTES));
  const after = await locate(fs, cwd, path, signal);
  signal?.throwIfAborted();
  if (before.rootKey !== after.rootKey || before.target.targetKey !== after.target.targetKey
    || before.current.version !== after.current.version || bytes.length !== after.current.size) {
    throw new Error('Checkpoint target changed during capture');
  }
  return { schema: VERSION, path, rootKey: before.rootKey, targetKey: before.target.targetKey,
    version: before.current.version, sha256: hash(bytes), content: bytes.toString('base64') };
}

function validate(value) {
  if (value?.schema !== VERSION || !['rootKey', 'targetKey', 'version', 'content', 'sha256']
    .every((key) => typeof value[key] === 'string') || value.content.length > 4 * Math.ceil(MAX_BYTES / 3)) {
    throw new Error('Invalid checkpoint record');
  }
  segments(value.path);
  const bytes = Buffer.from(value.content, 'base64');
  if (bytes.length > MAX_BYTES || bytes.toString('base64') !== value.content || hash(bytes) !== value.sha256) {
    throw new Error('Checkpoint contents failed verification');
  }
  const { schema, path, rootKey, targetKey, version, sha256, content } = value;
  return { schema, path, rootKey, targetKey, version, sha256, content };
}

// The caller supplies an existing private host directory outside the workspace.
// One slot keeps retained contents bounded; publish only after a complete write.
export async function saveWorkspaceCheckpoint(privateDirectory, checkpoint, signal) {
  const body = Buffer.from(JSON.stringify(validate(checkpoint)));
  if (body.length > MAX_RECORD_BYTES) throw new Error('Checkpoint record exceeds the size limit');
  signal?.throwIfAborted();
  const temp = join(privateDirectory, `${RECORD}.${randomUUID()}.tmp`);
  const handle = await open(temp, 'wx', 0o600);
  try {
    try {
      await handle.writeFile(body, { signal });
      await handle.sync();
    } finally {
      await handle.close();
    }
    signal?.throwIfAborted();
    await rename(temp, join(privateDirectory, RECORD));
  } catch (error) {
    await unlink(temp).catch(() => {});
    throw error;
  }
}

export async function loadWorkspaceCheckpoint(privateDirectory) {
  const handle = await open(join(privateDirectory, RECORD), 'r');
  try {
    const info = await handle.stat();
    if (!info.isFile() || info.size > MAX_RECORD_BYTES) throw new Error('Invalid checkpoint storage');
    const buffer = Buffer.alloc(info.size + 1);
    let offset = 0;
    while (offset < buffer.length) {
      const { bytesRead } = await handle.read(buffer, offset, buffer.length - offset, offset);
      if (!bytesRead) break;
      offset += bytesRead;
    }
    if (offset !== info.size) throw new Error('Checkpoint record changed during read');
    return validate(JSON.parse(buffer.subarray(0, offset).toString('utf8')));
  } finally {
    await handle.close();
  }
}

export async function workspaceCheckpointStatus(fs, cwd, checkpoint, signal) {
  validate(checkpoint);
  const live = await captureWorkspaceFile(fs, cwd, checkpoint.path, signal);
  if (live.rootKey !== checkpoint.rootKey || live.targetKey !== checkpoint.targetKey) return 'different-target';
  // Even when contents match, a version change can reflect an external edit or
  // metadata change. Do not treat a content match as authorization to replace.
  if (live.version !== checkpoint.version || live.sha256 !== checkpoint.sha256) return 'changed';
  return 'unchanged';
}

// Host-only recovery: publish a separate copy in the same private directory.
// Use the filename supplied by the host, not a path read out of the record.
// A hard link publishes the complete staged file without replacing an existing
// entry, even when two callers race. Filesystems without links fail closed.
export async function exportWorkspaceCheckpoint(privateDirectory, checkpoint, filename, signal) {
  if (segments(filename).length !== 1 || filename.toLowerCase() === RECORD) {
    throw new Error('Recovery copy requires a separate filename');
  }
  const { content } = validate(checkpoint);
  signal?.throwIfAborted();
  const destination = join(privateDirectory, filename);
  const stage = join(privateDirectory, `.workspace-recovery-${randomUUID()}.tmp`);
  const handle = await open(stage, 'wx', 0o600);
  try {
    try {
      await handle.writeFile(Buffer.from(content, 'base64'), { signal });
      await handle.sync();
    } finally {
      await handle.close();
    }
    signal?.throwIfAborted();
    await link(stage, destination);
    return destination;
  } finally {
    await unlink(stage).catch(() => {});
  }
}
