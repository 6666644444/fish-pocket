import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import {
  backupFolder, checkpointChanges, editSetting, loadCheckpoint, resetSettings, restoreCheckpoint, saveCheckpoint, settingsFiles,
} from '../runtime/recovery.mjs';

/** A `$DSH_HOME` laid out like the app's, beside a `DSH_IOS_DATA`. */
function layout() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-recovery-'));
  const home = path.join(root, '.dsh');
  const data = path.join(root, '.ios');
  const files = {
    '.credentials.yaml': 'version: 1\nrefs:\n  ZHIPU_API_KEY: zk-1\n',
    '.ios-permission-default': '',
    '.anonymous-user-id': 'someone',
    'profiles/web/package.json': '{"dsh":{"profile":{"bundles":["@deepseek-ai/dsh-base"]}}}\n',
    'profiles/web/cordis.patch.yml': '[]\n',
    'profiles/web/pnpm-lock.yaml': 'lockfileVersion: 9\n',
    'profiles/web/node_modules/some-plugin/package.json': '{}',
    'sessions/a/session.jsonl': '{}\n',
    'bot/workspace/notes.md': 'hi\n',
  };
  for (const [file, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(home, file)), { recursive: true });
    fs.writeFileSync(path.join(home, file), text);
  }
  fs.mkdirSync(data, { recursive: true });
  fs.writeFileSync(path.join(data, 'builtins.json'), '{"ds-bot":"0.3.8"}\n');
  return { home, data, store: path.join(data, 'last-good'), backups: path.join(data, 'recovery') };
}
const read = (dir, file) => fs.readFileSync(path.join(dir, file), 'utf8');
const exists = (dir, file) => fs.existsSync(path.join(dir, file));
const broken = 'version: 1\nrecords:\n  ZHIPU_API_KEY: zk-2\n';

test('a missing checkpoint member prevents restoration before live files are touched', async () => {
  const { home, store, backups } = layout();
  const file = 'profiles/web/package.json';
  const live = read(home, file);
  await saveCheckpoint(home, store);
  fs.unlinkSync(path.join(store, 'files', file));
  await assert.rejects(restoreCheckpoint(home, store, backups), { code: 'ENOENT' });
  assert.equal(read(home, file), live);
});

test('a checkpoint manifest cannot address session files or escape its settings directory', async (t) => {
  const { home, store, backups } = layout();
  t.after(() => fs.rmSync(path.dirname(home), { recursive: true, force: true }));
  await saveCheckpoint(home, store);
  const manifest = path.join(store, 'checkpoint.json');
  for (const file of ['../outside', '..\\outside', 'sessions/a/session.jsonl', 'profiles/web/..', 'C:outside']) {
    fs.writeFileSync(manifest, JSON.stringify({ at: 'fixture', files: [file] }));
    await assert.rejects(restoreCheckpoint(home, store, backups), /invalid settings checkpoint manifest/);
  }
  assert.equal(read(home, 'sessions/a/session.jsonl'), '{}\n');
  assert.equal(exists(backups, 'sessions'), false);
});

test('settings are the files in $DSH_HOME and the profile folder; data, packages, lockfile and the install id are not', async () => {
  const { home } = layout();
  assert.deepEqual(await settingsFiles(home), [
    '.credentials.yaml',
    '.ios-permission-default',
    'profiles/web/cordis.patch.yml',
    'profiles/web/package.json',
  ]);
});

test('nothing kept yet: no changes to offer, and restoring refuses', async () => {
  const { home, store, backups } = layout();
  assert.equal(await checkpointChanges(home, store), null);
  await assert.rejects(restoreCheckpoint(home, store, await backupFolder(backups, 'restore')), /no settings/);
});

test('a checkpoint is only rewritten when the settings changed', async () => {
  const { home, store } = layout();
  assert.equal(await saveCheckpoint(home, store, new Date('2026-11-19T12:00:00Z')), true);
  assert.equal(await saveCheckpoint(home, store, new Date('2026-11-19T13:00:00Z')), false);
  assert.deepEqual(await checkpointChanges(home, store), { at: '2026-11-19T12:00:00.000Z', changes: [] });
  fs.writeFileSync(path.join(home, 'profiles/web/cordis.patch.yml'), '- id: x\n');
  assert.equal(await saveCheckpoint(home, store, new Date('2026-11-19T14:00:00Z')), true);
  assert.equal((await checkpointChanges(home, store)).at, '2026-11-19T14:00:00.000Z');
});

test('overlapping boot checkpoint requests publish one complete copy', async (t) => {
  const { home, store } = layout();
  t.after(() => fs.rmSync(path.dirname(home), { recursive: true, force: true }));
  const first = new Date('2026-11-19T12:00:00Z');
  const second = new Date('2026-11-19T13:00:00Z');
  assert.deepEqual(await Promise.all([saveCheckpoint(home, store, first), saveCheckpoint(home, store, second)]), [true, false]);
  assert.deepEqual(await checkpointChanges(home, store), { at: first.toISOString(), changes: [] });
  assert.deepEqual(fs.readdirSync(path.dirname(store)).filter((name) => name.startsWith('last-good')), ['last-good']);
});

