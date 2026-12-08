import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { access, mkdtemp, readFile, realpath, rm } from 'node:fs/promises';
import { Readable } from 'node:stream';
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
  const fish = await realpath(path.join(profile, 'node_modules', '@ssamurias', 'dsh-fish', 'lib'));
  const load = (name) => import(pathToFileURL(path.join(fish, `${name}.js`)).href);
  const [{ appendEvent, readEvents }, { deriveSelf }, { buildStateRoutes }, { makeGuarded }, { registerRecall }] =
    await Promise.all(['store', 'derive', 'observe-state', 'observe-http', 'recall'].map(load));
  const root = path.join(home, 'isolated-fish');
  await seedChatPlugins({ home, source, installAnchor }); // startup repair is idempotent
  const text = 'I prefer to verify assumptions before suggesting a change.';
  const original = await appendEvent({ type: 'utterance', text, basis: ['work'] }, { source: 'tool' }, root);
  const other = await appendEvent({ type: 'utterance', text: 'A separate belief should remain available.' }, { source: 'tool' }, root);
  let recall;
  registerRecall({ tools: { register(spec) { recall = spec.execute; } } }, { root });
  const handler = makeGuarded({ get(name) {
    assert.equal(name, 'connection');
    return { requestRejection: (req) => req.headers.authorization === 'fixture' ? null : 401 };
  } }, root)(new Map(buildStateRoutes({ root })).get('/firefly-growth-review'));
  async function request(method, body, authorized = true, suffix = '') {
    const req = Readable.from(body ? [Buffer.from(JSON.stringify(body))] : []);
    Object.assign(req, { method, url: `/dsh-fish/firefly-growth-review${suffix}`,
      headers: { 'content-type': 'application/json', authorization: authorized ? 'fixture' : '' } });
    const response = {};
    await handler(req, {
      writeHead(status) { response.status = status; },
      end(data) { response.body = JSON.parse(data); },
    });
    return response;
  }
  const withdraw = { action: 'withdraw', id: original.id };
  assert.equal((await request('POST', withdraw, false)).status, 401);
  assert.equal((await request('POST', withdraw, true, '/extra')).status, 404);
  assert.equal((await recall({ id: original.id })).found, true);
  assert.deepEqual((await request('GET')).body.rows.find((row) => row.id === original.id).basis, ['work']);
  const attempts = await Promise.all([request('POST', withdraw), request('POST', withdraw)]);
  assert.deepEqual(attempts.map(({ status }) => status).sort(), [200, 409]);
  const first = attempts.find(({ status }) => status === 200).body.id;
  assert.equal(attempts.find(({ status }) => status === 200).body.identityRefreshed, true);
  const beliefs = async () => deriveSelf((await readEvents(root)).events).beliefsHistory.map(({ id }) => id);
  assert.deepEqual(await beliefs(), [other.id]);
  assert.equal((await recall({ id: original.id })).found, false);
  assert.equal((await recall({ query: 'verify assumptions', kind: 'utterance' })).found, false);
  assert.equal((await recall({ id: other.id })).found, true);
  const markerText = (await readEvents(root)).events.find(({ id }) => id === first).text;
  await assert.rejects(appendEvent({ type: 'meta', text: markerText }, { source: 'tool' }, root), { code: 'NOT_HER_TYPE' });
  const restore = { action: 'restore', id: original.id, withdrawal: first };
  assert.equal((await request('POST', restore)).body.identityRefreshed, true);
  assert.equal((await recall({ id: original.id })).found, true);
  assert.ok((await beliefs()).includes(original.id));
  assert.equal((await request('POST', withdraw)).status, 200);
  assert.equal((await request('POST', restore)).status, 409);
  assert.ok(!(await beliefs()).includes(original.id));
  assert.equal((await readEvents(root)).events.find(({ id }) => id === original.id).text, text);
  const revised = await appendEvent({ type: 'revise', text: 'I check important assumptions first.',
    verdict: 'refined', refs: [other.id], basis: ['told'] }, { source: 'tool' }, root);
  assert.equal((await request('POST', { ...withdraw, id: other.id })).status, 409);
  assert.deepEqual((await request('GET')).body.rows.find(({ id }) => id === revised.id).references, [other.id]);
  assert.equal((await request('POST', { ...withdraw, id: revised.id })).status, 200);
  assert.equal((await recall({ id: revised.id })).found, false);
  assert.equal((await recall({ id: other.id })).found, true);
  console.log('Verified pinned Fish review authentication, writes, duplicate requests, derivation, recall and restoration.');
  console.log('Verified six bundled chat plugins and seven compatibility modules before and after installation.');
} finally {
  await rm(home, { force: true, recursive: true });
}
