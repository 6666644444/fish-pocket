// The just-bash interpreter itself, with what it needs from us that is plain
// JavaScript: the filesystem view (and its confinement), rg's ripgrep
// compatibility and `trap`. Nothing here reaches the app's native addons, so a
// shell worker (shell-worker.mjs) loads it without them; the commands that do
// need the engine are added by the caller (shell.mjs).
import path from 'node:path';
import { Bash, InMemoryFs, MountableFs, OverlayFs, ReadWriteFs, defineCommand } from 'just-bash';
import { shellPath } from './shell-paths.mjs';

/** Keep only the outermost of nested roots, sorted: one key per confinement. */
export function normalizeWritable(writable) {
  // Mounts cannot nest; a root inside another granted root is already covered.
  writable = writable?.map(shellPath);
  return writable?.filter((root) => !writable.some((other) => other !== root && root.startsWith(`${other}/`))).sort();
}

/** The cache key of a (normalized) confinement. */
export const writableKey = (writable) => (writable === undefined ? '*' : JSON.stringify(writable));

/** The largest file the interpreter's filesystems read (just-bash's default, named here for rg). */
const READ_LIMIT = 10 * 1024 * 1024;

/**
 * An rg result with the files over READ_LIMIT that it found under a searched
 * directory turned from errors into notes; with no other error left, an exit
 * status of 2 becomes the one for its matches. A file the caller named stays
 * an error, saying why.
 */
async function skipLargeFiles({ stdout, stderr, exitCode }, args, ctx) {
  const cwd = path.posix.resolve('/', ctx.cwd);
  let failed = false;
  const lines = [];
  for (const line of stderr.split('\n').filter(Boolean)) {
    const unread = /^rg: (.+): Unable to read file$/.exec(line);
    let size = 0;
    if (unread) {
      try { size = (await ctx.fs.stat(path.posix.resolve(cwd, unread[1]))).size; } catch { /* gone: an error as reported */ }
    }
    if (size <= READ_LIMIT) {
      lines.push(line);
      failed = true;
    } else if (args.includes(unread[1])) {
      lines.push(`rg: ${unread[1]}: over 10 MB, more than shell commands read; search it with Node or Python`);
      failed = true;
    } else {
      lines.push(`rg: ${unread[1]}: skipped, over 10 MB`);
    }
  }
  const matched = args.includes('--json') ? stdout.includes('"type":"match"') : stdout.length > 0;
  return { stderr: lines.map((line) => `${line}\n`).join(''), exitCode: exitCode !== 2 || failed ? exitCode : matched ? 0 : 1 };
}

/** Where the character class opening at `start` closes (its `]`), or -1. */
function classEnd(glob, start) {
  let i = start + 1;
  if (glob[i] === '!' || glob[i] === '^') i++;
  if (glob[i] === ']') i++;
  while (i < glob.length && glob[i] !== ']') i++;
  return i < glob.length ? i : -1;
}

/**
 * The alternatives of a glob's braces, nested ones too: `*.{ts,tsx}` is
 * `*.ts` and `*.tsx`. Escaped characters stay escaped; a brace that is never
 * closed is a plain character. At most 64.
 */
function braces(glob) {
  let depth = 0;
  let open = -1;
  let commas = [];
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    if (c === '\\') { i++; continue; }
    if (c === '[') {
      const close = classEnd(glob, i);
      if (close > 0) { i = close; continue; }
    }
    if (c === '{') {
      if (depth++ === 0) { open = i; commas = []; }
    } else if (c === '}' && depth > 0 && --depth === 0) {
      const parts = [...commas, i].map((stop, k) => glob.slice(k === 0 ? open + 1 : commas[k - 1] + 1, stop));
      const out = [];
      for (const part of parts) {
        for (const alternative of braces(`${glob.slice(0, open)}${part}${glob.slice(i + 1)}`)) {
          if (out.push(alternative) === 64) return out;
        }
      }
      return out;
    } else if (c === ',' && depth === 1) {
      commas.push(i);
    }
  }
  return [glob];
}

/**
 * A glob in each form that matches what ripgrep's `**` does: as the first
 * directory of a glob, or one inside it, `**` also matches no directory at
 * all, where just-bash wants one. Without '/', a glob is matched against the
 * name at any depth, which is all a leading `**` directory adds.
 */
function zeroDirectories(glob) {
  if (glob.startsWith('**/') && glob.length > 3) {
    const rest = glob.slice(3);
    return rest.includes('/') ? [...innerDirectories(glob), ...zeroDirectories(rest)] : zeroDirectories(rest);
  }
  return innerDirectories(glob);
}

