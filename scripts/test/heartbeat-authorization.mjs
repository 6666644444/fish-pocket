// Run the bundled 2.3.0 core with synthetic sessions. The fixture replaces only
// external boundaries (foreground probe, hint, inbox, agent) and controls awaits.
import assert from 'node:assert/strict';
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { heartbeatGrant } from '../../engine/runtime/heartbeat-authorization.mjs';
import { patchInstalledModule } from '../../engine/runtime/package-compatibility.mjs';

export async function checkHeartbeatAuthorization(bundle) {
  const home = await mkdtemp(path.join(os.tmpdir(), 'firefly-hb-auth-'));
  const root = path.join(home, '.firefly-chat/node_modules/@kanadego/dsh-heartbeat');
  const dist = path.join(root, 'dist');
  const previous = process.env.DSH_HOME;
  process.env.DSH_HOME = home;
  const previousHeartbeat = process.env.HEARTBEAT_DATA_DIR;
  process.env.HEARTBEAT_DATA_DIR = home;
  try {
    await cp(bundle, root, { recursive: true });
    const load = name => import(pathToFileURL(path.join(dist, name)).href);
    const engine = createRequire(new URL('../../engine/package.json', import.meta.url));
    const llm = JSON.stringify(pathToFileURL(engine.resolve('@deepseek-ai/dsh-llm')).href);
    const pending = [];
    const registry = path.join(dist, 'chunk-77UYDI2A.js');
    const regURL = pathToFileURL(registry).href;
    const raw = { format:'module', source: await readFile(registry, 'utf8') };
    assert.equal(patchInstalledModule(regURL.replace('/.firefly-chat/', '/custom/'), raw), raw);
    const meta = path.join(root, 'package.json');
    const manifest = await readFile(meta, 'utf8');
    await writeFile(meta, JSON.stringify({ ...JSON.parse(manifest), version: '2.4.0' }));
    assert.equal(patchInstalledModule(regURL, raw), raw);
    await writeFile(meta, manifest);
    const rpcFile = path.join(dist, 'index.js');
    const originalRPC = await readFile(rpcFile, 'utf8');
    await writeFile(rpcFile, originalRPC + '\n// edited sibling');
    assert.equal(patchInstalledModule(regURL, raw), raw);
    await writeFile(rpcFile, originalRPC);
    for (const name of ['chunk-77UYDI2A.js', 'chunk-ABFO4QII.js', 'index.js']) {
      const file = path.join(dist, name);
      const url = pathToFileURL(file).href;
      const original = { format: 'module', source: await readFile(file, 'utf8') };
      let { source } = patchInstalledModule(url, original);
      if (name === 'index.js') source += '\nexport { installHeartbeatRpc };\n';
      if (name === 'chunk-ABFO4QII.js') {
        const inject = (from, to) => {
          assert.equal(source.split(from).length, 2, 'lost heartbeat fixture anchor ' + from);
          source = source.replace(from, to);
        };
        inject('if (verdict.allowed) return true;', 'if (verdict.allowed) { await probe.wait("observe"); return true }');
        inject('const live = ctx_getAgent(deps, sessionId);', 'const live = ctx_getAgent(deps, sessionId); await probe.wait("acquire");');
        inject('const appended = inboxAppend(', 'const appended = probe.inbox(');
        inject('await canSendLive(guard, policy, paths, Date.now(), bc.signal)', 'await probe.wait("gate")');
        inject('const { createUserMessage } = await import("@deepseek-ai/dsh-llm");\n  return createUserMessage(',
          'const { createUserMessage } = await import(' + llm + ');\n  await probe.wait("message");\n  return createUserMessage(');
        inject('const confirm = confirmSend(guard, policy, paths, "topic", text, Date.now());', 'const confirm = {ok:true};');
        inject('await sendNewMessageHint(paths);', 'probe.hints++;');
        source += '\nexport const probe = { hints: 0 }; export { observeBoundSessions, deliverPackage, autoRemoveBinding };\n';
      }
      pending.push([file, source]);
    }
    for (const [file, source] of pending) await writeFile(file, source);
    const binding = await load('chunk-77UYDI2A.js');
    const core = await load('chunk-ABFO4QII.js');
    const { setRuntime } = await load('chunk-5CVAW5AS.js');
    setRuntime({ flags: { concludeSilentTurn: () => false } });
    const guard = { assert(file) {
      assert.ok(path.resolve(file).startsWith(home + path.sep));
      return file;
    } };
    const paths = { dataDir: home, settingsDir: path.join(home, 'settings'), logsDir: path.join(home, 'logs') };
    await mkdir(paths.logsDir);
    const id = 'session-test';
    const session = { id, header: { id }, events: [], get seq() { return this.events.length; } };
    const rows = () => binding.loadBindings(guard, paths.settingsDir).bindings;
    const add = (deliver, observe) => binding.addBinding(guard, paths.settingsDir, id,
      { deliver, observe, fireflyObserveSeq: () => session.seq });
    const remove = () => binding.removeBinding(guard, paths.settingsDir, id);
    let stage, change, followed, seen;
    const probe = core.probe;
    probe.wait = async point => { if (point === stage) change(); return { ok: true }; };
    probe.inbox = (_guard, _file, entry) => { seen.push(entry.note); return true; };
    const agent = { session, followup: message => { followed.push(message); }, async whenIdle() {
      await probe.wait('idle');
      session.events.push({type:'assistant/message',data:{content:[{type:'text',text:'模拟回复。'}]}},
        {type:'turn/end',data:{reason:{kind:'completed'}}});
    } };
    const deps = { guard, paths, ctx: { agents: { get: () => agent } },
      policy: { observe: { maxChars: 80, perBeat: 10 } } };
    let handler, warm = true;
    const { installHeartbeatRpc } = await load('index.js');
    installHeartbeatRpc({
      logger: { info() {} },
      inject: (_names, run) => run({
        agents: { get: () => warm ? agent : undefined },
        effect: enter => enter(),
        connection: { admit() {}, fetch: { register(route) { handler = route.fetch; } } },
      }),
    }, deps);
    const rpc = async (endpoint, args) => {
      const response = await handler({ json: async () => ({
        type: 'client-request', rpcId: 'fixture', payload: { endpoint, sessionId: id, ...args },
      }) });
      return (await response.json()).result;
    };
    const bc = { deps, now: Date.now(), signal: new AbortController().signal, agent: null };
    const failures = [];
    let checks = 0;
    function check(label, actual, expected) {
      checks++;
      if (JSON.stringify(actual) !== JSON.stringify(expected)) failures.push({ label, actual, expected });
    }
    for (const [label, at, mutate, expected] of [
      ['normal', 'none', null, [1, 1]],
      ['remove while acquiring', 'acquire', remove, [0, 0]],
      ['replaced session', 'gate', () => { session.id = 'session-other'; }, [0, 0]],
      ['remove before expression', 'gate', remove, [0, 0]],
      ['disable during message creation', 'message', () => add(false, true), [0, 0]],
      ['deliver off/on', 'message', () => { add(false, true); add(true, true); }, [0, 0]],
      ['observe-only change', 'message', () => add(true, false), [1, 1]],
      ['revoke during generation', 'idle', remove, [1, 0]],
    ]) {
      session.id = id;
      const lease = add(true, true);
      stage = at; change = mutate; followed = []; probe.hints = 0;
      await core.deliverPackage(bc, [], { seedIds: [] });
      check(label, [followed.length, probe.hints], expected);
      if (label === 'normal') check('lease accompanies expression', followed[0]?.source.fireflyDeliveryGrant, heartbeatGrant(lease, 'deliver'));
    }
    add(true, true);
    const stale = core.autoRemoveBinding(deps, id, 'unreachable', rows()[0]);
    remove(); add(true, true);
    await stale;
    check('stale cleanup must not unbind replacement', rows().length, 1);
    const message = text => session.events.push({ type: 'user/message', data: { source: {kind:'user'}, content: [{type:'text', text}] } });
    add(true, true); seen = []; stage = 'observe'; change = () => add(true, false);
    message('before');
    await core.observeBoundSessions(bc);
    check('revoked during observation gate', seen, []);
    message('disabled');
    add(true, true); message('after'); stage = ''; seen = [];
    await core.observeBoundSessions(bc);
    check('no catchup from disabled interval', seen, ['after']);
    add(false, true); message('continuous'); seen = [];
    await core.observeBoundSessions(bc);
    check('delivery change preserves observation', seen, ['continuous']);
    await core.autoRemoveBinding(deps, id, 'unreachable', rows()[0]);
    check('current invalid target still cleaned up', rows().length, 0);
    followed = [];
    await core.agentTurn(deps, agent, 'fixture', 'weekly');
    check('unbound internal weekly work unchanged', [followed.length, !!followed[0]?.source.fireflyDeliveryGrant], [1, false]);
    message('before-live-grant');
    const start = await rpc('bindings.add', { deliver: true, observe: true });
    check('live RPC uses current seq', [start.ok, start.value?.fireflyObserveFrom], [true, session.seq]);
    check('closed interval cannot wake token saver', await core.userActiveInBoundSessions(deps), false);
    message('live-message');
    check('current message wakes token saver', await core.userActiveInBoundSessions(deps), true);
    seen = [];
    await core.observeBoundSessions(bc);
    check('only messages since RPC grant', seen, ['live-message']);
    // Re-import the orchestrator with no in-memory state; the registry always reads disk.
    const restart = await import(pathToFileURL(path.join(dist, 'chunk-ABFO4QII.js')).href + '?restart');
    Object.assign(restart.probe, { inbox: probe.inbox, wait: probe.wait });
    const cursorFile = path.join(paths.dataDir, 'cursors.json');
    const bindingsFile = path.join(paths.settingsDir, 'bindings.json');
    const ledger = JSON.parse(await readFile(cursorFile, 'utf8'));
    const corruptCursor = async (stored, historical, mode) => {
      await writeFile(cursorFile, JSON.stringify(stored));
      seen = [];
      const active = await restart.userActiveInBoundSessions(deps);
      await restart.observeBoundSessions(bc);
      check(mode, [active, seen.includes(historical)], [false, false]);
    };
    await corruptCursor({ ...ledger, sessions: { [id]: 'invalid' } }, 'before-live-grant', 'partial cursor corruption');
    await corruptCursor({ ...ledger, sessions: { [id]: 0 } }, 'before-live-grant', 'rolled-back cursor');
    await corruptCursor({ version: 2, sessions: ledger.sessions }, 'before-live-grant', 'v2 cursor lacks epoch');
    const [liveRow] = rows();
    const { fireflyObserveEpoch, ...withoutEpoch } = liveRow;
    await writeFile(bindingsFile, JSON.stringify({ bindings: [withoutEpoch] }));
    await corruptCursor({ version: 2, sessions: {} }, 'before-live-grant', 'lost observation epoch');
    const { fireflyObserveFrom, ...withoutFloor } = withoutEpoch;
    await writeFile(bindingsFile, JSON.stringify({ bindings: [withoutFloor] }));
    await corruptCursor({ ...ledger, sessions: {} }, 'before-live-grant', 'lost binding marker but known ledger epoch');
    await writeFile(bindingsFile, JSON.stringify({ bindings: [liveRow] }));
    await writeFile(cursorFile, JSON.stringify(ledger));
    message('post-restart'); seen = [];
    await restart.observeBoundSessions(bc);
    check('restored live cursor sees only new messages', seen, ['post-restart']);
    const stopped = await rpc('bindings.remove');
    check('native removal contract', stopped.value, { removed:true, homeReset:false });
    warm = false;
    message('before-cold-grant');
    const cold = await rpc('bindings.add', { deliver: false, observe: true });
    check('cold RPC records unknown floor', [cold.ok, cold.value?.fireflyObserveFrom], [true, null]);
    warm = true; seen = [];
    await core.observeBoundSessions(bc);
    message('new-after-cold');
    await core.observeBoundSessions(bc);
    check('cold grant never scans closed history; resumes normally', seen, ['new-after-cold']);
    const coldLedger = JSON.parse(await readFile(cursorFile, 'utf8'));
    await corruptCursor({ ...coldLedger, sessions: {} }, 'before-cold-grant', 'missing cold cursor');
    await corruptCursor({ ...coldLedger, sessions: { [id]: 0 } }, 'before-cold-grant', 'rolled-back cold cursor');
    await corruptCursor({ version: 2, sessions: { [id]: 0 } }, 'before-cold-grant', 'cold v2 cursor lacks epoch');
    await writeFile(cursorFile, '{invalid');
    seen = [];
    await restart.observeBoundSessions(bc);
    check('corrupt cold ledger never scans closed interval', seen, []);
    message('after-recovery'); seen = [];
    await restart.observeBoundSessions(bc);
    check('cold cursor resumes after recovery', seen, ['after-recovery']);
    const file = path.join(paths.settingsDir, 'bindings.json');
    // Exercise the actual local RPC route, not a mock of the new endpoint.
    const legacy = { sessionId: id, deliver: true, observe: true, addedAt: '2026-01-01T00:00:00.000Z' };
    const current = { ...legacy, fireflyDeliverEpoch: 'delivery', fireflyObserveEpoch: 'watch', fireflyObserveFrom: 5 };
    const other = { ...legacy, sessionId: 'session-other', note: 'unrelated' };
    const gate = path.join(home, 'gate.json');
    const document = row => JSON.stringify({ metadata: { preserved: true }, bindings: [other, row] });
    const guarded = (expected, homeSessionId = null) => rpc('bindings.removeIfCurrent', { expected, homeSessionId });
    for (const row of [legacy, current]) {
      await writeFile(file, document(row));
      const result = await guarded(row);
      check('guarded receipt ' + (row === legacy ? 'legacy' : 'current'), result.value, {
        removed: true, homeReset: false, receipt: row,
      });
      check('other records and top-level metadata survive', JSON.parse(await readFile(file, 'utf8')),
        { metadata: { preserved: true }, bindings: [other] });
      check('replay has no positive receipt', (await guarded(row)).ok, false);
    }
    for (const [label, delta] of [
      ['different delivery epoch', { fireflyDeliverEpoch: 'new' }],
      ['different observation epoch', { fireflyObserveEpoch: 'new' }],
      ['different floor', { fireflyObserveFrom: null }],
      ['different permission', { deliver: false }],
      ['new owner', { addedAt: 'new' }],
      ['different ID', { sessionId: other.sessionId }],
    ]) {
      await writeFile(file, document(current));
      const denied = await guarded({ ...current, ...delta });
      check(label, [denied.ok, await readFile(file, 'utf8') === document(current)], [false, true]);
    }
    for (const key of ['addedAt', 'deliver', 'observe', 'fireflyObserveEpoch', 'fireflyObserveFrom']) {
      const invalid = { ...current };
      delete invalid[key];
      await writeFile(file, document(invalid));
      check('missing ' + key, [(await guarded(invalid)).ok, await readFile(file, 'utf8') === document(invalid)], [false, true]);
    }
    await writeFile(file, document(current));
    check('no expected row', (await rpc('bindings.removeIfCurrent', { homeSessionId: null })).ok, false);
    check('home preflight missing', (await rpc('bindings.removeIfCurrent', { expected: current })).ok, false);
    for (const data of [JSON.stringify({ sessionId: id }), JSON.stringify({ sessionId: 'session-new' }), '{}', '{invalid']) {
      await writeFile(gate, data);
      check('home protected or unreadable', [(await guarded(current)).ok, await readFile(file, 'utf8') === document(current),
        await readFile(gate, 'utf8') === data], [false, true, true]);
    }
    const vault = await load('chunk-GOLMRQRW.js');
    vault.initWorkspace({ dataDir: home });
    const expectedHome = 'session-unrelated-home';
    vault.saveJson(guard, gate, { sessionId: expectedHome });
    const encrypted = await readFile(gate);
    const valid = await guarded(current, expectedHome);
    check('real encrypted home remains untouched', [valid.value?.removed, (await readFile(gate)).equals(encrypted)], [true, true]);
    await writeFile(file, document(current));
    await writeFile(gate, encrypted.subarray(0, 12));
    check('bad encrypted home is not a missing home', [(await guarded(current, expectedHome)).ok,
      await readFile(file, 'utf8') === document(current)], [false, true]);
    await rm(gate);
    await writeFile(file, document(current));
    const pair = await Promise.all([guarded(current), guarded(current)]);
    check('same event loop: exactly one conditional removal', pair.filter(r => r.ok).length, 1);
    await writeFile(file, '{invalid');
    check('unreadable data denies guarded remove', (await guarded(current)).ok, false);
    try { add(true, true); } catch {}
    check('read errors must not become destructive writes', await readFile(file, 'utf8'), '{invalid');
    check('corruption is not an empty read receipt', (await rpc('bindings.get')).ok, false);
    check('corruption denies remove', (await rpc('bindings.remove')).ok, false);
    check('corruption denies add', (await rpc('bindings.add', {deliver:true})).ok, false);
    check('invalid data retained', await readFile(file, 'utf8'), '{invalid');
    assert.deepEqual(failures, []);
    console.log('Pinned heartbeat authorization: ' + checks + ' passed');
  } finally {
    if (previous === undefined) delete process.env.DSH_HOME; else process.env.DSH_HOME = previous;
    if (previousHeartbeat === undefined) delete process.env.HEARTBEAT_DATA_DIR; else process.env.HEARTBEAT_DATA_DIR = previousHeartbeat;
    await rm(home, { recursive: true, force: true });
  }
}
