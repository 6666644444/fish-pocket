import { randomUUID } from 'node:crypto';
import { cp, lstat, mkdir, mkdtemp, readFile, readdir, realpath, rename, rm, symlink, unlink, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadProfile, resolveBundleDir } from '@deepseek-ai/dsh-app-boot';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';
import { repairChatPlugin } from './chat-plugin-repairs.mjs';

const packages = [
  'dsh-feiyu-mood',
  'dsh-memewiki',
  'dsh-fish-tone',
  'dsh-fish-tone-flavor',
  '@ssamurias/dsh-fish',
  '@kanadego/dsh-heartbeat',
];
const localModules = '.firefly-chat/node_modules';

async function exists(file) {
  try { await lstat(file); return true; } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
}

const fish = '@ssamurias/dsh-fish';
export const chatPluginStatus = new Map();

async function readManifest(dir) {
  return JSON.parse(await readFile(path.join(dir, 'package.json'), 'utf8'));
}

async function ensureLink(link, target) {
  await mkdir(path.dirname(link), { recursive: true });
  if (await exists(link)) {
    if (await realpath(link).catch(() => null) === await realpath(target)) return;
    if (!(await lstat(link)).isSymbolicLink()) throw new Error('Unexpected directory at plugin link');
    await unlink(link);
  }
  if (process.platform === 'win32') await symlink(target, link, 'junction');
  else await symlink(path.relative(path.dirname(link), target), link, 'dir');
  if (await realpath(link) !== await realpath(target)) throw new Error('Plugin link verification failed');
}

// Derive executable bytes from the immutable package, never from a previous
// build's patched text. A crash between the two renames leaves a recoverable copy.
async function installFish(source, target, { knownManaged, link }) {
  const backup = target + '.previous';
  await mkdir(path.dirname(target), { recursive: true });
  if (!await exists(target) && await exists(backup)) await rename(backup, target);
  const installed = await exists(target);
  let damagedManifest = false;
  if (installed) {
    if (!(await lstat(target)).isDirectory()) throw new Error('Unexpected Fish target');
    try {
      const manifest = await readManifest(target);
      if (manifest?.name !== fish || manifest.version !== '1.1.7') return 'user-version';
    } catch (error) {
      if (!(error instanceof SyntaxError) || !knownManaged
        || await realpath(link).catch(() => null) !== await realpath(target)) throw error;
      if (!(await lstat(path.join(target, 'package.json'))).isFile()) throw error;
      damagedManifest = true;
    }
  }
  const code = new Map();
  await repairChatPlugin(fish, source, code);
  for (const entry of await readdir(path.join(source, 'lib'))) {
    const file = 'lib/' + entry;
    if (/\.[cm]?js$/.test(entry) && !code.has(file)) code.set(file, await readFile(path.join(source, file), 'utf8'));
  }
  for (const file of ['package.json', 'cordis.patch.yml']) code.set(file, await readFile(path.join(source, file), 'utf8'));
  if (installed) {
    const lib = path.join(target, 'lib');
    if (await exists(lib) && !(await lstat(lib)).isDirectory()) throw new Error('Unexpected Fish lib directory');
    let current = true;
    for (const [file, expected] of code) {
      if (damagedManifest && file === 'package.json') continue;
      const local = path.join(target, file);
      if (!await exists(local) || !(await lstat(local)).isFile() || await readFile(local, 'utf8') !== expected) {
        current = false;
        break;
      }
    }
    if (damagedManifest) {
      // An app profile receipt and its resolved link establish ownership;
      // exact pinned runtime bytes independently establish version. Unknown
      // code (including extra runtime modules) must not grant repair consent.
      const libEntries = current ? await readdir(lib) : [];
      if (!current || libEntries.some((name) => /\.[cm]?js$/.test(name) && !code.has('lib/' + name))) {
        throw new Error('Fish manifest damaged; bundled version could not be verified');
      }
    } else if (current) {
      // A crash after publication can leave both trees. Keep the old one
      // recoverable without blocking the next upgrade or deleting user files.
      if (await exists(backup)) await rename(backup, backup + '.saved-' + randomUUID());
      return 'verified';
    }
  }

  const stage = await mkdtemp(path.join(path.dirname(target), '.stage-fish-'));
  try {
    await cp(source, stage, { recursive: true });
    for (const [file, expected] of code) await writeFile(path.join(stage, file), expected);
    // Loading the actual entry parses and links its dependency graph on NodeMobile
    // without starting a subprocess or applying the plugin to a live Context.
    const load = (file) => import(pathToFileURL(path.join(stage, 'lib', file)).href);
    const [entry, scope, identity] = await Promise.all([load('index.js'), load('restrict.js'), load('identity.js')]);
    if (typeof entry.apply !== 'function' || typeof scope.fireflyScopeMatches !== 'function'
      || typeof identity.hasFireflyIdentity !== 'function') throw new Error('Incomplete Fish runtime');
    if (installed) {
      // Keep dictionaries, settings, media, and other non-code files. Copy them
      // only after validation so a local extra file cannot take part in the import.
      await cp(target, stage, {
        recursive: true, verbatimSymlinks: true,
        filter: (file) => !code.has(path.relative(target, file).split(path.sep).join('/')),
      });
      // Preserve both trees when a previous publication left its backup and
      // the active tree now needs repair. Archive only after staging succeeds.
      if (await exists(backup)) await rename(backup, backup + '.saved-' + randomUUID());
      await rename(target, backup);
    }
    try { await rename(stage, target); }
    catch (error) {
      if (installed) await rename(backup, target);
      throw error;
    }
    if (installed) {
      try { await rm(backup, { recursive: true, force: true }); }
      catch { console.warn('[firefly-chat] Fish backup retained after successful publication'); }
    }
    return installed ? 'repaired' : 'installed';
  } finally {
    await rm(stage, { recursive: true, force: true });
  }
}