function innerDirectories(glob, from = 0) {
  const at = glob.indexOf('/**/', from);
  if (at < 0) return [glob];
  return [...innerDirectories(glob, at + 1), ...innerDirectories(`${glob.slice(0, at)}${glob.slice(at + 3)}`, at)];
}

/** A glob's escapes (`\*`) in the form just-bash reads: a one-character class. */
const unescaped = (glob) => glob.replace(/\\([\s\S])/g, (_, c) => ('*?['.includes(c) ? `[${c}]` : c));

/**
 * One ripgrep glob (.gitignore rules) as the globs just-bash's rg matches
 * the same paths with. just-bash turns a glob straight into a regular
 * expression: no braces, `**` must match a directory, and a trailing '/'
 * (directories only) is a '/' no path ends with. So braces are expanded,
 * `**` gets its no-directory forms, and a directory glob loses its '/',
 * marked `directories` for rgCommand to drop the files it then matches.
 * Unlike ripgrep it matches paths as printed, so for searches under an
 * absolute path a glob anchored to the current directory (one with a
 * '/' not at its end) gets an absolute form too.
 */
function ripgrepGlob(glob, cwd, absolute) {
  const not = glob.startsWith('!') ? '!' : '';
  const out = [];
  for (let alternative of braces(glob.slice(not.length))) {
    const directories = alternative.length > 1 && /[^\\]\/$/.test(alternative);
    if (directories) alternative = alternative.replace(/\/+$/, '');
    for (const form of zeroDirectories(alternative).map(unescaped)) {
      out.push({ glob: `${not}${form}`, directories });
      const anchored = form.startsWith('/') ? form.slice(1) : form.includes('/') && !form.startsWith('**') ? form : undefined;
      if (absolute && anchored !== undefined) {
        // just-bash reads a leading '/' as "from the root of the search", so the absolute form starts with two.
        out.push({ glob: `${not}/${cwd === '/' ? '' : cwd.replace(/[*?[]/g, (c) => `[${c}]`)}/${anchored}`, directories });
      }
    }
  }
  return out;
}

/** just-bash's rg's own reading of a glob (in its rg), for the files rgCommand drops. */
function globRegex(glob, ignoreCase) {
  let source = '^';
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    const close = c === '[' ? classEnd(glob, i) : -1;
    if (c === '*') {
      if (glob[i + 1] === '*') { source += '.*'; i++; } else source += '[^/]*';
    } else if (c === '?') {
      source += '[^/]';
    } else if (close > 0) {
      const cls = glob.slice(i, close + 1);
      source += cls.startsWith('[!') ? `[^${cls.slice(2)}` : cls;
      i = close;
    } else {
      source += c.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    }
  }
  return new RegExp(`${source}$`, ignoreCase ? 'i' : '');
}

/**
 * A `--files` listing without the files that only a directory glob (one
 * that ended in '/', see ripgrepGlob) let in: ripgrep never matches a file
 * with one. Decided the way just-bash's rg does: the last glob that matches
 * the path or its name, `--iglob`s after `--glob`s.
 */
