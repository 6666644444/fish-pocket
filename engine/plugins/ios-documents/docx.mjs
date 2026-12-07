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
