import { cp, lstat, mkdir, mkdtemp, readFile, realpath, rename, rm, symlink, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { loadProfile } from '@deepseek-ai/dsh-app-boot';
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
  for (const name of packages) {
    const srcDir = path.join(source, name);
    if (!await exists(srcDir)) continue;
    const spec = `link:./${localModules}/${name}`;
    const ours = dependencies[name] === spec;
    if (!ours && seeded.has(name)) continue;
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
      if (!await exists(target)) {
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
      try {
        await repairChatPlugin(name, target);
      } catch (error) {
        console.warn(`[firefly-chat] Could not repair ${name}:`, error.message);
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
      if (!linked) {
        await mkdir(path.dirname(link), { recursive: true });
        if (process.platform === 'win32') await symlink(target, link, 'junction');
        else await symlink(path.relative(path.dirname(link), target), link, 'dir');
      }
      if (!ours) {
        dependencies[name] = spec;
        selected.push(name);
      }
    }
    if (!seeded.has(name)) { seeded.add(name); changed = true; }
  }
  if (changed) {
    manifest.fireflyChatDefaults = [...seeded];
    await writeFileAtomic(file, JSON.stringify(manifest, null, 2) + '\n', { mode: 0o600 });
  }
  return { defaultTone: selected.includes('dsh-fish-tone') };
}
