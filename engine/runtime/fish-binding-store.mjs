import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';

export const FISH_BINDING_FILE = 'firefly-bot-binding.json';
const journal = '.firefly-binding-undo.json';

export function fishRootDir() {
  return process.env.DSH_FISH_HOME || path.join(os.homedir(), '.dsh-fish');
}

export function readBindingInput(file) {
  try {
    const value = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new TypeError('expected an object');
    return value;
  } catch (error) {
    if (error?.code === 'ENOENT') return null;
    throw new Error(`Cannot bind fish: ${path.basename(file)} could not be read as a JSON object.`, { cause: error });
  }
}

function writeJsonAtomic(file, data) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  try {
    fs.writeFileSync(tmp, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600, flush: true });
    fs.renameSync(tmp, file);
  } finally {
    fs.rmSync(tmp, { force: true });
  }
}

// A retained committed journal is safe: recovery compares transaction IDs,
// and a later save can atomically replace the journal before making changes.
function cleanCommittedJournal(file) {
  try { fs.unlinkSync(file); }
  catch (error) {
    if (error?.code !== 'ENOENT') console.warn('[firefly-chat] Committed Fish binding journal cleanup deferred.');
  }
}

// The binding rename is the commit point. Restore only files that actually
// differ, so a failing rename can still roll back earlier writes.
export function recoverFishBinding(root = fishRootDir()) {
  const file = path.join(root, journal);
  const pending = readBindingInput(file);
  if (!pending) return;
  if (pending.version !== 1 || typeof pending.transaction !== 'string' || !pending.transaction
      || ['config.json', 'home.json'].some((name) => pending[name] != null
        && (typeof pending[name] !== 'object' || Array.isArray(pending[name])))) {
    throw new Error('Invalid Fish binding journal');
  }
  const committed = readBindingInput(path.join(root, FISH_BINDING_FILE));
  if (committed?.transaction === pending.transaction) {
    cleanCommittedJournal(file);
    return;
  }
  for (const name of ['config.json', 'home.json']) {
    if (!Object.hasOwn(pending, name)) continue;
    const target = path.join(root, name);
    const prior = pending[name];
    if (prior === null) fs.rmSync(target, { force: true });
    else if (JSON.stringify(readBindingInput(target)) !== JSON.stringify(prior)) writeJsonAtomic(target, prior);
  }
  fs.unlinkSync(file);
}

export function saveFishBinding(root, binding, home, config) {
  const transaction = randomUUID();
  const undo = { version: 1, transaction };
  const changes = [];
  for (const [name, value] of [['home.json', home], ['config.json', config]]) {
    if (value === undefined) continue;
    const file = path.join(root, name);
    const prior = readBindingInput(file);
    if (JSON.stringify(value) === JSON.stringify(prior)) continue;
    undo[name] = prior;
    changes.push({ file, value });
  }
  const file = path.join(root, journal);
  writeJsonAtomic(file, undo);
  try {
    for (const change of changes) writeJsonAtomic(change.file, change.value);
    writeJsonAtomic(path.join(root, FISH_BINDING_FILE), { ...binding, transaction });
  } catch (error) {
    recoverFishBinding(root);
    throw error;
  }
  cleanCommittedJournal(file);
}
