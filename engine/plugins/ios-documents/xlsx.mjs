import { lstat } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { runDocumentWorker } from './document-worker.mjs';

export const MAX_XLSX_BYTES = 8 * 1024 * 1024;
const script = fileURLToPath(new URL('./xlsx_inspect.py', import.meta.url));
const publishScript = fileURLToPath(new URL('./publish_workbook.py', import.meta.url));
const MAX_EDIT_REPLY = Math.ceil(MAX_XLSX_BYTES / 3) * 4 + 1024;
// Up to 32 pairs of formula and stored string, each capped by the reader.
const MAX_REPLY = 512 * 1024;


const digest = (bytes) => createHash('sha256').update(bytes).digest('hex');

function checkAddress(sheet, address) {
  if ((sheet !== undefined && (typeof sheet !== 'string' || sheet.length > 62)) ||
      (address !== undefined && (typeof address !== 'string' || address.length > 24))) {
    throw new Error('Use a worksheet name and an A1 cell or range.');
  }
}

export async function inspectXlsx(bytes, { sheet, address }, signal) {
  checkAddress(sheet, address);
  return { ...await runDocumentWorker(script, bytes, { sheet, address }, signal, MAX_REPLY, MAX_XLSX_BYTES), version: digest(bytes) };
}

export async function editXlsx(bytes, { sheet, address, version, value }, signal) {
  checkAddress(sheet, address);
  if (!(bytes instanceof Uint8Array) || bytes.byteLength > MAX_XLSX_BYTES) throw new Error('Workbook exceeds the local read limit.');
  if (typeof version !== 'string' || !/^[0-9a-f]{64}$/.test(version) || version !== digest(bytes)) {
    throw new Error('Workbook version changed; inspect it again before editing.');
  }
  if (!(typeof value === 'string' && value.length <= 1024 || typeof value === 'boolean' || Number.isFinite(value))) {
    throw new Error('Use a text, boolean or finite number value.');
  }
  const result = await runDocumentWorker(script, bytes, { action: 'edit_literal', sheet, address, version, value }, signal, MAX_EDIT_REPLY, MAX_XLSX_BYTES);
  const payload = Buffer.from(result.content, 'base64');
  if (!payload.length || payload.length > MAX_XLSX_BYTES || payload.toString('base64') !== result.content || digest(payload) !== result.version) {
    throw new Error('Workbook copy failed byte verification.');
  }
  return { payload, version: result.version };
}

export async function publishXlsx(root, output, { payload, version }, validate, signal) {
  const info = await lstat(root, { bigint: true });
  if (!info.isDirectory()) throw new Error('The workspace must be a regular directory.');
  const request = { root, output, version, identity: [String(info.dev), String(info.ino)] };
  if (Buffer.byteLength(JSON.stringify(request), 'utf8') >= 8192) throw new Error('Workbook destination is too long.');
  await validate();
  signal?.throwIfAborted();
  // Once publication starts, let it acknowledge its result rather than
  // reporting cancellation after the create-only link has succeeded.
  await runDocumentWorker(publishScript, payload, request, undefined, MAX_REPLY, MAX_XLSX_BYTES);
}