test('checkpoint reads observe saves in submission order', async (t) => {
  const { home, store } = layout();
  t.after(() => fs.rmSync(path.dirname(home), { recursive: true, force: true }));
  const first = new Date('2026-11-19T12:00:00Z');
  const second = new Date('2026-11-19T13:00:00Z');
  await saveCheckpoint(home, store, first);
  fs.writeFileSync(path.join(home, '.credentials.yaml'), broken);
  const before = loadCheckpoint(store);
  const save = saveCheckpoint(home, store, second);
  const after = loadCheckpoint(store);
  const [old, changed, current] = await Promise.all([before, save, after]);
  assert.equal(old.at, first.toISOString());
  assert.notEqual(old.contents.get('.credentials.yaml').toString(), broken);
  assert.equal(changed, true);
  assert.equal(current.at, second.toISOString());
  assert.equal(current.contents.get('.credentials.yaml').toString(), broken);
});

test('settings restore refuses an oversized replacement before changing any file', async (t) => {
  const { home, store, backups } = layout();
  t.after(() => fs.rmSync(path.dirname(home), { recursive: true, force: true }));
  await saveCheckpoint(home, store);
  const relative = 'profiles/web/cordis.patch.yml';
  const file = path.join(home, relative);
  const oversized = Buffer.alloc((1 << 20) + 1, 65);
  fs.writeFileSync(file, oversized);
  fs.writeFileSync(path.join(home, '.credentials.yaml'), broken);
  const backup = await backupFolder(backups, 'restore');
  await assert.rejects(restoreCheckpoint(home, store, backup), /not an eligible settings file/);
  assert.deepEqual(fs.readFileSync(file), oversized);
  assert.equal(read(home, '.credentials.yaml'), broken);
  assert.deepEqual(fs.readdirSync(backup), []);
});

test('recovery refuses profile directories redirected outside the settings tree', async (t) => {
  const { home, store, backups } = layout();
  const root = path.dirname(home);
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  await saveCheckpoint(home, store);
  const profile = path.join(home, 'profiles/web');
  const elsewhere = path.join(root, 'elsewhere');
  fs.renameSync(profile, elsewhere);
  fs.symlinkSync(elsewhere, profile, process.platform === 'win32' ? 'junction' : 'dir');
  await assert.rejects(restoreCheckpoint(home, store, backups), /real directories/);
  await assert.rejects(saveCheckpoint(home, store), /real directories/);
  assert.equal(read(elsewhere, 'cordis.patch.yml'), '[]\n');
});

test('an interrupted checkpoint promotion leaves the previous settings available', async (t) => {
  const { home, store, backups } = layout();
  t.after(() => fs.rmSync(path.dirname(home), { recursive: true, force: true }));
  const file = 'profiles/web/cordis.patch.yml';
  await saveCheckpoint(home, store, new Date('2026-11-19T12:00:00Z'));
  fs.renameSync(store, `${store}.previous`);
  const abandoned = fs.mkdtempSync(`${store}.staging-`);
  fs.writeFileSync(path.join(abandoned, 'checkpoint.json'), '{');
  fs.writeFileSync(path.join(home, file), '- broken\n');
  assert.deepEqual((await checkpointChanges(home, store)).changes, [{ path: file, kind: 'changed' }]);
  await restoreCheckpoint(home, store, await backupFolder(backups, 'restore'));
  assert.equal(read(home, file), '[]\n');
  fs.writeFileSync(path.join(home, file), '- id: valid\n');
  await saveCheckpoint(home, store, new Date('2026-11-19T13:00:00Z'));
  assert.equal((await checkpointChanges(home, store)).at, '2026-11-19T13:00:00.000Z');
  assert.equal(fs.existsSync(`${store}.previous`), false);
});

test('the recovery entry point can load the old checkpoint after a writer process exits mid-promotion', { timeout: 12_000 }, async (t) => {
  const { home, store, backups } = layout();
  t.after(() => fs.rmSync(path.dirname(home), { recursive: true, force: true }));
  const file = 'profiles/web/cordis.patch.yml';
  await saveCheckpoint(home, store, new Date('2026-11-19T12:00:00Z'));
  fs.writeFileSync(path.join(home, file), '- invalid\n');
  const script = `
    import fs from 'node:fs/promises';
    import { saveCheckpoint } from ${JSON.stringify(new URL('../runtime/recovery.mjs', import.meta.url).href)};
    const [home, store] = process.argv.slice(1);
    const rename = fs.rename;
    fs.rename = async (from, to) => {
      await rename(from, to);
      if (from === store && to === store + '.previous') process.exit(74);
    };
    await saveCheckpoint(home, store);
  `;
  await assert.rejects(promisify(execFile)(process.execPath, ['--input-type=module', '-e', script, home, store], { timeout: 8_000 }), { code: 74 });
  assert.equal(fs.existsSync(store), false);
  const backup = await backupFolder(backups, 'restore');
  await restoreCheckpoint(home, store, backup);
  assert.equal(read(home, file), '[]\n');
  assert.equal(read(backup, file), '- invalid\n');
});

