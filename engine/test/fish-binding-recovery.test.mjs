import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { createCompanionBridge } from '../plugins/learning/companion-bridge.mjs';
import { TeamIndex } from '../runtime/bot-compatibility.mjs';
import { FISH_BINDING_FILE, recoverFishBinding } from '../runtime/fish-binding-store.mjs';

const home = 'home.json';
const config = 'config.json';
const journal = '.firefly-binding-undo.json';
const file = (name) => path.join(process.env.DSH_FISH_HOME, name);
const write = (name, data) => fs.writeFileSync(file(name), JSON.stringify(data));
const read = (name) => JSON.parse(fs.readFileSync(file(name), 'utf8'));
const team = { workspaceId: 'team', ownerOf: (id) => /^[AB]/.test(id) ? { kind: 'bot', botId: id[0] } : undefined };
const create = () => createCompanionBridge({}, { team });

test('foreground invalidates same-second cached identities without leaking an old private session', (t) => {
  isolate(t);
  t.mock.method(Date, 'now', () => 4_000);
  write(home, { boundBotId: 'A', sessionId: 'A1' });
  write(FISH_BINDING_FILE, { botId: 'A', sessionId: 'A1' });
  const bridge = create();
  t.after(() => bridge.dispose());
  assert.equal(bridge.isFishSession('A1'), true);
  bridge.setLifecycle({ state: 'background' });
  write(home, { boundBotId: 'B', sessionId: 'B1' });
  write(FISH_BINDING_FILE, { botId: 'B', sessionId: 'B1' });
  bridge.setLifecycle({ state: 'foreground' });
  assert.equal(bridge.fishBinding().botId, 'B');
  assert.equal(bridge.isFishSession('A1'), false);
  assert.equal(bridge.isFishSession('B1'), true);
});

test('legacy bound home restores only a verified identity, never the first visible Bot', (t) => {
  isolate(t);
  write(home, { boundBotId: 'B', sessionId: 'B1', boundBotName: 'same name' });
  const bridge = create();
  t.after(() => bridge.dispose());
  assert.equal(bridge.fishBinding().botId, 'B');
  assert.equal(bridge.fishBinding().sessionId, 'B1');
  assert.equal(bridge.fishBinding().persisted, true);
  assert.equal(fs.existsSync(file(FISH_BINDING_FILE)), false, 'inspection must not write a binding');
  write(home, { boundBotId: 'B', sessionId: 'A1', boundBotName: 'same name' });
  bridge.setLifecycle({ state: 'foreground' });
  assert.equal(bridge.fishBinding().unreadable, true);
  assert.equal(bridge.isFishSession('A1'), false);
});

test('damaged and partial bindings do not trigger automatic rebinding or a silent unbind', async (t) => {
  isolate(t);
  write(home, { boundBotId: 'A', sessionId: 'A1' });
  const bridge = create();
  t.after(() => bridge.dispose());
  for (const invalid of ['broken', '[]', '{"botId":"A"}', '{"sessionId":"A1"}', '{"botId":{},"sessionId":null}']) {
    fs.writeFileSync(file(FISH_BINDING_FILE), invalid);
    bridge.setLifecycle({ state: 'foreground' });
    assert.equal(bridge.fishBinding().unreadable, true);
    assert.equal(bridge.fishBinding().bound, false);
    assert.equal(bridge.isFishSession('A1'), false);
    await assert.rejects(bridge.bindFishBot({ botId: 'B', sessionId: 'B1' }), /Cannot bind fish/);
    assert.equal(fs.readFileSync(file(FISH_BINDING_FILE), 'utf8'), invalid);
    assert.equal(read(home).sessionId, 'A1');
  }
});

function isolate(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'fish-recovery-'));
  const previous = { ...process.env };
  process.env.DSH_FISH_HOME = root;
  process.env.DSH_HOME = root;
  delete process.env.DSH_FISH_PKG_DIR;
  t.after(() => {
    for (const name of ['DSH_FISH_HOME', 'DSH_HOME', 'DSH_FISH_PKG_DIR']) {
      if (previous[name] == null) delete process.env[name];
      else process.env[name] = previous[name];
    }
    fs.rmSync(root, { recursive: true, force: true, maxRetries: 3 });
  });
  return root;
}

