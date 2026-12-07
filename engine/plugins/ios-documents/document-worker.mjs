import { EXECUTABLE, pythonAvailable, startPython } from '../../runtime/python/index.mjs';

let busy = false;

export async function runDocumentWorker(program, bytes, request, signal, replyLimit, inputLimit) {
  if (!(bytes instanceof Uint8Array) || bytes.byteLength > inputLimit) throw new Error('Document exceeds the local read limit.');
  if (!pythonAvailable()) throw new Error('The bundled document reader is unavailable.');
  if (busy) throw new Error('Another document operation is running. Try again shortly.');
  const deadline = AbortSignal.timeout(20_000);
  const stopSignal = signal ? AbortSignal.any([signal, deadline]) : deadline;
  stopSignal.throwIfAborted();
  // Fixed program, app workspace independent, no path or code from the model.
  const child = startPython({ executable: EXECUTABLE, argv: ['python3', '-BIS', program], cwd: '/', env: {} });
  busy = true;
  // A deadline can release the caller before native Python actually exits. Do
  // not queue another document until that worker really finishes.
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
        if (length > replyLimit) { stop(); throw new Error('Document reply exceeded its limit.'); }
        output.push(chunk);
      }
    })();
    child.stdin.write(JSON.stringify(request) + '\n');
    child.stdin.end(bytes);
    const [exit, reply] = await Promise.all([child.exited, read.then(() => ({}), (error) => { stop(); return { error }; })]);
    stopSignal.throwIfAborted();
    if (reply.error) throw reply.error;
    if (exit.code !== 0) throw new Error('The bundled document reader exited without a result.');
    const response = JSON.parse(Buffer.concat(output, length).toString('utf8'));
    if (response?.ok !== true) throw new Error(response?.error || 'Document could not be opened.');
    return response.result;
  } catch (error) {
    stop();
    throw error;
  } finally { stopSignal.removeEventListener('abort', stop); }
}