test('restoring puts back what was kept, moves what is new aside, and backs up whatever it replaces', async () => {
  const { home, store, backups } = layout();
  await saveCheckpoint(home, store, new Date('2026-11-19T12:00:00Z'));
  fs.writeFileSync(path.join(home, '.credentials.yaml'), broken);
  fs.writeFileSync(path.join(home, 'settings.yaml'), 'new: 1\n');
  fs.rmSync(path.join(home, 'profiles/web/cordis.patch.yml'));
  assert.deepEqual((await checkpointChanges(home, store)).changes, [
    { path: '.credentials.yaml', kind: 'changed' },
    { path: 'profiles/web/cordis.patch.yml', kind: 'removed' },
    { path: 'settings.yaml', kind: 'added' },
  ]);

  const backup = await backupFolder(backups, 'restore');
  const { at, files } = await restoreCheckpoint(home, store, backup);
  assert.equal(at, '2026-11-19T12:00:00.000Z');
  assert.deepEqual(files, ['.credentials.yaml', 'profiles/web/cordis.patch.yml', 'settings.yaml']);
  assert.equal(read(home, '.credentials.yaml'), 'version: 1\nrefs:\n  ZHIPU_API_KEY: zk-1\n');
  assert.equal(read(home, 'profiles/web/cordis.patch.yml'), '[]\n');
  assert.equal(exists(home, 'settings.yaml'), false);
  assert.equal(read(backup, '.credentials.yaml'), broken);
  assert.equal(read(backup, 'settings.yaml'), 'new: 1\n');
  assert.equal(exists(backup, 'profiles/web/cordis.patch.yml'), false);
  if (process.platform !== 'win32') {
    assert.equal(fs.statSync(path.join(home, '.credentials.yaml')).mode & 0o777, 0o600);
  }
  // Data and packages stay where they were.
  assert.equal(read(home, 'sessions/a/session.jsonl'), '{}\n');
  assert.equal(exists(home, 'profiles/web/node_modules/some-plugin/package.json'), true);
  assert.deepEqual((await checkpointChanges(home, store)).changes, []);
  await assert.rejects(restoreCheckpoint(home, store, await backupFolder(backups, 'restore')), /already/);
});

test('resetting moves every setting and the builtins record aside, and leaves the data', async () => {
  const { home, data, backups } = layout();
  const backup = await backupFolder(backups, 'reset');
  assert.deepEqual(await resetSettings(home, data, backup), [
    '.credentials.yaml',
    '.ios-permission-default',
    'profiles/web/cordis.patch.yml',
    'profiles/web/package.json',
  ]);
  assert.deepEqual(await settingsFiles(home), []);
  assert.equal(exists(data, 'builtins.json'), false);
  assert.equal(read(backup, 'builtins.json'), '{"ds-bot":"0.3.8"}\n');
  assert.equal(read(backup, '.credentials.yaml'), 'version: 1\nrefs:\n  ZHIPU_API_KEY: zk-1\n');
  assert.equal(read(home, 'bot/workspace/notes.md'), 'hi\n');
  assert.equal(read(home, '.anonymous-user-id'), 'someone');
  assert.equal(exists(home, 'profiles/web/pnpm-lock.yaml'), true);
});

test('editing rewrites one settings file and backs up what was there; nothing else can be written', async () => {
  const { home, backups } = layout();
  fs.writeFileSync(path.join(home, '.credentials.yaml'), broken);
  const backup = await backupFolder(backups, 'edit');
  await editSetting(home, '.credentials.yaml', 'version: 1\n', backup);
  assert.equal(read(home, '.credentials.yaml'), 'version: 1\n');
  assert.equal(read(backup, '.credentials.yaml'), broken);
  await assert.rejects(editSetting(home, 'sessions/a/session.jsonl', '', backup), /not a settings file/);
  await assert.rejects(editSetting(home, '../escape', '', backup), /not a settings file/);
});

test('backups are named for when and what, and only the last ten stay', async () => {
  const { backups } = layout();
  for (let i = 0; i < 12; i += 1) await backupFolder(backups, 'reset', new Date(Date.UTC(2026, 10, 19, 12, i)));
  const all = fs.readdirSync(backups).sort();
  assert.equal(all.length, 10);
  assert.match(all[0], /^2026-11-19T12-02-00-reset-/);
});