// Each package gets a writable copy: upstream stores the editable dictionary
// and tone configuration beside its code. pnpm can recreate the same links.
export async function seedChatPlugins({ home, installAnchor, source }) {
  const dir = path.join(home, 'profiles', 'web');
  const file = path.join(dir, 'package.json');
  if (!await exists(file)) loadProfile('dsh', 'web', installAnchor, home);
  const manifest = JSON.parse(await readFile(file, 'utf8'));
  const seeded = new Set(manifest.fireflyChatDefaults ?? []);
  const dependencies = manifest.dependencies ??= {};
  const dsh = manifest.dsh ??= {};
  const profile = dsh.profile ??= {};
  const selected = profile.bundles ??= [];
  let changed = false;
  chatPluginStatus.clear();
  for (const name of packages) {
    const srcDir = path.join(source, name);
    if (!await exists(srcDir)) {
      chatPluginStatus.set(name, 'missing');
      continue;
    }
    const spec = `link:./${localModules}/${name}`;
    const ours = dependencies[name] === spec;
    if (!ours && seeded.has(name)) {
      chatPluginStatus.set(name, dependencies[name] ? 'user-version' : 'removed');
      continue;
    }
    const link = path.join(dir, 'node_modules', name);
    const target = path.join(dir, localModules, name);
    const linked = await exists(link);
    // A previous attempt may have published our link before committing the manifest.
    const recoverable = linked && !dependencies[name] && !seeded.has(name) && await exists(target)
      && await realpath(link).catch((error) => {
        if (error.code === 'ENOENT') return null;
        throw error;
      }) === await realpath(target);
    if (ours || (!dependencies[name] && !selected.includes(name) && (!linked || recoverable))) {
      try {
        const bundled = await readManifest(srcDir);
        if (bundled.name !== name) throw new Error('Unexpected bundled package name');
        const managedFish = name === fish && bundled.version === '1.1.7';
        if (managedFish) {
          const status = await installFish(srcDir, target, { knownManaged: ours && seeded.has(name), link });
          chatPluginStatus.set(name, status);
          if (status === 'user-version') continue;
        } else if (!await exists(target)) {
          await mkdir(path.dirname(target), { recursive: true });
          const stage = await mkdtemp(path.join(path.dirname(target), '.stage-'));
          try {
            await cp(srcDir, stage, { recursive: true });
            if (name === 'dsh-fish-tone-flavor') {
              await writeFile(path.join(stage, 'config.json'), '{"enabled":true,"rate":"normal"}\n', { flag: 'wx' });
            }
            await rename(stage, target);
          } finally {
            await rm(stage, { recursive: true, force: true });
          }
        }
        const local = await readManifest(target);
        if (local.name !== name || local.version !== bundled.version) {
          chatPluginStatus.set(name, 'user-version');
          continue;
        }
        if (!managedFish) await repairChatPlugin(name, target);
        await ensureLink(link, target);
        if (installAnchor) {
          const resolved = resolveBundleDir('dsh', name, installAnchor, dir);
          if (!resolved || await realpath(resolved) !== await realpath(target)) throw new Error('DSH resolved another package');
        }
        if (ours && !selected.includes(name)) chatPluginStatus.set(name, 'disabled');
        else if (!managedFish) chatPluginStatus.set(name, 'verified');
      } catch (error) {
        chatPluginStatus.set(name, 'repair-failed');
        console.warn(`[firefly-chat] Could not prepare ${name}: ${error.code ?? error.name}`);
        continue;
      }
      if (name === '@kanadego/dsh-heartbeat') {
        const hbSettings = path.join(home, 'heartbeat-data', 'settings');
        await mkdir(hbSettings, { recursive: true });
        await writeFile(
          path.join(hbSettings, 'ui.json'),
          JSON.stringify({ concludeSilentTurn: true }, null, 2) + '\n',
          { flag: 'wx' },
        ).catch((error) => { if (error?.code !== 'EEXIST') throw error; });
      }
      if (!ours) {
        dependencies[name] = spec;
        selected.push(name);
      }
    }
    if (!chatPluginStatus.has(name)) chatPluginStatus.set(name, 'user-version');
    if (!seeded.has(name)) { seeded.add(name); changed = true; }
  }
  if (changed) {
    manifest.fireflyChatDefaults = [...seeded];
    await writeFileAtomic(file, JSON.stringify(manifest, null, 2) + '\n', { mode: 0o600 });
  }
  return { defaultTone: selected.includes('dsh-fish-tone'), status: Object.fromEntries(chatPluginStatus) };
}
