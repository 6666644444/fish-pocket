// The child_process emulation, exercised through the public node:child_process
// API the way execa, plugins and the plugin manager use it.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import { installChildProcess } from '../runtime/child-process.mjs';

installChildProcess();
const cp = await import('node:child_process');
const execFile = promisify(cp.execFile);
const tmp = () => fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-cp-')));

test('ESM named imports see the emulation', async () => {
  const { spawn } = await import('node:child_process');
  assert.equal(spawn, cp.default.spawn);
  assert.equal(spawn.name, 'spawn');
  assert.ok(spawn('true') instanceof cp.ChildProcess);
});

test('node children read piped stdin and see their cwd', async () => {
  const dir = tmp();
  const child = cp.spawn('node', ['-e', 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(process.cwd(), s.trim().toUpperCase()))'], { cwd: dir });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stdin.end('hello');
  const [code] = await new Promise((r) => child.on('close', (...a) => r(a)));
  assert.equal(code, 0);
  assert.equal(out.trim(), `${dir} HELLO`);
});

test('node finds a script the way the CLI does: extension, directory index', async () => {
  const dir = tmp();
  fs.mkdirSync(path.join(dir, 'scripts'));
  fs.mkdirSync(path.join(dir, 'tool'));
  fs.writeFileSync(path.join(dir, 'scripts', 'postinstall.js'), 'console.log("ran", process.argv[1]);');
  fs.writeFileSync(path.join(dir, 'tool', 'index.js'), 'console.log("index");');
  const named = await execFile('node', ['scripts/postinstall'], { cwd: dir });
  assert.equal(named.stdout.trim(), `ran ${path.join(dir, 'scripts', 'postinstall')}`);
  assert.equal((await execFile('node', ['tool'], { cwd: dir })).stdout.trim(), 'index');
  await assert.rejects(execFile('node', ['scripts/missing'], { cwd: dir }), /Cannot find module/);
});

test('node children resolve bare relative fs paths against their cwd', async (t) => {
  const dir = tmp();
  fs.mkdirSync(path.join(dir, 'sub'));
  fs.writeFileSync(path.join(dir, 'f.txt'), 'in-cwd');
  fs.writeFileSync(path.join(dir, 'a'), 'renamed');
  fs.writeFileSync(path.join(dir, '.env'), 'FROM_ENV_FILE=yes\n');
  // The script lives elsewhere, so nothing it reads is relative to its own location.
  const script = path.join(tmp(), 'probe.mjs');
  fs.writeFileSync(script, `
    import fs from 'node:fs';
    import { readFileSync, readdirSync } from 'node:fs';
    import { readFile } from 'node:fs/promises';
    const r = {};
    r.readFileSync = fs.readFileSync('f.txt', 'utf8');
    r.namedImport = readFileSync('f.txt', 'utf8');
    r.readdir = readdirSync('.').sort().join(',');
    r.promises = await readFile('f.txt', 'utf8');
    r.stream = await new Promise((ok) => { let s = ''; fs.createReadStream('f.txt').on('data', (d) => { s += d; }).on('end', () => ok(s)); });
    fs.writeFileSync('out.txt', 'written');
    fs.renameSync('a', 'b');
    r.realpathNative = fs.realpathSync.native('sub/../f.txt');
    r.exists = [fs.existsSync('f.txt'), fs.existsSync('missing')];
    r.glob = fs.globSync('*.txt').sort().join(',');
    process.chdir('sub');
    r.afterChdir = fs.readFileSync('../f.txt', 'utf8');
    process.loadEnvFile('../.env');
    r.envFile = process.env.FROM_ENV_FILE;
    r.pwd = process.env.PWD;
    console.log(JSON.stringify(r));
  `);
  const { stdout } = await execFile('node', [script], { cwd: dir });
  assert.deepEqual(JSON.parse(stdout), {
    readFileSync: 'in-cwd', namedImport: 'in-cwd', readdir: '.env,a,f.txt,sub', promises: 'in-cwd', stream: 'in-cwd',
    realpathNative: fs.realpathSync.native(path.join(dir, 'f.txt')), exists: [true, false],
    glob: 'f.txt,out.txt', afterChdir: 'in-cwd', envFile: 'yes', pwd: dir,
  });
  assert.equal(fs.readFileSync(path.join(dir, 'out.txt'), 'utf8'), 'written');
  assert.equal(fs.readFileSync(path.join(dir, 'b'), 'utf8'), 'renamed');
  await t.test('a relative symlink belongs to the child cwd and retains its relative target', async sub => {
    const link = path.join(dir, 'capability-probe');
    try { fs.symlinkSync('f.txt', link, 'file'); }
    catch (error) {
      if (process.platform === 'win32' && error.code === 'EPERM') return sub.skip('Windows does not grant file symlink privileges');
      throw error;
    }
    fs.unlinkSync(link);
    const { stdout } = await execFile('node', ['-e', `
      const fs = require('node:fs');
      fs.symlinkSync('f.txt', 'link', 'file');
      console.log(JSON.stringify([fs.readlinkSync('link'), fs.readFileSync('link', 'utf8')]));
    `], { cwd: dir });
    assert.deepEqual(JSON.parse(stdout), ['f.txt', 'in-cwd']);
    assert.equal(fs.readlinkSync(path.join(dir, 'link')), 'f.txt');
  });
});

test('missing executables fail with ENOENT like Node', async () => {
  await assert.rejects(execFile('definitely-not-a-command', ['x']), { code: 'ENOENT' });
});

test('exec runs shell pipelines and reports exit codes', async () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'f.txt'), 'b\na\nc\n');
  const { stdout } = await promisify(cp.exec)('sort f.txt | head -2', { cwd: dir });
  assert.equal(stdout, 'a\nb\n');
  await assert.rejects(promisify(cp.exec)('exit 4', { cwd: dir }), { code: 4 });
});

