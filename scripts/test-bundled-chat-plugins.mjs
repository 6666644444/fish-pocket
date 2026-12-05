import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { access, mkdtemp, readFile, realpath, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { seedChatPlugins } from '../engine/runtime/chat-plugin-install.mjs';
import { patchInstalledModule } from '../engine/runtime/package-compatibility.mjs';

const source = process.argv[2];
assert.ok(source, 'Pass the directory staged by bundle-chat-plugins.py');
const installAnchor = fileURLToPath(new URL('../engine/node_modules/@deepseek-ai/dsh/package.json', import.meta.url));
const home = await mkdtemp(path.join(os.tmpdir(), 'firefly-real-chat-plugins-'));
const cases = [
  ['dsh-feiyu-mood', 'lib/index.js', 'function readSummaryStore()', 'function* streamMoodJudgment'],
  ['dsh-fish-tone', 'lib/index.js', 'function toneOutput('],
  ['dsh-fish-tone-flavor', 'lib/index.js', 'function matchingMemes('],
  ['dsh-memewiki', 'lib/index.js', 'const claimed = currentTurnUserText('],
  ['@ssamurias/dsh-fish', 'lib/turns.js', "'ds-bot-memory-recall'"],
  ['@kanadego/dsh-heartbeat', 'dist/chunk-ABFO4QII.js', '.startsWith("ds-bot-")', 'if (leftover) fs5.rmSync'],
  ['@kanadego/dsh-heartbeat', 'dist/index.js', 'const hasHostTime'],
];

try {
  await seedChatPlugins({ home, source, installAnchor });
  const profile = path.join(home, 'profiles', 'web');
  const manifest = JSON.parse(await readFile(path.join(profile, 'package.json'), 'utf8'));
  assert.deepEqual(new Set(manifest.fireflyChatDefaults), new Set(cases.map(([name]) => name)));
  await access(path.join(profile, 'node_modules', 'dsh-feiyu-mood', 'assets', 'feiyu.png'));

  for (const [name, entry, compatibilityMarker, repairMarker] of cases) {
    const file = await realpath(path.join(profile, 'node_modules', name, entry));
    const url = pathToFileURL(file).href;
    const pristine = await readFile(path.join(source, name, entry));
    const installed = await readFile(file);
    if (repairMarker) assert.ok(installed.includes(repairMarker), `${name}: startup repair missing`);

    for (const [state, bytes] of [['pristine', pristine], ['installed', installed]]) {
      const original = { format: 'module', source: bytes };
      const patched = patchInstalledModule(url, original);
      assert.ok(patched !== original, `${name} ${entry}: ${state} compatibility patch skipped`);
      assert.ok(patched.source.includes(compatibilityMarker), `${name} ${entry}: compatibility change missing`);
      const syntax = spawnSync(process.execPath, ['--check', '--input-type=module'], {
        input: patched.source, encoding: 'utf8',
      });
      assert.equal(syntax.status, 0, `${name} ${entry}: ${syntax.stderr}`);
      if (repairMarker && state === 'installed') {
        assert.ok(patched.source.includes(repairMarker), `${name}: compatibility patch dropped the startup repair`);
      }
    }

    const unknown = { format: 'module', source: installed.toString() + '\n// different package contents' };
    assert.ok(patchInstalledModule(url, unknown) === unknown, `${name} ${entry}: unknown package changed`);
  }
  console.log('Verified six bundled chat plugins and seven compatibility modules before and after installation.');
} finally {
  await rm(home, { force: true, recursive: true });
}