function directoriesOnly({ stdout, exitCode }, matchers, nul) {
  const ordered = [...matchers.filter((m) => !m.iglob), ...matchers.filter((m) => m.iglob)].map((m) => {
    const not = m.glob.startsWith('!');
    const body = not ? m.glob.slice(1) : m.glob;
    return { not, directories: m.directories, rooted: body.startsWith('/'), re: globRegex(body.startsWith('/') ? body.slice(1) : body, m.ignoreCase) };
  });
  const decide = (file, skipDirectories) => {
    const relative = file.replace(/^\.\//, '');
    const name = relative.split('/').pop() || relative;
    return ordered.findLast((m) => !(skipDirectories && m.directories) && (m.rooted ? m.re.test(relative) : m.re.test(name) || m.re.test(relative)));
  };
  const separator = nul ? '\0' : '\n';
  const files = stdout.split(separator).filter(Boolean).filter((file) => {
    const by = decide(file, false);
    if (by === undefined || by.not || !by.directories) return true;
    const otherwise = decide(file, true);
    return otherwise !== undefined && !otherwise.not;
  });
  return { stdout: files.map((file) => `${file}${separator}`).join(''), exitCode: files.length > 0 || exitCode !== 0 ? exitCode : 1 };
}

/**
 * ripgrep as DSH's search tools invoke it (dsh-tool-fs-search, through
 * shims/ripgrep.mjs), and as scripts do: just-bash's rg plus what it lacks —
 * `--no-config` (it reads no config anyway), `--sort=modified` for `--files`
 * (oldest first, like ripgrep), ripgrep's globs (see ripgrepGlob),
 * `--max-columns` (Claude Code's Grep passes it), `--path-separator=/`
 * (dsh-api-workspace-files passes it for the file search; paths here use no
 * other separator), and flags like `(?i)` at the start of a pattern, which
 * it drops: the grep tool has no other way to ignore case. Its default is
 * smart case; ripgrep's is case-sensitive. A file over READ_LIMIT found
 * under a searched directory is skipped with a note, not reported as
 * unreadable: ripgrep would search it, and DSH's tools fail the whole search
 * on that exit status (2).
 */
function rgCommand() {
  return defineCommand('rg', async (args, ctx) => {
    const end = args.indexOf('--');
    let options = [];
    for (let i = 0; i < (end >= 0 ? end : args.length); i++) {
      const a = args[i];
      if (a === '--no-config' || a === '--path-separator=/') continue;
      // One spelling for a glob: --glob=x (--iglob=x).
      if ((a === '-g' || a === '--glob' || a === '--iglob') && i + 1 < (end >= 0 ? end : args.length)) options.push(`${a === '--iglob' ? '--iglob' : '--glob'}=${args[++i]}`);
      else options.push(/^-g./s.test(a) ? `--glob=${a.slice(2)}` : a);
    }
    const fixedStrings = options.some((a) => /^(-[a-zA-Z]*F[a-zA-Z]*|--fixed-strings)$/.test(a));
    const flagged = (pattern) => {
      const flags = /^\(\?([ims]+(?:-[ims]+)?|-[ims]+)\)([\s\S]+)$/.exec(pattern);
      return flags && !fixedStrings ? `(?${flags[1]}:${flags[2]})` : pattern;
    };
    options = options.map((a) => {
      const regexp = /^(--regexp=|-e)([\s\S]+)$/.exec(a);
      if (regexp) return `${regexp[1]}${flagged(regexp[2])}`;
      return a.startsWith('-') ? a : flagged(a);
    });
    const paths = end >= 0 ? args.slice(end + 1).map(flagged) : [];
    let maxColumns = 0;
    options = options.filter((a, i, all) => {
      const inline = /^--max-columns=(\d+)$/.exec(a);
      if (inline) { maxColumns = Number(inline[1]); return false; }
      if (a === '--max-columns' || a === '-M') { maxColumns = Number(all[i + 1]) || 0; all[i + 1] = undefined; return false; }
      return a !== undefined;
    });
    if (!options.some((a) => /^(-[a-zA-Z]*[isS][a-zA-Z]*|--ignore-case|--smart-case|--case-sensitive)$/.test(a))) options.unshift('--case-sensitive');
    const sortModified = options.includes('--sort=modified');
    const cwd = path.posix.resolve('/', ctx.cwd);
    // What is not an option may be a search root (or the pattern).
    const roots = [...options.filter((a) => !a.startsWith('-')), ...paths];
    // Each glob is checked for every file and directory, and each costs, `**`
    // most: the glob tool passes nineteen. Its `!**/.git/**` and the like go
    // when `!**/.git` comes after every including glob, which keeps rg out of
    // .git, unless the search starts in there.
    const lastInclude = options.findLastIndex((a) => /^--i?glob=[^!]/.test(a));
    const inExcluded = (a) => {
      const under = /^--glob=!\*\*\/([^/*?[{\\]+)\/\*\*$/.exec(a);
      return under !== null && options.lastIndexOf(`--glob=!**/${under[1]}`) > lastInclude
        && !roots.some((root) => root.split('/').includes(under[1]));
    };
    const absolute = roots.some((root) => root.startsWith('/'));
    const matchers = [];
    const globs = options.filter((a) => a !== '--sort=modified' && !inExcluded(a)).flatMap((a) => {
      const glob = /^--(i?glob)=([\s\S]*)$/.exec(a);
      if (!glob) return [a];
      return ripgrepGlob(glob[2], cwd, absolute).map((form) => {
        matchers.push({ ...form, iglob: glob[1] === 'iglob', ignoreCase: glob[1] === 'iglob' || options.includes('--glob-case-insensitive') });
        return `--${glob[1]}=${form.glob}`;
      });
    });
    let result = await ctx.origCommand([...globs, ...(paths.length > 0 ? ['--', ...paths] : [])]);
    if (result.stderr.includes(': Unable to read file')) result = { ...result, ...(await skipLargeFiles(result, args, ctx)) };
    if (options.includes('--files') && matchers.some((m) => m.directories && !m.glob.startsWith('!'))) {
      result = { ...result, ...directoriesOnly(result, matchers, options.includes('--null') || options.includes('-0')) };
    }
    const linesOut = !options.some((a) => /^(--json|--files|--files-with-matches|--files-without-match|--count|--count-matches|-[a-zA-Z]*[lLc][a-zA-Z]*)$/.test(a));
    if (maxColumns > 0 && result.exitCode === 0 && linesOut) {
      // ripgrep keeps the path:line: prefix and replaces the over-long text.
      const lines = result.stdout.split('\n').map((line) => {
        const prefix = /^(.*?[:-]\d+[:-]|[^:]*:)?/.exec(line)[0];
        return line.length - prefix.length > maxColumns ? `${prefix}[Omitted long line]` : line;
      });
      return { ...result, stdout: lines.join('\n') };
    }
    if (!sortModified || !options.includes('--files') || result.exitCode !== 0) return result;
    const files = result.stdout.split('\n').filter(Boolean);
    const mtimes = new Map();
    for (const file of files) {
      try { mtimes.set(file, (await ctx.fs.stat(path.posix.resolve(cwd, file))).mtime?.getTime?.() ?? 0); } catch { mtimes.set(file, 0); }
    }
    files.sort((a, b) => mtimes.get(a) - mtimes.get(b));
    return { ...result, stdout: files.map((f) => `${f}\n`).join('') };
  });
}

/**
 * `trap`: accepted and ignored. Nothing in the in-process world delivers
 * signals, and EXIT traps do not run — scripts that rely on them for cleanup
 * leave it undone.
 */
const trapCommand = () => defineCommand('trap', async () => ({ stdout: '', stderr: '', exitCode: 0 }));

/** The interpreter's own commands, which run wherever the interpreter does. */
export const LOCAL_COMMANDS = [rgCommand(), trapCommand()];

// just-bash's real-directory filesystems rooted at "/" return realpath()
// without the leading slash ("Users/x"), which then leaks into $PWD and pwd.
const absoluteRealpath = (Base) => class extends Base {
  async realpath(target) {
    const resolved = await super.realpath(target);
    return path.posix.resolve('/', process.platform === 'win32' ? resolved.replaceAll('\\', '/') : resolved);
  }
};
const RootReadWriteFs = absoluteRealpath(ReadWriteFs);
const RootOverlayFs = absoluteRealpath(OverlayFs);
const PosixMountableFs = absoluteRealpath(MountableFs);

/**
 * /dev for the interpreter: `null` discards writes and reads empty. just-bash
 * handles redirects to /dev/null itself, but commands that name it (`cat`,
 * `cp`, `tee`, `test -e`) go to the filesystem, and the real /dev holds device
 * files, which it refuses to write (EACCES).
 */
class DevFs extends InMemoryFs {
  constructor() { super({ '/null': '' }); }
  async writeFile(target, content, options) { if (target !== '/null') await super.writeFile(target, content, options); }
  async appendFile(target, content, options) { if (target !== '/null') await super.appendFile(target, content, options); }
}

/**
 * The interpreter's filesystem for one (normalized) confinement: `writable`
 * undefined is the whole filesystem; otherwise everything is read-only except
 * the listed roots (see sandbox-ios). /bin and /usr/bin hold just-bash's
 * command stubs, which make its commands resolvable through PATH.
 */
export function shellFs(writable) {
  const Filesystem = process.platform === 'win32' ? PosixMountableFs : MountableFs;
  return new Filesystem({
    base: writable === undefined
      ? new RootReadWriteFs({ root: '/', allowSymlinks: true, maxFileReadSize: READ_LIMIT })
      : new RootOverlayFs({ root: '/', mountPoint: '/', readOnly: true, allowSymlinks: true, maxFileReadSize: READ_LIMIT }),
    mounts: [
      { mountPoint: '/bin', filesystem: new InMemoryFs() },
      { mountPoint: '/usr/bin', filesystem: new InMemoryFs() },
      { mountPoint: '/dev', filesystem: new DevFs() },
      ...(writable ?? []).map((root) => ({ mountPoint: root, filesystem: new ReadWriteFs({ root, allowSymlinks: true, maxFileReadSize: READ_LIMIT }) })),
    ],
  });
}

/** One interpreter over shellFs(writable) with these commands besides its own. */
export function createShell(writable, customCommands) {
  // Each exec() starts from the interpreter's own state (just-bash 3.6.1):
  // what one script sets (shopt, readonly, hashed command paths) does not
  // reach the next, whichever conversation runs it.
  return new Bash({
    fs: shellFs(writable),
    customCommands,
    network: { dangerouslyAllowFullInternetAccess: true },
    executionLimitProfile: 'normal',
    // While a script runs this replaces global eval with a proxy, so any direct
    // eval sharing the thread loses its scope. cordis evaluates plugin
    // `disabled` expressions that way, and the engine failed to start with
    // `ctx is not defined` when a command overlapped it, back when scripts ran
    // on the engine's thread. It guards nothing here: the fence is the
    // filesystem, node runs outside it.
    defenseInDepth: false,
  });
}