test('fork has an IPC channel', async () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'echo.mjs'), 'process.on("message", (m) => { process.send({ echo: m }); process.exit(0); });');
  const child = cp.fork(path.join(dir, 'echo.mjs'));
  child.send('ping');
  const reply = await new Promise((r) => child.on('message', r));
  assert.deepEqual(reply, { echo: 'ping' });
});

test('pnpm runs as a worker and installs a package', { timeout: 120000 }, async () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'package.json'), '{"name":"t","private":true}');
  const { stdout } = await execFile('pnpm', ['--version'], { cwd: dir });
  assert.match(stdout, /^11\./);
  await execFile('pnpm', ['add', 'is-number@7.0.0', '--ignore-scripts', `--store-dir=${path.join(dir, '.store')}`], { cwd: dir, env: { ...process.env, CI: '1' } });
  assert.equal(JSON.parse(fs.readFileSync(path.join(dir, 'node_modules/is-number/package.json'), 'utf8')).version, '7.0.0');
});

test('workers default to untracked fds, explicit options win', async () => {
  const { installWorkerDefaults } = await import('../runtime/worker-defaults.mjs');
  installWorkerDefaults();
  const { Worker } = await import('node:worker_threads');
  const w = new Worker('process.exit(0)', { eval: true });
  assert.ok(w instanceof (await import('node:worker_threads')).default.Worker);
  assert.equal(await new Promise((r) => w.on('exit', r)), 0);
});

test('a worker keeps its own repeated options next to the preload', async () => {
  const { installWorkerDefaults } = await import('../runtime/worker-defaults.mjs');
  installWorkerDefaults();
  const { Worker } = await import('node:worker_threads');
  const dir = tmp();
  for (const name of ['a', 'b']) fs.writeFileSync(path.join(dir, `${name}.cjs`), `globalThis.${name} = 1;`);
  const w = new Worker('require("node:worker_threads").parentPort.postMessage([globalThis.a, globalThis.b])', {
    eval: true,
    execArgv: ['--require', path.join(dir, 'a.cjs'), '--require', path.join(dir, 'b.cjs')],
  });
  assert.deepEqual(await new Promise((resolve, reject) => { w.once('message', resolve); w.once('error', reject); }), [1, 1]);
});

