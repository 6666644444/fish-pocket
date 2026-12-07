import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { runDocumentWorker } from './document-worker.mjs';

export const MAX_DOCX_BYTES = 8 * 1024 * 1024;
const script = fileURLToPath(new URL('./docx_inspect.py', import.meta.url));

export function inspectDocx(bytes, { address, offset, limit, sourceOffset }, signal) {
  if (address !== undefined && (typeof address !== 'string' || address.length > 8)) {
    throw new Error('Use an exact Word paragraph address such as p:0.');
  }
  return runDocumentWorker(script, bytes, { address, offset, limit, sourceOffset }, signal, 128 * 1024, MAX_DOCX_BYTES);
}

export async function editDocx(bytes, { address, version, expectedText, source }, signal) {
  const hash = (value) => createHash('sha256').update(value).digest('hex');
  if (!/^[a-f0-9]{64}$/.test(version ?? '') || version !== hash(bytes)) throw new Error('Word version changed; inspect it again.');
  if (typeof address !== 'string' || address.length > 8 || typeof expectedText !== 'string' ||
      typeof source !== 'string' || expectedText.length > 1024 || source.length > 1024) {
    throw new Error('Use an exact paragraph address and bounded text.');
  }
  const request = { action: 'edit_copy', address, version, expectedText, source };
  if (Buffer.byteLength(JSON.stringify(request)) >= 8192) throw new Error('Word edit request is too long.');
  const result = await runDocumentWorker(script, bytes, request, signal, Math.ceil(MAX_DOCX_BYTES / 3) * 4 + 1024, MAX_DOCX_BYTES);
  const payload = Buffer.from(result.content, 'base64');
  if (!payload.length || payload.length > MAX_DOCX_BYTES || payload.toString('base64') !== result.content || hash(payload) !== result.version) {
    throw new Error('Word copy failed byte verification.');
  }
  return { payload, version: result.version };
}
