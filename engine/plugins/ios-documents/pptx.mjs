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