test('Dot lifecycle: serialization, unavailable runtime, rotation settings and orphan recovery', async (t) => {
  isolate(t);
  for (const chat of [undefined, { custom: true }, { rotateAfter: 0 }, { rotateAfter: 40 }, { rotateAfter: 73 }]) {
    const settings = { tools: { restrict: false }, ...(chat && { chat }) };
    write(home, { sessionId: 'independent', wsId: 'mine', turns: 6 });
    write(config, settings);
    let bridge = create();
    await assert.rejects(bridge.bindFishBot({ botId: 'A', sessionId: 'B1' }));
    const first = await bridge.bindFishBot({ botId: 'A', sessionId: 'A1' });
    assert.ok(first.persisted && first.bound);
    assert.equal(first.liveLoaded, false);
    assert.equal(first.runtimeState, 'pending');
    const bind = (sessionId) => bridge.bindFishBot({ botId: sessionId[0], sessionId });
    await Promise.all([bind('A1'), bind('B1'), bind('B2')]);
    bridge.dispose();
    bridge = create();
    assert.equal(bridge.fishBinding().sessionId, 'B2');
    await bridge.bindFishBot({});
    assert.equal(read(home).sessionId, 'independent');
    assert.deepEqual(read(config), settings);
    await bind('A2');
    write(config, { ...settings, chat: { rotateAfter: 89 } });
    await bridge.bindFishBot({});
    assert.equal(read(config).chat.rotateAfter, 89);
    assert.equal(read(config).tools.restrict, false);
    bridge.dispose();
  }
  fs.rmSync(file(FISH_BINDING_FILE));
  write(home, { boundBotId: 'B', sessionId: 'B1', wsId: 'team', turns: 9 });
  const bridge = create();
  await bridge.bindFishBot({ botId: 'B', sessionId: 'B1' });
  assert.deepEqual(bridge.meta().hiddenFishWorkspaceIds, []);
  await bridge.bindFishBot({});
  assert.equal(read(home).boundBotId, undefined);
  assert.equal(read(home).sessionId, undefined);
  assert.equal(read(home).turns, 9);
  bridge.dispose();
});

test('TeamIndex reads the team workspace from DS Bot and invalidates it with its snapshot', (t) => {
  isolate(t);
  const index = new TeamIndex(() => file('state.json'));
  write('state.json', { workspaceId: 'team', bots: {} });
  assert.equal(index.workspaceId, 'team');
  write('state.json', { workspaceId: 'team-new' });
  assert.equal(index.workspaceId, 'team-new');
  fs.unlinkSync(file('state.json'));
  assert.equal(index.workspaceId, undefined);
});

test('injected EIO at every publication point leaves a recoverable, consistent binding', async (t) => {
  isolate(t);
  const bridge = create();
  write(home, { sessionId: 'independent' });
  write(config, { chat: { rotateAfter: 40 } });
  await bridge.bindFishBot({ botId: 'A', sessionId: 'A1' });
  for (const point of [journal, home, config, FISH_BINDING_FILE]) {
    for (const operation of [{ botId: 'B', sessionId: 'B1' }, {}]) {
      write(config, { chat: { rotateAfter: operation.botId ? 73 : 0 } });
      const before = [home, config, FISH_BINDING_FILE].map(read);
      const rename = fs.renameSync;
      fs.renameSync = (from, to) => {
        if (path.basename(to) === point) throw Object.assign(new Error('injected EIO'), { code: 'EIO' });
        rename(from, to);
      };
      try { await assert.rejects(bridge.bindFishBot(operation), /injected EIO/); }
      finally { fs.renameSync = rename; }
      const reopened = create();
      assert.equal(reopened.meta().fishHomeSessionId, reopened.fishBinding().sessionId);
      assert.deepEqual([home, config, FISH_BINDING_FILE].map(read), before);
      reopened.dispose();
    }
  }
  bridge.dispose();
});