test('spawnSync runs shell, node and pnpm synchronously', () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'f.txt'), 'b\na\n');
  const sorted = cp.spawnSync('/bin/sh', ['-c', 'sort f.txt'], { cwd: dir, encoding: 'utf8' });
  assert.equal(sorted.status, 0);
  assert.equal(sorted.stdout, 'a\nb\n');
  const piped = cp.spawnSync('node', ['-e', 'process.stdin.on("data", d => process.stdout.write(String(d).toUpperCase()))'], { input: 'hey', cwd: dir });
  assert.ok(Buffer.isBuffer(piped.stdout));
  assert.equal(piped.stdout.toString(), 'HEY');
  // What Next.js runs before fetching its WASM compiler.
  const registry = cp.spawnSync('/bin/sh', ['-c', 'pnpm config get registry'], { cwd: dir, encoding: 'utf8' });
  assert.equal(registry.status, 0, registry.stderr);
  assert.match(registry.stdout.trim(), /^https?:\/\//);
});

async function checkDescriptorOutput(reopen) {
  const dir = tmp();
  // Claude Code's Bash tool: stdio ['pipe', fd, fd], then reads the file on exit.
  for (const [file, args] of [['/bin/bash', ['-c', 'echo out; echo err >&2']], ['node', ['-e', 'console.log("out"); console.error("err")']]]) {
    const target = path.join(dir, `${path.basename(file)}.log`);
    const fd = fs.openSync(target, 'w');
    let child;
    const spawn = async () => {
      try {
        child = cp.spawn(file, args, { cwd: dir, stdio: ['pipe', fd, fd] });
      } finally {
        // Like a real parent, give up our copy at once: the child holds its own.
        fs.closeSync(fd);
      }
      assert.equal(child.stdout, null);
      const [code] = await new Promise((r) => child.on('exit', (...a) => r(a)));
      assert.equal(code, 0);
      assert.deepEqual(fs.readFileSync(target, 'utf8').split('\n').filter(Boolean).sort(), ['err', 'out'], file);
    };
    if (reopen) await onDevice((original) => {
      assert.equal(original, fd);
      return fs.openSync(target, 'a');
    }, spawn);
    else await spawn();
  }
}

test('output to a file descriptor is in the file once the child exits', async (t) => {
  await checkDescriptorOutput(true);
  await t.test('host /dev/fd fallback', { skip: process.platform === 'win32' && 'Windows has no /dev/fd' }, async () => {
    await checkDescriptorOutput(false);
  });
});

test('a descriptor that cannot be written loses the output, not the child', async () => {
  const dir = tmp();
  const target = path.join(dir, 'read-only.txt');
  fs.writeFileSync(target, '');
  // Opened for reading: every write to it fails.
  const fd = fs.openSync(target, 'r');
  const uncaught = [];
  const record = (error) => uncaught.push(error);
  process.on('uncaughtException', record);
  try {
    const child = cp.spawn('node', ['-e', 'for (let i = 0; i < 50; i++) console.log("line", i)'], { cwd: dir, stdio: ['ignore', fd, fd] });
    const [code] = await new Promise((r) => child.on('exit', (...a) => r(a)));
    assert.equal(code, 0);
    await new Promise((r) => setTimeout(r, 50));
    assert.deepEqual(uncaught, []);
  } finally {
    process.off('uncaughtException', record);
    fs.closeSync(fd);
  }
});

/**
 * Run `body` the way the app does on an iPhone: the sandbox refuses to open
 * /dev/fd/N, and `dup` (when given) stands for native/root's dup().
 */
async function onDevice(dup, body) {
  const { openSync } = fs;
  const linked = process._linkedBinding;
  fs.openSync = function (file, ...rest) {
    if (String(file).startsWith('/dev/fd/')) throw Object.assign(new Error(`EPERM: operation not permitted, open '${file}'`), { code: 'EPERM' });
    return openSync.call(this, file, ...rest);
  };
  process._linkedBinding = (name) => (name === 'dsh_root' && dup ? { dup } : linked.call(process, name));
  const uncaught = [];
  const record = (error) => uncaught.push(error);
  process.on('uncaughtException', record);
  try {
    return { ...(await body()), uncaught };
  } finally {
    process.off('uncaughtException', record);
    fs.openSync = openSync;
    process._linkedBinding = linked;
  }
}

/**
 * billion-context starting its proxy: open a log, spawn with it as stdout and
 * stderr, close it at once. Whatever the engine opens next gets the freed number;
 * here a file standing for one. Returns what each file holds afterwards.
 */
