// Exercise the iOS subprocess provider through a real cordis context, the way
// bash-local and the terminal controller call it.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Context } from '@deepseek-ai/cordis';
import IosSubprocessRuntime from '../plugins/subprocess-ios/index.mjs';
import { useShellWorkers } from '../runtime/shell-pool.mjs';
import { shellPath } from '../runtime/shell-paths.mjs';
import { buildGlobCommand, buildGrepCommand } from '@deepseek-ai/dsh-tool-fs-search';

// As in the app (boot.mjs): scripts run in shell workers, not on this thread.
useShellWorkers({ log: () => {} });

async function runtime() {
  const ctx = new Context();
  ctx.plugin(IosSubprocessRuntime);
  await ctx.inject(['subprocess'], () => {});
  await new Promise((r) => setTimeout(r, 10));
  return ctx.get('subprocess');
}

const collect = { maxBytes: 1 << 20 };
const spec = (argv, cwd, extra = {}) => ({ argv, cwd, graceMs: 100, stdio: { stdin: 'ignore', stdout: collect, stderr: collect }, env: { PATH: '/bin', HOME: cwd }, ...extra });

test('bash -c runs on the real filesystem with cwd', async () => {
  const sp = await runtime();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-'));
  fs.writeFileSync(path.join(dir, 'a.txt'), 'hello\nworld\n');
  const h = sp.spawn(spec(['bash', '-c', 'grep -n world a.txt && echo made > b.txt && pwd'], dir));
  const outcome = await h.done;
  assert.equal(outcome.exitCode, 0);
  const out = h.collected.stdout.readFrom(0).text;
  assert.match(out, /2:world/);
  assert.equal(fs.readFileSync(path.join(dir, 'b.txt'), 'utf8'), 'made\n');
});

test('exit codes and stderr propagate', async () => {
  const sp = await runtime();
  const h = sp.spawn(spec(['bash', '-c', 'echo oops >&2; exit 3'], os.tmpdir()));
  assert.equal((await h.done).exitCode, 3);
  assert.match(h.collected.stderr.readFrom(0).text, /oops/);
});

test('node runs in a worker thread', async () => {
  const sp = await runtime();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-'));
  fs.writeFileSync(path.join(dir, 's.mjs'), 'console.log("args", process.argv.slice(2).join(","))');
  const h = sp.spawn(spec(['bash', '-c', 'node s.mjs x y && node -e "console.log(6*7)"'], dir));
  assert.equal((await h.done).exitCode, 0);
  const out = h.collected.stdout.readFrom(0).text;
  assert.match(out, /args x,y/);
  assert.match(out, /42/);
});

test('terminate aborts a running script', async () => {
  const sp = await runtime();
  const h = sp.spawn(spec(['bash', '-c', 'sleep 30'], os.tmpdir()));
  setTimeout(() => h.terminate(), 50);
  const outcome = await h.done;
  assert.equal(outcome.exitCode, null);
});

test('terminal keeps cwd between lines', async () => {
  const sp = await runtime();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-'));
  fs.mkdirSync(path.join(dir, 'sub'));
  const t = await sp.spawnTerminal({ argv: ['/bin/bash'], cwd: dir, rows: 24, cols: 80, terminalType: 'xterm-256color', graceMs: 100, env: { PATH: '/bin' } });
  let text = '';
  t.output.on('data', (c) => { text += c; });
  await t.write('cd sub\r');
  await new Promise((r) => setTimeout(r, 100));
  await t.write('pwd\r');
  await new Promise((r) => setTimeout(r, 100));
  assert.match(text, /\/sub\r\n/);
  await t.terminate();
});

test('terminal edits its line: arrow keys, history, tab completion', async () => {
  const sp = await runtime();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-'));
  fs.writeFileSync(path.join(dir, 'notes.txt'), 'note\n');
  const t = await sp.spawnTerminal({ argv: ['/bin/bash'], cwd: dir, rows: 24, cols: 80, terminalType: 'xterm-256color', graceMs: 100, env: { PATH: '/bin' } });
  let text = '';
  t.output.on('data', (c) => { text += c; });
  const ran = () => new Promise((r) => setTimeout(r, 100));
  // Left, then a letter: inserted before the last one.
  await t.write('echo ac\x1b[Db\r');
  await ran();
  assert.equal(text.split('\r\nabc\r\n').length, 2, text);
  // Up brings the line back.
  await t.write('\x1b[A\r');
  await ran();
  assert.equal(text.split('\r\nabc\r\n').length, 3, text);
  await t.write('cat no\t\r');
  await ran();
  assert.match(text, /cat notes\.txt [^]*\r\nnote\r\n/);
  await t.terminate();
});

