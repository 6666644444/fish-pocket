import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { runDocumentWorker } from './document-worker.mjs';

export const MAX_PPTX_BYTES = 8 * 1024 * 1024;
const script = fileURLToPath(new URL('./pptx_inspect.py', import.meta.url));

export function inspectPptx(bytes, { address, offset, limit, sourceOffset }, signal) {
  if (address !== undefined && (typeof address !== 'string' || address.length > 10)) {
    throw new Error('Use an exact PowerPoint address such as slide:0.');
  }
  return runDocumentWorker(script, bytes, { address, offset, limit, sourceOffset }, signal, 128 * 1024, MAX_PPTX_BYTES);
}

export async function editPptx(bytes, { address, version, expectedText, source }, signal) {
  const hash = (value) => createHash('sha256').update(value).digest('hex');
  if (version !== hash(bytes)) throw new Error('PowerPoint version changed; inspect it again.');
  if (typeof address !== 'string' || !/^slide:[0-9]{1,4}$/.test(address) || typeof expectedText !== 'string' ||
      !expectedText.length || typeof source !== 'string' || expectedText.length > 1024 || source.length > 1024) {
    throw new Error('Use an exact slide address and bounded text.');
  }
  const request = { action: 'edit_copy', address, version, expectedText, source };
  if (Buffer.byteLength(JSON.stringify(request)) >= 8192) throw new Error('PowerPoint edit request is too long.');
  const result = await runDocumentWorker(script, bytes, request, signal, Math.ceil(MAX_PPTX_BYTES / 3) * 4 + 1024, MAX_PPTX_BYTES);
  const payload = Buffer.from(result.content, 'base64');
  if (!payload.length || payload.length > MAX_PPTX_BYTES || payload.toString('base64') !== result.content || hash(payload) !== result.version) {
    throw new Error('PowerPoint copy failed byte verification.');
  }
  return { payload, version: result.version };
}
