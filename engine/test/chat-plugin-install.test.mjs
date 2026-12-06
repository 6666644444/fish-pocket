import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { loadProfile, resolveBundleDir } from '@deepseek-ai/dsh-app-boot';
import { selectBuiltins } from '../plugins/ios-host/builtins.mjs';
import { seedChatPlugins } from '../runtime/chat-plugin-install.mjs';

const names = [
  'dsh-feiyu-mood',
  'dsh-memewiki',
  'dsh-fish-tone',
  'dsh-fish-tone-flavor',
  '@ssamurias/dsh-fish',
  '@kanadego/dsh-heartbeat',
];
const installAnchor = fileURLToPath(new URL('../node_modules/@deepseek-ai/dsh/package.json', import.meta.url));

test('offline startup selects Firefly and upstream bundles and respects disabled or removed packages', async (t) => {
  const home = await fs.mkdtemp(path.join(os.tmpdir(), 'firefly-seed-'));
  t.after(() => fs.rm(home, { recursive: true, force: true }));
  const source = path.join(home, 'bundle');
  for (const name of names) {
    const dir = path.join(source, name);
    await fs.mkdir(dir, { recursive: true });
    await fs.writeFile(path.join(dir, 'package.json'), JSON.stringify({
      name, version: '1.0.0', main: 'index.js', dsh: { bundle: { patch: './cordis.patch.yml' } },
    }));
    await fs.writeFile(path.join(dir, 'index.js'), '');
    await fs.writeFile(path.join(dir, 'cordis.patch.yml'), `- insert:\n    - id: ${name.replace(/^@[^/]+\//, '')}\n      name: ${JSON.stringify(name)}\n`);
  }
  const seed = () => seedChatPlugins({ home, source, installAnchor });
  assert.equal((await seed()).defaultTone, true);
  const select = () => selectBuiltins({
    profile: path.join(home, 'profiles', 'web'),
    modules: fileURLToPath(new URL('../node_modules/', import.meta.url)),
    dir: home,
  });
  assert.deepEqual(await select(), ['ds-bot', 'dsh-image-gen']);
  const profile = loadProfile('dsh', 'web', installAnchor, home);
  const file = path.join(profile.dir, 'package.json');
  const read = async () => JSON.parse(await fs.readFile(file, 'utf8'));
  const manifest = await read();
  for (const name of ['ds-bot', 'dsh-image-gen']) {
    assert.equal(manifest.dsh.profile.bundles.filter((id) => id === name).length, 1);
    assert.ok(profile.layers.some((layer) => layer.packageName === name));
  }
  const hbUi = JSON.parse(await fs.readFile(path.join(home, 'heartbeat-data', 'settings', 'ui.json'), 'utf8'));
  assert.equal(hbUi.concludeSilentTurn, true);
  for (const name of names) {
    assert.ok(manifest.dsh.profile.bundles.includes(name));
    assert.ok(manifest.dependencies[name].startsWith('link:'));
    const dir = resolveBundleDir('dsh', name, installAnchor, profile.dir);
    assert.equal(JSON.parse(await fs.readFile(path.join(dir, 'package.json'))).name, name);
    assert.ok(profile.layers.some((layer) => layer.packageName === name));
  }
  const mood = names[0], meme = names[1];
  manifest.dsh.profile.bundles = manifest.dsh.profile.bundles.filter((id) => id !== mood && id !== meme && id !== 'ds-bot');
  delete manifest.dependencies[meme];
  await fs.writeFile(file, JSON.stringify(manifest));
  await fs.unlink(path.join(profile.dir, 'node_modules', mood));
  await fs.unlink(path.join(profile.dir, 'node_modules', meme));
  await seed();
  assert.deepEqual(await select(), []);
  assert.deepEqual(await read(), manifest);
  await fs.access(path.join(profile.dir, 'node_modules', mood, 'package.json'));
  await assert.rejects(fs.lstat(path.join(profile.dir, 'node_modules', meme)), { code: 'ENOENT' });

  // Upgrade an existing profile: an already-installed, disabled Fish Tone remains the user's copy.
  const existing = await fs.mkdtemp(path.join(home, 'existing-'));
  const previous = loadProfile('dsh', 'web', installAnchor, existing);
  const oldFile = path.join(previous.dir, 'package.json');
  const prior = JSON.parse(await fs.readFile(oldFile));
  prior.dependencies['dsh-fish-tone'] = 'file:my-modified-copy';
  await fs.writeFile(oldFile, JSON.stringify(prior));
  assert.equal((await seedChatPlugins({ home: existing, source, installAnchor })).defaultTone, false);
  const upgraded = JSON.parse(await fs.readFile(oldFile));
  assert.equal(upgraded.dependencies['dsh-fish-tone'], 'file:my-modified-copy');
  assert.ok(!upgraded.dsh.profile.bundles.includes('dsh-fish-tone'));

  // An already-installed and enabled Fish Tone (e.g. upgraded from GitHub install) enables defaultTone.
  upgraded.dsh.profile.bundles.push('dsh-fish-tone');
  await fs.writeFile(oldFile, JSON.stringify(upgraded));
  assert.equal((await seedChatPlugins({ home: existing, source, installAnchor })).defaultTone, true);
});