test('unknown executables are reported, not crashed on', async () => {
  const sp = await runtime();
  await assert.rejects(sp.resolveExecutable('gcc'), /command not found/);
  assert.equal(await sp.resolveExecutable('bash'), '/bin/bash');
});

test('sandbox-ios confinement fences writes to the granted roots', async () => {
  const { default: IosSandboxProvider } = await import('../plugins/sandbox-ios/index.mjs');
  const ctx = new Context();
  ctx.plugin(IosSubprocessRuntime);
  ctx.plugin(IosSandboxProvider);
  await new Promise((r) => setTimeout(r, 20));
  const sp = ctx.get('subprocess');
  const ws = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-ws-')));
  const outside = fs.realpathSync(fs.mkdtempSync(path.join(os.homedir(), '.dsh-ios-out-')));
  try {
    const run = async (mode, script) => {
      const confined = await ctx.get('sandbox').confine(['bash', '-c', script], { mode, workspaceRoot: ws });
      const h = sp.spawn(spec(confined.argv, ws));
      return { outcome: await h.done, err: h.collected.stderr.readFrom(0).text, confined };
    };
    const inside = await run('workspace-write', 'echo ok > inside.txt');
    assert.equal(inside.outcome.exitCode, 0, inside.err);
    assert.equal(fs.readFileSync(path.join(ws, 'inside.txt'), 'utf8'), 'ok\n');
    const escape = await run('workspace-write', `echo no > ${JSON.stringify(`${shellPath(outside)}/x.txt`)}`);
    assert.notEqual(escape.outcome.exitCode, 0);
    assert.match(escape.err, new RegExp(escape.confined.denialSignatures[0]));
    assert.equal(fs.existsSync(path.join(outside, 'x.txt')), false);
    const ro = await run('read-only', 'cat inside.txt && pwd && echo no > again.txt');
    assert.notEqual(ro.outcome.exitCode, 0);
    // Reads (and cwd) still work under confinement; only the write is denied.
    const roOut = sp.spawn(spec((await ctx.get('sandbox').confine(['bash', '-c', 'cat inside.txt; pwd'], { mode: 'read-only', workspaceRoot: ws })).argv, ws));
    await roOut.done;
    assert.equal(roOut.collected.stdout.readFrom(0).text, `ok\n${shellPath(ws)}\n`);
    assert.equal(fs.existsSync(path.join(ws, 'again.txt')), false);
  } finally {
    fs.rmSync(outside, { recursive: true, force: true });
  }
});

test('pwd and $PWD are absolute', async () => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-')));
  const h = sp.spawn(spec(['bash', '-c', 'pwd; echo "$PWD"'], dir));
  await h.done;
  assert.equal(h.collected.stdout.readFrom(0).text, `${shellPath(dir)}\n${shellPath(dir)}\n`);
});

test('Windows shell rejects a different drive or UNC working directory', { skip: process.platform !== 'win32' && 'Windows path namespace only' }, async () => {
  const sp = await runtime();
  const other = path.resolve('/').toLowerCase().startsWith('z:') ? 'Y:' : 'Z:';
  for (const cwd of [`${other}\\folder`, '\\\\example.invalid\\share\\folder', '//example.invalid/share/folder']) {
    const h = sp.spawn(spec(['bash', '-c', 'pwd; echo wrong-root'], cwd));
    assert.equal((await h.done).exitCode, 127);
    assert.equal(h.collected.stdout.readFrom(0).text, '');
    assert.match(h.collected.stderr.readFrom(0).text, /outside the mounted host drive/);
  }
});