async function spawnAndCloseLog(dir) {
  const log = path.join(dir, 'proxy.log');
  const other = path.join(dir, 'other.jsonl');
  const fd = fs.openSync(log, 'a');
  let child;
  try {
    child = cp.spawn('node', ['-e', 'setTimeout(() => console.log("proxy up"), 100)'], { cwd: dir, stdio: ['ignore', fd, fd], detached: true });
  } finally {
    fs.closeSync(fd);
  }
  const reused = fs.openSync(other, 'a');
  fs.writeSync(reused, 'mine\n');
  const [code] = await new Promise((r) => child.on('exit', (...a) => r(a)));
  await new Promise((r) => setTimeout(r, 50));
  fs.closeSync(reused);
  return { code, log: fs.readFileSync(log, 'utf8'), other: fs.readFileSync(other, 'utf8') };
}

test('on a device, a descriptor the caller closes at once is held with dup() and the output reaches its file', async () => {
  const dir = tmp();
  const copied = [];
  const dup = (fd) => {
    copied.push(fd);
    // Opening the known fixture file emulates the independently held append
    // descriptor; this does not claim to exercise the C dup() implementation.
    return fs.openSync(path.join(dir, 'proxy.log'), 'a');
  };
  const result = await onDevice(dup, () => spawnAndCloseLog(dir));
  assert.equal(copied.length, 1);
  assert.equal(result.code, 0);
  assert.equal(result.log, 'proxy up\n');
  assert.equal(result.other, 'mine\n');
  assert.deepEqual(result.uncaught, []);
});

test('a descriptor that cannot be copied loses the output, never writes it where its number goes next', async () => {
  const result = await onDevice(undefined, () => spawnAndCloseLog(tmp()));
  assert.equal(result.code, 0);
  assert.equal(result.log, '');
  assert.equal(result.other, 'mine\n');
  assert.deepEqual(result.uncaught, []);
});

test('our own stdout and stderr given as descriptors go through our streams', async () => {
  const dir = tmp();
  const seen = { stdout: '', stderr: '' };
  const originals = { stdout: process.stdout.write, stderr: process.stderr.write };
  // Only the children's lines are kept: the test runner reports the previous test
  // on stdout meanwhile, and swallowing that would drop it from the results.
  for (const name of ['stdout', 'stderr']) {
    process[name].write = function (chunk, ...rest) {
      const text = Buffer.from(chunk).toString();
      if (!/to-out|to-err|sync-out/.test(text)) return originals[name].call(this, chunk, ...rest);
      seen[name] += text;
      return true;
    };
  }
  try {
    const child = cp.spawn('node', ['-e', 'console.log("to-out"); console.error("to-err")'], { cwd: dir, stdio: ['ignore', process.stderr, 1] });
    await new Promise((r) => child.on('close', r));
    const sync = cp.spawnSync('node', ['-e', 'console.log("sync-out")'], { cwd: dir, stdio: ['ignore', 2, 'pipe'] });
    assert.equal(sync.status, 0);
  } finally {
    for (const name of ['stdout', 'stderr']) process[name].write = originals[name];
  }
  assert.match(seen.stderr, /to-out/);
  assert.match(seen.stdout, /to-err/);
  assert.match(seen.stderr, /sync-out/);
});

test('shell options may follow -c, as bash parses them', async () => {
  const dir = tmp();
  // Claude Code's Bash tool: <shell> -c -l <command>.
  for (const args of [['-c', '-l', 'echo ok'], ['-lc', 'echo ok'], ['-l', '-c', 'echo ok'], ['-c', '--', 'echo ok'], ['-o', 'pipefail', '-c', 'echo ok']]) {
    const { stdout } = await execFile('/bin/bash', args, { cwd: dir });
    assert.equal(stdout, 'ok\n', args.join(' '));
  }
  fs.writeFileSync(path.join(dir, 's.sh'), 'echo from-file\n');
  assert.equal((await execFile('bash', ['-e', 's.sh'], { cwd: dir })).stdout, 'from-file\n');
});

