import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { access, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { Readable } from 'node:stream';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { seedChatPlugins } from '../engine/runtime/chat-plugin-install.mjs';
import { patchInstalledModule } from '../engine/runtime/package-compatibility.mjs';
import { createCompanionBridge } from '../engine/plugins/learning/companion-bridge.mjs';

const source = process.argv[2];
assert.ok(source, 'Pass the directory staged by bundle-chat-plugins.py');
const installAnchor = fileURLToPath(new URL('../engine/node_modules/@deepseek-ai/dsh/package.json', import.meta.url));
const engineRequire = createRequire(new URL('../engine/package.json', import.meta.url));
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

async function checkFishBotTools(fish) {
  const requireModule = (name) => import(pathToFileURL(engineRequire.resolve(name)).href);
  const [{ Context }, { default: SystemPrompt }, { default: Tools, defineTool }, { createScope }, restrict, selfdoc] = await Promise.all([
    requireModule('@deepseek-ai/cordis'),
    requireModule('@deepseek-ai/dsh-system-prompt'),
    requireModule('@deepseek-ai/dsh-tools'),
    requireModule('@deepseek-ai/dsh-scope'),
    import(pathToFileURL(path.join(fish, 'restrict.js')).href),
    import(pathToFileURL(path.join(fish, 'selfdoc.js')).href),
  ]);
  const root = path.join(home, 'fish-tool-scope');
  const herDir = path.join(root, 'home');
  await mkdir(herDir, { recursive: true });
  await writeFile(path.join(root, 'home.json'), JSON.stringify({ sessionId: 'fish-standalone' }));
  const priorHome = process.env.DSH_FISH_HOME;
  const priorPackage = process.env.DSH_FISH_PKG_DIR;
  process.env.DSH_FISH_HOME = root;
  process.env.DSH_FISH_PKG_DIR = path.dirname(fish);
  const ctx = new Context();
  const prompts = ctx.plugin(SystemPrompt);
  const tools = ctx.plugin(Tools);
  await new Promise(setImmediate);
  let toolContext;
  const fixture = ctx.plugin({ name: 'fish-tool-fixture', inject: ['tools'], apply(scope) { toolContext = scope; } });
  const scopes = [];
  const fishLogs = [];
  let created;
  let stop;
  const bridge = createCompanionBridge(ctx, {
    team: { ownerOf: (sid) => sid.startsWith('bot-') ? { kind: 'bot', botId: 'main' } : null },
  });
  function bootFish() {
    return restrict.registerToolRestrict({
      on(event, callback) {
        assert.equal(event, 'agent/created');
        created = callback;
        return () => { created = undefined; };
      },
    }, { root, herDir, enabled: true, log: (message) => fishLogs.push(message) });
  }
  function agentFor(id) {
    const agent = { session: { header: { id, cwd: herDir } } };
    const scope = createScope(toolContext, agent);
    scopes.push(scope);
    agent.ctx = scope.ctx;
    created({ agent });
    return agent;
  }
  const denial = (agent, name) => ctx.tools.checkGuards({ agent, name })?.reason;
  const sees = (agent, name) => ctx.tools.view(agent).visible.has(name);
  const tool = (name) => defineTool({
    name, description: name, parameters: {}, output: { schema: { type: 'string' } }, execute: () => name,
  });
  try {
    await new Promise(setImmediate);
    for (const name of [...new Set([...restrict.herToolsNow(), 'show_view', 'mcp__github__get_repository'])]) {
      ctx.tools.register(tool(name));
    }
    stop = bootFish();
    restrict.rememberHerSession('fish-standalone', herDir);
    const standalone = agentFor('fish-standalone');
    assert.equal(sees(standalone, 'show_view'), false, fishLogs.join('\n'));
    assert.match(denial(standalone, 'show_view'), /我手上没有这样东西/);
    assert.equal((await selfdoc.refreshSelfDoc(root)).ok, true);
    const readIdentity = () => readFile(selfdoc.selfDocPath(root), 'utf8');
    const restrictiveIdentity = /在自己屋里，眼下能碰到的就是这些/;
    assert.match(await readIdentity(), restrictiveIdentity);

    // Simulate a warm Bot already using the Fish filter before the binding is saved.
    restrict.rememberHerSession('bot-current', herDir);
    const bot = agentFor('bot-current');
    bot.ctx.tools.register(tool('list_connectors'));
    bot.ctx.tools.guard(({ name }) => name === 'mcp__github__get_repository' ? 'GitHub is turned off for this Bot.' : undefined);
    assert.match(denial(bot, 'list_connectors'), /我手上没有这样东西/);
    assert.equal(sees(bot, 'show_view'), false);
    assert.equal((await bridge.bindFishBot({ botId: 'main', sessionId: 'bot-current' })).bound, true);
    assert.equal(sees(bot, 'show_view'), true);
    assert.equal(denial(bot, 'list_connectors'), undefined);
    assert.equal(denial(bot, 'mcp__github__get_repository'), 'GitHub is turned off for this Bot.');
    assert.equal(restrict.toolSurfaceFor(bot, { herDir }), '');
    assert.equal(restrictiveIdentity.test(await readIdentity()), false, 'the derived identity still claims the old whitelist');
    assert.ok(restrict.visibleAllowTools('bot-current').includes('show_view'));
    restrict.refreshToolRestrict({ extra: [] });
    assert.equal(sees(bot, 'show_view'), true);

    // Both a newly created segment and an engine restart use the saved Bot policy.
    const [wrongOwner, rotated] = await Promise.allSettled([
      bridge.bindFishBot({ botId: 'other', sessionId: 'bot-next' }),
      bridge.bindFishBot({ botId: 'main', sessionId: 'bot-next', previousSessionIds: ['bot-current'] }),
    ]);
    assert.equal(wrongOwner.status, 'rejected');
    assert.equal(rotated.value?.bound, true);
    assert.equal(sees(agentFor('bot-next'), 'show_view'), true);
    stop();
    stop = bootFish();
    assert.equal(sees(agentFor('bot-next'), 'show_view'), true);
    assert.equal(sees(agentFor('unrelated'), 'show_view'), true);

    await bridge.bindFishBot({});
    assert.equal(sees(agentFor('fish-standalone'), 'show_view'), false);
    assert.match(await readIdentity(), restrictiveIdentity);
  } finally {
    stop?.();
    bridge.dispose();
    for (const scope of scopes.reverse()) await scope.dispose();
    await fixture.dispose();
    await tools.dispose();
    await prompts.dispose();
    if (priorHome === undefined) delete process.env.DSH_FISH_HOME; else process.env.DSH_FISH_HOME = priorHome;
    if (priorPackage === undefined) delete process.env.DSH_FISH_PKG_DIR; else process.env.DSH_FISH_PKG_DIR = priorPackage;
  }
}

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
  await checkFishBotTools(fish);
  console.log('Verified live Fish binding, host tool permissions, segment rotation, restart and standalone scope.');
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