test('rg accepts the argv templates of dsh-tool-fs-search', async () => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-rg-')));
  fs.mkdirSync(path.join(dir, 'src'));
  fs.writeFileSync(path.join(dir, 'src/old.ts'), 'alpha\n');
  fs.utimesSync(path.join(dir, 'src/old.ts'), new Date(2020, 0, 1), new Date(2020, 0, 1));
  fs.writeFileSync(path.join(dir, 'src/new.ts'), 'beta MARKER\n');
  const run = async (args) => {
    const h = sp.spawn(spec(['/bin/rg', '--no-config', ...args], dir));
    const outcome = await h.done;
    return { code: outcome.exitCode, out: h.collected.stdout.readFrom(0).text, err: h.collected.stderr.readFrom(0).text };
  };
  const grep = await run(['--json', '--regexp=MARKER', '--', '.']);
  assert.equal(grep.code, 0, grep.err);
  const match = grep.out.split('\n').filter(Boolean).map((l) => JSON.parse(l)).find((r) => r.type === 'match');
  assert.equal(match.data.line_number, 1);
  assert.match(match.data.path.text, /new\.ts$/);
  const glob = await run(['--files', '--glob=**/*.ts', '--sort=modified', '--no-ignore', '--hidden', '--glob=!**/.git', '--', '.']);
  assert.equal(glob.code, 0, glob.err);
  assert.deepEqual(glob.out.trim().split('\n').map((f) => path.basename(f)), ['old.ts', 'new.ts']);
  assert.equal((await run(['--json', '--regexp=nothing-here', '--', '.'])).code, 1);
  // dsh-api-workspace-files (0.2.2-rc.3): the web UI's file search. It reads a failed
  // listing as "no files", so an option rg refused here would only show as an empty result.
  const listing = await run(['--files', '--sort=path', '--null', '--path-separator=/', '--hidden', '--no-ignore', '--glob=!**/.git']);
  assert.equal(listing.code, 0, listing.err);
  assert.deepEqual(listing.out.split('\0').filter(Boolean), ['src/new.ts', 'src/old.ts']);
  // Its excluded paths are plain names (any depth) and root paths; each takes its directory with it.
  for (const file of ['build/a.ts', 'src/build/b.ts', 'src/deep/dist/c.ts', 'vendor/kit/d.ts', 'src/vendor/kit/e.ts', 'src/Thumbs.db']) {
    fs.mkdirSync(path.join(dir, path.dirname(file)), { recursive: true });
    fs.writeFileSync(path.join(dir, file), 'x\n');
  }
  const pruned = await run(['--files', '--sort=path', '--null', '--path-separator=/', '--hidden', '--no-ignore', '--glob=!.git', '--glob=!build', '--glob=!dist', '--glob=!Thumbs.db', '--glob=!/vendor/kit']);
  assert.equal(pruned.code, 0, pruned.err);
  assert.deepEqual(pruned.out.split('\0').filter(Boolean), ['src/new.ts', 'src/old.ts', 'src/vendor/kit/e.ts']);
  // A search path may start with '-'; it is printed as given.
  fs.mkdirSync(path.join(dir, '-dash'));
  fs.writeFileSync(path.join(dir, '-dash/f.ts'), 'MARKER\n');
  const dashed = await run(['--json', '--regexp=MARKER', '--', '-dash']);
  assert.equal(dashed.code, 0, dashed.err);
  assert.equal(dashed.out.split('\n').filter(Boolean).map((l) => JSON.parse(l)).find((r) => r.type === 'match').data.path.text, '-dash/f.ts');
});

test("rg keeps the glob tool's version-control directories out, at any depth", async () => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-rg-')));
  for (const file of ['src/a.ts', '.git/hooks/h.ts', 'src/sub/.git/x.ts', 'src/.svn/y.ts', 'gen/g.ts', 'src/gen/deep/h.ts', 'src/gen.ts']) {
    fs.mkdirSync(path.join(dir, path.dirname(file)), { recursive: true });
    fs.writeFileSync(path.join(dir, file), 'x\n');
  }
  const run = async (args) => {
    const h = sp.spawn(spec(['/bin/rg', '--no-config', ...args], dir));
    const outcome = await h.done;
    return { code: outcome.exitCode, files: h.collected.stdout.readFrom(0).text.split('\n').filter(Boolean).sort(), err: h.collected.stderr.readFrom(0).text };
  };
  // As dsh-tool-fs-search passes them: each name, then everything under it.
  const vcs = ['.git', '.svn', '.hg', '.bzr', '.jj', '.sl'].flatMap((name) => [`--glob=!**/${name}`, `--glob=!**/${name}/**`]);
  const listed = await run(['--files', '--glob=**/*.ts', '--sort=modified', '--no-ignore', '--hidden', ...vcs]);
  assert.equal(listed.code, 0, listed.err);
  assert.deepEqual(listed.files, ['gen/g.ts', 'src/a.ts', 'src/gen.ts', 'src/gen/deep/h.ts']);
  // Everything under a directory, without the directory itself, is still left out.
  const under = await run(['--files', '--glob=**/*.ts', '--no-ignore', '--hidden', ...vcs, '--glob=!**/gen/**']);
  assert.deepEqual(under.files, ['src/a.ts', 'src/gen.ts']);
});

