import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { EXECUTABLE, pythonAvailable, startPython } from '../../runtime/python/index.mjs';

export const MAX_XLSX_BYTES = 8 * 1024 * 1024;
const script = fileURLToPath(new URL('./xlsx_inspect.py', import.meta.url));
const MAX_REPLY = 256 * 1024;
let busy = false;

export async function inspectXlsx(bytes, { sheet, address }, signal) {
  if (!(bytes instanceof Uint8Array) || bytes.byteLength > MAX_XLSX_BYTES) throw new Error('Workbook exceeds the local read limit.');
  if (!pythonAvailable()) throw new Error('The bundled XLSX reader is unavailable.');
  if (busy) throw new Error('Another workbook is being inspected. Try again shortly.');
  if ((sheet !== undefined && (typeof sheet !== 'string' || sheet.length > 62)) ||
      (address !== undefined && (typeof address !== 'string' || address.length > 24))) {
    throw new Error('Use a worksheet name and an A1 cell or range.');
  }
  const deadline = AbortSignal.timeout(20_000);
  const stopSignal = signal ? AbortSignal.any([signal, deadline]) : deadline;
  stopSignal.throwIfAborted();
  // Fixed program, app workspace independent, no path or code from the model.
  const child = startPython({ executable: EXECUTABLE, argv: ['python3', '-BIS', script], cwd: '/', env: {} });
  busy = true;
  // A deadline can release the caller before native Python actually exits. Do
  // not queue another workbook until that worker really finishes.
  void child.terminated.then(() => { busy = false; });
  let stopped = false;
  const stop = () => { if (!stopped) { stopped = true; child.kill('SIGTERM'); } };
  stopSignal.addEventListener('abort', stop, { once: true });
  let length = 0;
  const output = [];
  try {
    child.stderr.resume();
    const read = (async () => {
      for await (const chunk of child.stdout) {
        length += chunk.length;
        if (length > MAX_REPLY) { stop(); throw new Error('Workbook reply exceeded its limit.'); }
        output.push(chunk);
      }
    })();
    child.stdin.write(JSON.stringify({ sheet, address }) + '\n');
    child.stdin.end(bytes);
    const [exit, reply] = await Promise.all([child.exited, read.then(() => ({}), (error) => { stop(); return { error }; })]);
    stopSignal.throwIfAborted();
    if (reply.error) throw reply.error;
    if (exit.code !== 0) throw new Error('The bundled XLSX reader exited without a result.');
    const response = JSON.parse(Buffer.concat(output, length).toString('utf8'));
    if (response?.ok !== true) throw new Error(response?.error || 'Workbook could not be opened.');
    return { version: createHash('sha256').update(bytes).digest('hex'), ...response.result };
  } catch (error) {
    stop();
    throw error;
  } finally { stopSignal.removeEventListener('abort', stop); }
}