test('process exit before and after the binding commit recovers an entire old or new selection', (t) => {
  const root = isolate(t);
  const moduleURL = new URL('../runtime/fish-binding-store.mjs', import.meta.url).href;
  for (const point of [journal, home, config, FISH_BINDING_FILE]) {
    for (const sessionId of ['B1', null]) {
      write(home, { sessionId: 'A1', boundBotId: 'A' });
      write(config, { chat: { rotateAfter: 0 } });
      write(FISH_BINDING_FILE, { sessionId: 'A1', botId: 'A' });
      const body = `
        import fs from 'node:fs';
        import path from 'node:path';
        import { saveFishBinding } from ${JSON.stringify(moduleURL)};
        const rename = fs.renameSync;
        fs.renameSync = (from, to) => {
          rename(from, to);
          if (path.basename(to) === ${JSON.stringify(point)}) process.exit(73);
        };
        const sessionId = ${JSON.stringify(sessionId)};
        saveFishBinding(process.env.DSH_FISH_HOME, { sessionId, botId: sessionId ? 'B' : null },
          { sessionId: sessionId ?? 'independent' }, { chat: { rotateAfter: 40 } });
      `;
      const child = spawnSync(process.execPath, ['--input-type=module', '-e', body], { encoding: 'utf8' });
      assert.equal(child.status, 73, child.stderr);
      recoverFishBinding(root);
      recoverFishBinding(root);
      const committed = point === FISH_BINDING_FILE;
      assert.equal(read(home).sessionId, committed ? sessionId ?? 'independent' : 'A1');
      assert.equal(read(FISH_BINDING_FILE).sessionId, committed ? sessionId : 'A1');
      assert.equal(read(config).chat.rotateAfter, committed ? 40 : 0);
      assert.equal(fs.existsSync(file(journal)), false);
    }
  }
});

test('damaged journal keeps private sessions isolated and prevents destructive writes', async (t) => {
  isolate(t);
  write(home, { sessionId: 'A1', boundBotId: 'A' });
  write(FISH_BINDING_FILE, { sessionId: 'B1', botId: 'B' });
  write(journal, { version: 1, transaction: 'broken', [home]: null, [config]: 'invalid' });
  const bridge = create();
  assert.equal(bridge.fishBinding().reason, 'recovery-failed');
  assert.equal(bridge.fishBinding().bound, false);
  assert.ok(!bridge.meta().fishHomeSessionId);
  await assert.rejects(bridge.bindFishBot({}), /journal/);
  assert.equal(read(home).sessionId, 'A1');
  assert.equal(read(journal).transaction, 'broken');
  bridge.dispose();
});

test('historical Bot segments, room sessions and tasks cannot become a live Bot identity', async (t) => {
  isolate(t);
  const index = new TeamIndex(() => file('state.json'));
  write('state.json', { workspaceId: 'team', bots: {
    A: { id: 'A', sessionId: 'A2', segments: [{ sessionId: 'A1' }], tasks: [{ sessionId: 'task' }] },
  }, rooms: { room: { sessionId: 'shared' } } });
  const bridge = createCompanionBridge({}, { team: index });
  await bridge.bindFishBot({ botId: 'A', sessionId: 'A2' });
  for (const sessionId of ['A1', 'shared', 'task']) {
    await assert.rejects(bridge.bindFishBot({ botId: 'A', sessionId }), /stale Bot segment/);
    assert.equal(bridge.fishBinding().sessionId, 'A2');
  }
  bridge.dispose();
});

test('a committed binding remains live when undo-journal cleanup needs retry', async (t) => {
  isolate(t);
  write(home, { sessionId: 'independent' });
  write(config, { chat: { rotateAfter: 40 } });
  const bridge = create();
  t.after(() => bridge.dispose());
  await bridge.bindFishBot({ botId: 'A', sessionId: 'A1' });

  const unlink = fs.unlinkSync;
  let failures = 0;
  fs.unlinkSync = (target) => {
    if (target === file(journal)) {
      failures++;
      throw Object.assign(new Error('injected journal cleanup failure'), { code: 'EIO' });
    }
    return unlink(target);
  };
  try {
    const reply = await bridge.bindFishBot({ botId: 'B', sessionId: 'B1' });
    assert.equal(reply.sessionId, 'B1');
    assert.equal(reply.persisted, true);
    assert.equal(reply.runtimeState, 'pending');
    assert.equal(bridge.fishBinding().sessionId, 'B1');
    assert.equal(read(home).sessionId, 'B1');
    assert.equal(read(journal).transaction, read(FISH_BINDING_FILE).transaction);

    const reopened = create();
    try {
      assert.equal(reopened.fishBinding().sessionId, 'B1');
      const next = await reopened.bindFishBot({ botId: 'B', sessionId: 'B2' });
      assert.equal(next.sessionId, 'B2');
      assert.equal(read(journal).transaction, read(FISH_BINDING_FILE).transaction);
      assert.ok(failures >= 4);
    } finally { reopened.dispose(); }
  } finally { fs.unlinkSync = unlink; }

  recoverFishBinding();
  assert.equal(fs.existsSync(file(journal)), false);
  assert.equal(read(home).sessionId, 'B2');
  assert.equal(read(FISH_BINDING_FILE).sessionId, 'B2');
});