test("rg reads the search tools' globs and patterns as ripgrep does", async () => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-rg-')));
  // `lib` at the top is a file named like a directory the glob tool keeps open.
  for (const [file, text] of [['src/a.ts', 'MARKER\n'], ['src/b.tsx', 'marker\n'], ['src/lib/c.ts', 'Marker\n'], ['src/lib/deep/d.ts', 'MARKER\n'], ['docs/e.md', 'MARKER\n'], ['lib', 'MARKER\n'], ['f.js', 'MARKER\n']]) {
    fs.mkdirSync(path.join(dir, path.dirname(file)), { recursive: true });
    fs.writeFileSync(path.join(dir, file), text);
  }
  const run = async (args) => {
    const h = sp.spawn(spec(['/bin/rg', '--no-config', ...args], dir));
    const outcome = await h.done;
    const out = h.collected.stdout.readFrom(0).text;
    const lines = args.includes('--json')
      ? out.split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.type === 'match').map((r) => r.data.path.text)
      : out.split('\n').filter(Boolean);
    return { code: outcome.exitCode, files: [...new Set(lines)].sort(), err: h.collected.stderr.readFrom(0).text };
  };
  const glob = (input) => run(buildGlobCommand(input));
  const grep = (input) => run(buildGrepCommand(input));
  // A directory in the pattern (the tool then keeps only those directories open).
  assert.deepEqual((await glob({ pattern: 'src/*.ts' })).files, ['src/a.ts']);
  assert.deepEqual((await glob({ pattern: 'src/lib/*.ts' })).files, ['src/lib/c.ts']);
  assert.deepEqual((await glob({ pattern: 'docs/**' })).files, ['docs/e.md']);
  // `**` between directories also matches none.
  assert.deepEqual((await glob({ pattern: 'src/**/*.ts' })).files, ['src/a.ts', 'src/lib/c.ts', 'src/lib/deep/d.ts']);
  // Braces, as the grep tool's own description suggests them.
  assert.deepEqual((await glob({ pattern: '**/*.{ts,tsx}' })).files, ['src/a.ts', 'src/b.tsx', 'src/lib/c.ts', 'src/lib/deep/d.ts']);
  assert.deepEqual((await grep({ pattern: 'MARKER', include: '*.{ts,tsx}' })).files, ['src/a.ts', 'src/lib/deep/d.ts']);
  // Under an absolute path a glob with a directory is still read from the working directory.
  const absoluteDir = shellPath(dir);
  assert.deepEqual((await glob({ pattern: 'src/**/*.ts', path: absoluteDir })).files, ['a.ts', 'lib/c.ts', 'lib/deep/d.ts'].map((f) => `${absoluteDir}/src/${f}`));
  assert.deepEqual((await grep({ pattern: 'MARKER', include: 'src/**', path: absoluteDir })).files, ['a.ts', 'lib/deep/d.ts'].map((f) => `${absoluteDir}/src/${f}`));
  assert.equal((await glob({ pattern: 'lib/*.ts', path: `${absoluteDir}/src` })).code, 1);
  // The grep tool has no other way to ignore case.
  assert.deepEqual((await grep({ pattern: '(?i)marker', path: 'src' })).files, ['src/a.ts', 'src/b.tsx', 'src/lib/c.ts', 'src/lib/deep/d.ts']);
  // Scripts spell globs their own ways.
  assert.deepEqual((await run(['-l', '-g', 'docs/**', 'MARKER'])).files, ['docs/e.md']);
  assert.deepEqual((await run(['-l', '-g*.js', '--glob', '!lib', 'MARKER'])).files, ['f.js']);
  // A trailing '/' is for directories only.
  assert.equal((await run(['--files', '-g', 'lib/'])).code, 1);
});

