import assert from 'node:assert/strict';
import test from 'node:test';
import { createUploads } from '../../scripts/page-controller/uploads.mjs';

function fixture(t) {
  class Transfer {
    files = [];
    items = { add: file => this.files.push(file) };
  }
  const old = Object.getOwnPropertyDescriptor(globalThis, 'DataTransfer');
  Object.defineProperty(globalThis, 'DataTransfer', { value: Transfer, configurable: true });
  t.after(() => old ? Object.defineProperty(globalThis, 'DataTransfer', old) : delete globalThis.DataTransfer);
  let node = Object.assign(new EventTarget(), { isConnected: true, multiple: true });
  const upload = createUploads(index => index === 4 ? node : null, (name, args, run) => run());
  return { upload, field: node, replace: () => { node = { isConnected: true }; } };
}

test('browser upload transfers a 33 MB file and a zero-byte file once, then drops the staging area', async t => {
  const { upload, field } = fixture(t);
  const events = [];
  for (const name of ['input', 'change']) field.addEventListener(name, () => events.push(name));
  const data = Buffer.alloc(3_000_000, 99).toString('base64');
  assert.equal(upload.beginUpload(4, 'one', 2), true);
  for (let n = 0; n < 11; n++) assert.equal(upload.stage('one', 0, data), true);
  const files = [{ name: 'a.bin', type: 'application/octet-stream', size: 33_000_000 },
    { name: 'b.txt', type: 'text/plain', size: 0 }];
  const result = await upload.upload('one', files, false);
  assert.equal(result.success, true);
  assert.deepEqual(field.files.map(f => f.size), [33_000_000, 0]);
  assert.deepEqual(events, ['input', 'change']);
  assert.equal(upload.stage('one', 0, 'WA=='), false);
  assert.equal((await upload.upload('one', files, false)).success, false);
  assert.deepEqual(events, ['input', 'change']);
});

test('browser upload refuses stale tickets, navigation, cancellation, partial reads and oversized staged files', async t => {
  const { upload, field, replace } = fixture(t);
  const data = Buffer.alloc(8).toString('base64');
  const files = [{ name: 'x', size: 9 }];
  assert.equal(upload.beginUpload(2, 'no', 1), false);
  assert.equal(upload.beginUpload(4, 'old', 1), true);
  assert.equal(upload.beginUpload(4, 'new', 1), true);
  assert.equal(upload.stage('old', 0, data), false);
  assert.equal(upload.stage('new', 0, data), true);
  assert.equal((await upload.upload('new', files, false)).success, false);
  assert.equal(upload.stage('new', 0, data), false);
  assert.equal(upload.beginUpload(4, 'cancel', 1), true);
  upload.dropUpload('cancel');
  assert.equal(upload.stage('cancel', 0, data), false);
  assert.equal(upload.beginUpload(4, 'limit', 1), true);
  assert.equal(upload.stage('limit', 0, 'A'.repeat(4_000_004)), false);
  assert.equal(upload.beginUpload(4, 'changed', 1), true);
  replace();
  assert.equal(upload.stage('changed', 0, data), false);
  assert.equal((await upload.upload('changed', files, false)).success, false);
  assert.equal(field.files, undefined);
});

test('browser upload requires the original enabled file field and honours the picker result', async t => {
  const { upload, field } = fixture(t);
  field.multiple = false;
  assert.equal(upload.beginUpload(4, 'many', 2), false);
  field.disabled = true;
  assert.equal(upload.beginUpload(4, 'disabled', 1), false);
  field.disabled = false;
  field.webkitdirectory = true;
  assert.equal(upload.beginUpload(4, 'folder', 1), false);
  field.webkitdirectory = false;
  assert.equal(upload.beginUpload(4, 'one', 1), true);
  field.showPicker = () => { field.files = [{ name: 'large' }]; field.dispatchEvent(new Event('change')); };
  assert.equal((await upload.upload('one', [{ name: 'large' }], true)).success, true);
  assert.equal(upload.beginUpload(4, 'other', 1), true);
  field.showPicker = () => { throw new Error('not available'); };
  assert.equal((await upload.upload('other', [{ name: 'x' }], true)).unpicked, true);
  assert.equal(upload.stage('other', 0, 'WA=='), true);
  upload.dropUpload('other');
});

test('picker cancellation and a field replaced during the handoff never fall back to attaching bytes', async t => {
  const { upload, field, replace } = fixture(t);
  const files = [{ name: 'large', size: 99 }];
  assert.equal(upload.beginUpload(4, 'cancel', 1), true);
  field.showPicker = () => field.dispatchEvent(new Event('cancel'));
  const cancelled = await upload.upload('cancel', files, true);
  assert.equal(cancelled.success, false);
  assert.equal(cancelled.unpicked, undefined);
  assert.equal(upload.stage('cancel', 0, 'WA=='), false);
  assert.equal(upload.beginUpload(4, 'size', 1), true);
  field.showPicker = () => { field.files = [{ name: 'large', size: 98 }]; field.dispatchEvent(new Event('change')); };
  assert.equal((await upload.upload('size', files, true)).success, false);
  assert.equal(upload.beginUpload(4, 'replace', 1), true);
  field.showPicker = () => { field.files = files; replace(); field.dispatchEvent(new Event('change')); };
  assert.equal((await upload.upload('replace', files, true)).success, false);
});
