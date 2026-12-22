// Entry of every emulated Node child: a worker thread standing in for a
// process (iOS cannot spawn one). Workers cannot chdir, so the working
// directory is emulated per worker (worker-cwd.mjs).
import { parentPort, workerData } from 'node:worker_threads';
import { createRequire, registerHooks, syncBuiltinESMExports } from 'node:module';
import fs from 'node:fs';
import vm from 'node:vm';
import net from 'node:net';
import path from 'node:path';
import { Duplex, Readable } from 'node:stream';
import { pathToFileURL } from 'node:url';
import { installChildProcess } from './child-process.mjs';
import { emulateCwd } from './worker-cwd.mjs';
import { installWorkerDefaults } from './worker-defaults.mjs';
import { installSegmenter } from './intl-segmenter.mjs';
import { installTextDecoder } from './text-decoder.mjs';

/**
 * The file `node <script>` runs: the CLI finds it as require() does, so
 * `node scripts/postinstall` reaches postinstall.js, while import() takes a path
 * literally. A script that cannot be found is left to import() to report.
 */
function entryOf(script) {
  try { return createRequire(script).resolve(script); } catch { return script; }
}

/**
 * PTC's bootstrap opens its control channel as `new net.Socket({ fd: 7 })`.
 * A worker has no inherited descriptor, so fd 7 stands for this duplex over
 * the parent port: bytes written to it go to the provider's control stream and
 * back, one JSON message a line. Installed before the child program loads, so
 * its `import { Socket } from 'node:net'` sees the replacement.
 */
function installControlChannel() {
  const control = new Duplex({
    read() {},
    write(chunk, _encoding, callback) {
      try { parentPort.postMessage({ control: Buffer.from(chunk) }); callback(); }
      catch (error) { callback(error); }
    },
    final(callback) { try { parentPort.postMessage({ controlEnd: true }); } catch {} callback(); },
    destroy(error, callback) { try { parentPort.postMessage({ controlEnd: true }); } catch {} callback(error); },
  });
  parentPort.on('message', (data) => {
    if (data?.control !== undefined) control.push(Buffer.from(data.control));
    else if (data?.controlEnd) {
      control.push(null);
      // Nothing else will arrive on it; the channel no longer holds the thread.
      parentPort.unref();
    }
  });
  const Base = net.Socket;
  class ControlSocket extends Base {
    constructor(...args) {
      const options = args[0];
      if (options && typeof options === 'object' && options.fd === 7) return control;
      super(...args);
    }
  }
  net.Socket = ControlSocket;
  syncBuiltinESMExports();
  // Like a process's pipe, the channel is the child's reason to stay alive.
  parentPort.ref();
  return control;
}

// Explicit per-process troubleshooting only. No URL, headers, IP, or response content.
if (process.env.FIREFLY_FETCH_TRACE === '1') {
  const { channel } = await import('node:diagnostics_channel');
  const start = performance.now();
  const ids = new WeakMap();
  let next = 0;
  for (const phase of ['request:create', 'client:beforeConnect', 'client:connected', 'client:connectError',
    'client:sendHeaders', 'request:headers', 'request:trailers', 'request:error']) {
    channel('undici:' + phase).subscribe(({ request, error }) => {
      if (request && !ids.has(request)) ids.set(request, ++next);
      const code = error?.cause?.code ?? error?.code;
      const reason = typeof code === 'string' && /^(?:E[A-Z_]+|UND_ERR_[A-Z_]+|ABORT_ERR)$/.test(code) ? code : undefined;
      console.error('[fetch-trace]', JSON.stringify({ ms: Math.round(performance.now() - start),
        id: ids.get(request), phase, reason }));
    });
  }
}

/** The `type` of the package `file` is in: what the nearest package.json above it says, short of a node_modules folder. */
function packageType(file) {
  let directory = path.dirname(file);
  while (path.basename(directory) !== 'node_modules') {
    const manifest = path.join(directory, 'package.json');
    if (fs.existsSync(manifest)) return JSON.parse(fs.readFileSync(manifest, 'utf8')).type;
    if (directory === path.dirname(directory)) break;
    directory = path.dirname(directory);
  }
  return undefined;
}

/**
 * `node --check`: compile the file, or the program on stdin, and run nothing, as
 * lib/internal/main/check_syntax.js does. A file is an ES module or CommonJS by
 * its extension, then its package, then its syntax; the program on stdin is
 * CommonJS unless `--input-type` says a module. A syntax error ends the child
 * with it, and what a module imports is not looked for.
 */