test('rg skips a file too large for the shell to read instead of failing the search', async () => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-rg-')));
  fs.mkdirSync(path.join(dir, 'src'));
  fs.writeFileSync(path.join(dir, 'src/a.ts'), 'MARKER\n');
  // Over the 10 MB the interpreter reads: a log or a video in the workspace.
  const big = path.join(dir, 'big.log');
  fs.writeFileSync(big, 'MARKER\n');
  fs.truncateSync(big, 11 * 1024 * 1024);
  const run = async (args) => {
    const h = sp.spawn(spec(['/bin/rg', '--no-config', ...args], dir));
    const outcome = await h.done;
    return { code: outcome.exitCode, out: h.collected.stdout.readFrom(0).text, err: h.collected.stderr.readFrom(0).text };
  };
  // dsh-tool-fs-search fails the whole search on exit 2, which just-bash gives it for such a file.
  const grep = await run(['--json', '--regexp=MARKER']);
  assert.equal(grep.code, 0, grep.err);
  assert.deepEqual(grep.out.split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.type === 'match').map((r) => r.data.path.text), ['src/a.ts']);
  assert.equal(grep.err, 'rg: big.log: skipped, over 10 MB\n');
  assert.equal((await run(['--json', '--regexp=nothing-here'])).code, 1);
  // Named, it is still an error, and says why.
  const named = await run(['MARKER', '--', 'big.log']);
  assert.equal(named.code, 2);
  assert.match(named.err, /big\.log: over 10 MB.*Node or Python/);
});

test('each run starts from the interpreter\'s own state: its PATH, shopt, readonly', async (t) => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-state-')));
  for (const name of ['venv', 'other']) {
    fs.mkdirSync(path.join(dir, name, 'bin'), { recursive: true });
    fs.writeFileSync(path.join(dir, name, 'bin/tool'), `#!/bin/bash\necho ${name}\n`, { mode: 0o755 });
  }
  const run = async (script, PATH = '/bin') => {
    const h = sp.spawn(spec(['bash', '-c', script], dir, { env: { PATH, HOME: dir } }));
    await h.done;
    return h.collected.stdout.readFrom(0).text + h.collected.stderr.readFrom(0).text;
  };
  // Sequential runs share one worker and one interpreter, as conversations do.
  const executable = fs.statSync(path.join(dir, 'venv/bin/tool')).mode & 0o111;
  await t.test('shell resolves executable scripts on the caller PATH', { skip: !executable && process.platform === 'win32' && 'host cannot store POSIX execute bits' }, async () => {
    assert.equal(await run('tool', `/bin:${shellPath(dir)}/venv/bin`), 'venv\n');
    assert.equal(await run('tool', `/bin:${shellPath(dir)}/other/bin`), 'other\n');
  });
  assert.equal(await run('shopt -s nullglob; readonly R=1; echo set'), 'set\n');
  assert.equal(await run('echo [*.none]; R=2; echo "$R"'), '[*.none]\n2\n');
});

test('nested shells and node see the environment the caller passed', async () => {
  const sp = await runtime();
  const h = sp.spawn(spec(['bash', '-c', 'sh -c \'echo "[$IOS_PASSED]"\'; node -e "console.log(process.env.IOS_PASSED)"; X=1; sh -c \'echo "[$X]"\''], os.tmpdir(), { env: { PATH: '/bin', HOME: os.tmpdir(), IOS_PASSED: 'yes' } }));
  assert.equal((await h.done).exitCode, 0, h.collected.stderr.readFrom(0).text);
  assert.equal(h.collected.stdout.readFrom(0).text, '[yes]\nyes\n[]\n');
});

