import { lstat } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { EXECUTABLE, pythonAvailable, startPython } from '../../runtime/python/index.mjs';

export const MAX_XLSX_BYTES = 8 * 1024 * 1024;
const script = fileURLToPath(new URL('./xlsx_inspect.py', import.meta.url));
const publishScript = fileURLToPath(new URL('./publish_workbook.py', import.meta.url));
const MAX_EDIT_REPLY = Math.ceil(MAX_XLSX_BYTES / 3) * 4 + 1024;
// Up to 32 pairs of formula and stored string, each capped by the reader.
const MAX_REPLY = 512 * 1024;
let busy = false;

async function runWorkbook(program, bytes, request, signal, replyLimit) {
  if (!(bytes instanceof Uint8Array) || bytes.byteLength > MAX_XLSX_BYTES) throw new Error('Workbook exceeds the local read limit.');
  if (!pythonAvailable()) throw new Error('The bundled XLSX reader is unavailable.');
  if (busy) throw new Error('Another workbook operation is running. Try again shortly.');
  const deadline = AbortSignal.timeout(20_000);
  const stopSignal = signal ? AbortSignal.any([signal, deadline]) : deadline;
  stopSignal.throwIfAborted();
  // Fixed program, app workspace independent, no path or code from the model.
  const child = startPython({ executable: EXECUTABLE, argv: ['python3', '-BIS', program], cwd: '/', env: {} });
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
        if (length > replyLimit) { stop(); throw new Error('Workbook reply exceeded its limit.'); }
        output.push(chunk);
      }
    })();
    child.stdin.write(JSON.stringify(request) + '\n');
    child.stdin.end(bytes);
    const [exit, reply] = await Promise.all([child.exited, read.then(() => ({}), (error) => { stop(); return { error }; })]);
    stopSignal.throwIfAborted();
    if (reply.error) throw reply.error;
    if (exit.code !== 0) throw new Error('The bundled XLSX reader exited without a result.');
    const response = JSON.parse(Buffer.concat(output, length).toString('utf8'));
    if (response?.ok !== true) throw new Error(response?.error || 'Workbook could not be opened.');
    return response.result;
  } catch (error) {
    stop();
    throw error;
  } finally { stopSignal.removeEventListener('abort', stop); }
}


const digest = (bytes) => createHash('sha256').update(bytes).digest('hex');

function checkAddress(sheet, address) {
  if ((sheet !== undefined && (typeof sheet !== 'string' || sheet.length > 62)) ||
      (address !== undefined && (typeof address !== 'string' || address.length > 24))) {
    throw new Error('Use a worksheet name and an A1 cell or range.');
  }
}

export async function inspectXlsx(bytes, { sheet, address }, signal) {
  checkAddress(sheet, address);
  return { ...await runWorkbook(script, bytes, { sheet, address }, signal, MAX_REPLY), version: digest(bytes) };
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
  const result = await runWorkbook(script, bytes, { action: 'edit_literal', sheet, address, version, value }, signal, MAX_EDIT_REPLY);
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
  await runWorkbook(publishScript, payload, request, undefined, MAX_REPLY);
}