async function checkSyntax({ script, code = '', inputType }) {
  const file = script === undefined ? '[stdin]' : entryOf(script);
  const source = script === undefined ? code : fs.readFileSync(file, 'utf8');
  const asCommonJS = () => vm.compileFunction(source, ['exports', 'require', 'module', '__filename', '__dirname'], { filename: file });
  // The error a module is refused with does not say where it is. vm adds the line
  // to the stack of an error that leaves a script it runs, as Node prints it.
  const asModule = () => vm.runInNewContext('compile()', { compile: () => new vm.SourceTextModule(source, { identifier: file }) });
  const type = script === undefined ? inputType : { '.mjs': 'module', '.cjs': 'commonjs' }[path.extname(file)] ?? packageType(file);
  if (type === 'module') return asModule();
  if (script === undefined || type === 'commonjs') return asCommonJS();
  // A file that does not say which it is: Node decides by what stops it from
  // compiling as CommonJS (ShouldRetryAsESM). Syntax only a module may contain
  // makes it one; an `await`, or a CommonJS name declared again, when it then
  // parses as one. Any other error is the file's.
  try {
    return asCommonJS();
  } catch (error) {
    if (moduleOnly(error)) return asModule();
    if (!MAYBE_MODULE.test(error.message)) throw error;
    try {
      return asModule();
    } catch {
      throw error;
    }
  }
}

const MODULE_ONLY = ['Cannot use import statement outside a module', "Unexpected token 'export'", "Cannot use 'import.meta' outside a module"];
const MAYBE_MODULE = /^(await is only valid in async functions and the top level bodies of modules|missing \) after argument list|Unexpected |Identifier '(__filename|__dirname|require|module|exports)' has already been declared)/;
const moduleOnly = (error) => MODULE_ONLY.some((text) => error.message.includes(text));

emulateCwd(workerData.cwd);
process.argv[1] = workerData.script ?? '[eval]';

// The parent's messages: stdin chunks and fork() IPC. The port only keeps
// this thread alive while there is a reason to wait on it — IPC is
// connected, or the script is actually reading stdin — so a script that
// never touches stdin exits when its own work is done, like a process.
let stdin;
if (workerData.stdin) {
  stdin = new Readable({ read() { parentPort.ref(); } });
  Object.defineProperty(process, 'stdin', { value: stdin, configurable: true });
}
parentPort.on('message', (data) => {
  if (data?.stdin !== undefined) stdin?.push(Buffer.from(data.stdin));
  else if (data?.stdinEnd) { stdin?.push(null); if (!workerData.ipc && !workerData.control) parentPort.unref(); }
  else if (data && 'ipc' in data) process.emit('message', data.ipc);
});
if (workerData.ipc) {
  process.send = (message, ...rest) => { parentPort.postMessage({ ipc: message }); rest.find((a) => typeof a === 'function')?.(null); return true; };
  process.connected = true;
} else if (!workerData.control) {
  parentPort.unref();
}
if (workerData.control) installControlChannel();
installSegmenter();
installTextDecoder();
// Children of this child go through the same emulation.
installWorkerDefaults();
installChildProcess();

if (workerData.inputError) throw new Error(workerData.inputError);

if (workerData.check) {
  if (workerData.script === undefined && workerData.code === undefined && stdin) {
    stdin.setEncoding('utf8');
    workerData.code = '';
    for await (const chunk of stdin) workerData.code += chunk;
  }
  await checkSyntax(workerData);
} else if (workerData.script !== undefined) {
  await import(pathToFileURL(entryOf(workerData.script)).href);
} else if (workerData.inputType === 'module') {
  // A virtual entry in the child's cwd gives Node its normal ESM resolution.
  // The scoped hook handles only this one URL inside the child isolate.
  const entry = pathToFileURL(path.join(process.cwd(), '[eval].mjs')).href + '?inline';
  const hooks = registerHooks({
    resolve(specifier, context, next) {
      if (specifier === entry) return { url: entry, format: 'module', shortCircuit: true };
      return next(specifier, context);
    },
    load(url, context, next) {
      if (url === entry) return { format: 'module', source: workerData.code, shortCircuit: true };
      return next(url, context);
    },
  });
  try {
    await import(entry);
  } finally {
    hooks.deregister();
  }
} else {
  const filename = path.join(process.cwd(), '[eval]');
  const require = createRequire(filename);
  const module = { exports: {}, require, filename, id: '[eval]' };
  // eslint-disable-next-line no-new-func
  const run = new Function('require', 'module', 'exports', '__filename', '__dirname', workerData.print ? `return (${workerData.code}\n)` : workerData.code);
  const value = await run(require, module, module.exports, filename, process.cwd());
  if (workerData.print) console.log(value);
}