test('rg takes Claude Code Grep argv: --max-columns, ripgrep case rules', async () => {
  const sp = await runtime();
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-rg-')));
  fs.writeFileSync(path.join(dir, 'a.txt'), `beta needle\nNeedle upper\n${'x'.repeat(40)} needle\n`);
  const run = async (args) => {
    const h = sp.spawn(spec(['/bin/rg', ...args], dir));
    const outcome = await h.done;
    return { code: outcome.exitCode, out: h.collected.stdout.readFrom(0).text, err: h.collected.stderr.readFrom(0).text };
  };
  const root = shellPath(dir);
  const grep = await run(['--hidden', '--glob', '!.git', '--max-columns', '30', '-n', 'needle', root]);
  assert.equal(grep.code, 0, grep.err);
  assert.deepEqual(grep.out.trim().split('\n').map((l) => l.slice(root.length + 1)), ['a.txt:1:beta needle', 'a.txt:3:[Omitted long line]']);
  assert.equal((await run(['-i', '-c', 'needle', root])).out.trim(), `${root}/a.txt:3`);
  assert.equal((await run(['-l', '--max-columns=5', 'needle', root])).out.trim(), `${root}/a.txt`);
});

test('/dev/null works confined and unconfined; **/ globs match at the root', async () => {
  const sp = await runtime();
  const { default: IosSandboxProvider } = await import('../plugins/sandbox-ios/index.mjs');
  const ctx = new Context();
  ctx.plugin(IosSandboxProvider);
  await new Promise((r) => setTimeout(r, 20));
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-dev-')));
  fs.writeFileSync(path.join(dir, 'a.txt'), 'x\n');
  fs.mkdirSync(path.join(dir, 'src'));
  fs.writeFileSync(path.join(dir, 'src/b.txt'), 'y\n');
  const script = 'echo hi > /dev/null; ls nope 2>/dev/null; cat /dev/null; echo ok';
  for (const argv of [['bash', '-c', script], (await ctx.get('sandbox').confine(['bash', '-c', script], { mode: 'workspace-write', workspaceRoot: dir })).argv]) {
    const h = sp.spawn(spec(argv, dir));
    await h.done;
    assert.equal(h.collected.stdout.readFrom(0).text, 'ok\n', h.collected.stderr.readFrom(0).text);
  }
  const g = sp.spawn(spec(['/bin/rg', '--no-config', '--files', '--glob=**/*.txt', '--', '.'], dir));
  await g.done;
  assert.deepEqual(g.collected.stdout.readFrom(0).text.trim().split('\n').map((f) => f.replace(/^\.\//, '')).sort(), ['a.txt', 'src/b.txt']);
});

test('a running command leaves direct eval in the engine alone', async () => {
  const sp = await runtime();
  const h = sp.spawn(spec(['bash', '-c', 'sleep 1'], os.tmpdir()));
  await new Promise((r) => setTimeout(r, 200));
  // cordis evaluates plugin `disabled` expressions like this, on this thread.
  const ctx = 42;
  assert.equal(eval('ctx'), 42);
  await h.done;
});

test('a spawn adds to the parent environment: the bash tool passes only its overrides', async () => {
  const sp = await runtime();
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-parent-env-'));
  const inheritedHome = process.env.HOME;
  process.env.IOS_TEST_INHERITED = 'yes';
  process.env.HOME = cwd;
  try {
    const h = sp.spawn(spec(['bash', '-c', 'echo "$IOS_TEST_INHERITED $HOME $TERM"; echo ~'], cwd, { env: { TERM: 'dumb' } }));
    assert.equal((await h.done).exitCode, 0);
    assert.equal(h.collected.stdout.readFrom(0).text, `yes ${cwd} dumb\n${cwd}\n`);
  } finally {
    if (inheritedHome === undefined) delete process.env.HOME;
    else process.env.HOME = inheritedHome;
    delete process.env.IOS_TEST_INHERITED;
    fs.rmdirSync(cwd);
  }
});

test('what the app passes the agent reaches its commands; dsh\'s own DSH_ variables do not', async () => {
  const sp = await runtime();
  process.env.FISH_POCKET_URL_SCHEME = 'dsh-test';
  process.env.DSH_IOS_TEST_PRIVATE = 'hidden';
  try {
    const h = sp.spawn(spec(['bash', '-c', 'echo "${FISH_POCKET_URL_SCHEME:-none} ${DSH_IOS_TEST_PRIVATE:-none}"'], os.tmpdir()));
    assert.equal((await h.done).exitCode, 0);
    assert.equal(h.collected.stdout.readFrom(0).text, 'dsh-test none\n');
  } finally {
    delete process.env.FISH_POCKET_URL_SCHEME;
    delete process.env.DSH_IOS_TEST_PRIVATE;
  }
});