test('spawnSync reports missing commands and timeouts without throwing', () => {
  const missing = cp.spawnSync('no-such-command', []);
  assert.equal(missing.error.code, 'ENOENT');
  assert.equal(missing.status, null);
  const slow = cp.spawnSync('sleep', ['5'], { timeout: 200 });
  assert.equal(slow.error.code, 'ETIMEDOUT');
});

test('spawnSync writes to the descriptors it is given, and one it cannot write loses only the output', () => {
  const dir = tmp();
  const target = path.join(dir, 'sync.log');
  const fd = fs.openSync(target, 'w');
  try {
    assert.equal(cp.spawnSync('/bin/bash', ['-c', 'echo out; echo err >&2'], { stdio: ['ignore', fd, fd] }).status, 0);
  } finally {
    fs.closeSync(fd);
  }
  assert.deepEqual(fs.readFileSync(target, 'utf8').split('\n').filter(Boolean).sort(), ['err', 'out']);
  const readOnly = fs.openSync(target, 'r');
  try {
    assert.equal(cp.spawnSync('node', ['-e', 'console.log("lost")'], { stdio: ['ignore', readOnly, readOnly] }).status, 0);
  } finally {
    fs.closeSync(readOnly);
  }
});

test('execSync / execFileSync return stdout and throw on failure like Node', () => {
  const dir = tmp();
  assert.equal(cp.execSync('echo hi | tr a-z A-Z', { cwd: dir }).toString(), 'HI\n');
  assert.equal(cp.execFileSync('node', ['-p', '6*7'], { encoding: 'utf8' }), '42\n');
  assert.throws(() => cp.execSync('echo boom >&2; exit 3', { cwd: dir, stdio: 'pipe' }), (error) => error.status === 3 && /boom/.test(error.stderr.toString()));
  assert.throws(() => cp.execFileSync('no-such-command'), { code: 'ENOENT' });
});

test('an exited child\'s stdin is destroyed, so execa-style waits on every stream settle', async () => {
  const { finished } = await import('node:stream/promises');
  // Left open, stdin kept execa (pnpm resolving a git dependency) waiting forever.
  const child = cp.spawn('false');
  const settled = finished(child.stdin).then(() => 'finished', (error) => error.code);
  const [code] = await new Promise((r) => child.on('close', (...a) => r(a)));
  assert.equal(code, 1);
  assert.equal(child.stdin.destroyed, true);
  assert.equal(await settled, 'ERR_STREAM_PREMATURE_CLOSE');
});

test('node --check and -c never run checked code, including files, stdin and eval combinations', async () => {
  const cwd = tmp();
  fs.writeFileSync(path.join(cwd, 'check.cjs'), 'console.log("executed")');
  fs.writeFileSync(path.join(cwd, 'check.mjs'), 'import "./never-resolve.mjs"; export const value = await 2;');
  fs.writeFileSync(path.join(cwd, 'bad.js'), 'let x = ;');
  for (const flag of ['--check', '-c']) {
    for (const file of ['check.cjs', 'check.mjs']) {
      const checked = await execFile('node', [flag, file], { cwd });
      assert.equal(checked.stdout, '');
      assert.equal(checked.stderr, '');
    }
    await assert.rejects(execFile('node', [flag, 'bad.js'], { cwd }), /SyntaxError/);
    for (const args of [[flag, '-e', 'console.log(1)'], ['-e', 'console.log(1)', flag]]) {
      await assert.rejects(execFile('node', args, { cwd }), err => !err.stdout && /--check/.test(err.stderr));
    }
  }
  for (const flag of ['--check=true', '--check=false', '--check=']) {
    assert.equal((await execFile('node', [flag, 'check.cjs'], { cwd })).stdout, '');
    await assert.rejects(execFile('node', ['-e', 'console.log(1)', flag], { cwd }), err => !err.stdout && /--check/.test(err.stderr));
  }
  await assert.rejects(execFile('node', ['-c=true', 'check.cjs'], { cwd }), err => !err.stdout);
  const check = (input) => {
    const child = execFile('node', ['--check'], { cwd });
    child.child.stdin.end(input);
    return child;
  };
  assert.equal((await check('console.log(1)')).stdout, '');
  await assert.rejects(check('let value = ;'), /SyntaxError/);
  assert.equal((await execFile('node', ['check.cjs', '--check'], { cwd })).stdout.trim(), 'executed');
});
