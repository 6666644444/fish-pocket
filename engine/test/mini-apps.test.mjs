import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('../skills/mini-apps/scripts/check.mjs', import.meta.url));

function sdkSource(capabilities = []) {
  const swift = fs.readFileSync(new URL('../../app/DshIOS/MiniApps/MiniAppServer.swift', import.meta.url), 'utf8');
  return swift.split('static let storageAPI = """')[1].split('"""')[0]
    .replaceAll('\\(storageMessageName)', 'fireflyAppStorage')
    .replaceAll('\\(agentMessageName)', 'fireflyAppAgent')
    .replaceAll('\\(deviceMessageName)', 'fireflyAppDevice')
    .replace('/* device-capabilities */', capabilities.map((name) => JSON.stringify(name)).join(','))
    .replaceAll('\\\\', '\\');
}

test('device SDK exposes only declared capabilities and validates request values', async () => {
  const calls = [];
  const window = { webkit: { messageHandlers: {} } };
  vm.runInNewContext(sdkSource(['screen', 'vibrate']), { window });
  assert.equal(window.fishpocket.screen, undefined);
  assert.equal(window.fishpocket.vibrate, undefined);
  window.webkit.messageHandlers.fireflyAppDevice = { async postMessage(body) {
    calls.push(JSON.parse(JSON.stringify(body)));
    if (body.method === 'vibrate.long') throw new Error('Vibration unavailable');
  } };
  vm.runInNewContext(sdkSource(['screen']), { window });
  assert.equal(window.fishpocket.vibrate, undefined);
  await assert.rejects(window.fishpocket.screen.keepOn(1), /Expected a screen setting/);
  await window.fishpocket.screen.keepOn();
  await window.fishpocket.screen.keepOn(false);
  vm.runInNewContext(sdkSource(['vibrate']), { window });
  assert.equal(window.fishpocket.screen, undefined);
  await assert.rejects(window.fishpocket.vibrate.short('invalid'), /Invalid vibration style/);
  await window.fishpocket.vibrate.short();
  await window.fishpocket.vibrate.short('heavy');
  await assert.rejects(window.fishpocket.vibrate.long(), /unavailable/);
  assert.deepEqual(calls, [
    { method: 'screen.keepOn', on: true }, { method: 'screen.keepOn', on: false },
    { method: 'vibrate.short', style: 'medium' }, { method: 'vibrate.short', style: 'heavy' }, { method: 'vibrate.long' },
  ]);
});

test('camera SDK returns scanned data, distinguishes cancel and preserves permission denial', async () => {
  const calls = [];
  const result = [{ text: 'example', format: 'qr' }, null];
  const window = { webkit: { messageHandlers: { fireflyAppDevice: { async postMessage(body) {
    calls.push(JSON.parse(JSON.stringify(body)));
    if (!result.length) throw new Error('Camera access unavailable');
    return result.shift();
  } } } } };
  vm.runInNewContext(sdkSource(['vibrate']), { window });
  assert.equal(window.fishpocket.camera, undefined);
  vm.runInNewContext(sdkSource(['camera']), { window });
  const scan = window.fishpocket.camera.scanCode;
  assert.deepEqual(await scan(), { text: 'example', format: 'qr' });
  assert.equal(await scan(), null);
  await assert.rejects(scan(), /Camera access unavailable/);
  assert.deepEqual(calls, Array.from({ length: 3 }, () => ({ method: 'camera.scanCode' })));
});

test('location SDK defaults to approximate and cannot silently upgrade the request', async () => {
  const calls = [];
  const window = { webkit: { messageHandlers: { fireflyAppDevice: { async postMessage(body) {
    calls.push(JSON.parse(JSON.stringify(body)));
    return { latitude: 1.23, longitude: -4.56, accuracy: 1000, altitude: null, timestamp: 1234 };
  } } } } };
  vm.runInNewContext(sdkSource([]), { window });
  assert.equal(window.fishpocket.location, undefined);
  vm.runInNewContext(sdkSource(['location']), { window });
  await assert.rejects(window.fishpocket.location.getCurrent({ accuracy: 'precise' }), /permission denied/);
  await assert.rejects(window.fishpocket.location.getCurrent({ accuracy: 'unknown' }), /Invalid/);
  assert.equal((await window.fishpocket.location.getCurrent()).altitude, null);
  vm.runInNewContext(sdkSource(['locationPrecise']), { window });
  await assert.rejects(window.fishpocket.location.getCurrent(), /permission denied/);
  await window.fishpocket.location.getCurrent({ accuracy: 'precise' });
  assert.deepEqual(calls, [
    { method: 'location.getCurrent', accuracy: 'approximate' }, { method: 'location.getCurrent', accuracy: 'precise' },
  ]);
});

test('browser geolocation remains one-shot and respects declared access, frames, timeout and clearWatch', async () => {
  const swift = fs.readFileSync(new URL('../../app/DshIOS/MiniApps/MiniAppServer.swift', import.meta.url), 'utf8');
  const source = swift.split('static let geolocationAPI = """')[1].split('"""')[0];
  const calls = [];
  const fix = { latitude: 1.23, longitude: 4.56, accuracy: 1000, altitude: null, timestamp: 100 };
  let complete;
  const location = { getCurrent({ accuracy }) {
    calls.push(accuracy);
    return accuracy === 'precise' ? Promise.reject(new Error('Location permission denied'))
      : new Promise(resolve => { complete = resolve; });
  } };
  function install(top) {
    const window = { fishpocket: { location } };
    window.top = top ? window : {};
    const navigator = {};
    vm.runInNewContext(source, { window, navigator, queueMicrotask, clearTimeout, setTimeout });
    return navigator.geolocation;
  }
  const geo = install(true);
  const failure = (api, options) => new Promise((resolve, reject) => api.getCurrentPosition(reject, resolve, options));
  assert.equal((await failure(install(false))).code, 1);
  assert.equal((await failure(geo, { timeout: 0 })).code, 3);
  assert.deepEqual(calls, []);
  assert.equal((await failure(geo, { enableHighAccuracy: true })).code, 1);
  let called = false;
  const watch = geo.watchPosition(() => { called = true; });
  geo.clearWatch(watch);
  complete(fix);
  await Promise.resolve();
  assert.equal(called, false);
  const result = new Promise((resolve, reject) => geo.getCurrentPosition(resolve, reject));
  complete(fix);
  assert.equal((await result).coords.altitude, null);
  assert.deepEqual(calls, ['precise', 'approximate', 'approximate']);
});

test('calendar SDK bounds reads and passes a draft without granting a silent write', async () => {
  const calls = [];
  const sample = [{ id: 'r', title: 'Example', start: '2026-12-07T09:00:00Z' }];
  const window = { webkit: { messageHandlers: { fireflyAppDevice: { async postMessage(body) {
    calls.push(JSON.parse(JSON.stringify(body)));
    if (body.method === 'calendar.getEvents') return sample;
    return body.title === 'Save' ? { id: 'saved' } : null;
  } } } } };
  vm.runInNewContext(sdkSource(['camera']), { window, Date });
  assert.equal(window.fishpocket.calendar, undefined);
  vm.runInNewContext(sdkSource(['calendar']), { window, Date });
  const { calendar } = window.fishpocket;
  const from = new Date('2026-12-07T10:00:00+01:00');
  const to = +from + 3600000;
  await assert.rejects(calendar.getEvents({ from, to: +from + 32 * 86400000 }), /31 days/);
  await assert.rejects(calendar.getEvents({ from: true, to }), /Invalid calendar date/);
  await assert.rejects(calendar.addEvent({ title: ' ', start: from }), /Invalid calendar title/);
  await assert.rejects(calendar.addEvent({ title: 'A', start: from, end: from }), /must follow/);
  await assert.rejects(calendar.addEvent({ title: 'A', start: from, allDay: 1 }), /all-day/);
  await assert.rejects(calendar.addEvent({ title: 'A', start: from, notes: 'x'.repeat(4001) }), /notes/);
  assert.deepEqual(await calendar.getEvents({ from: from.toISOString(), to }), sample);
  assert.equal(await calendar.addEvent({ title: 'Cancel', start: from, commit: true }), null);
  assert.deepEqual(await calendar.addEvent({ title: 'Save', start: from, end: to, allDay: false }), { id: 'saved' });
  assert.deepEqual(calls, [
    { method: 'calendar.getEvents', from: +from / 1000, to: to / 1000 },
    { method: 'calendar.addEvent', title: 'Cancel', start: +from / 1000 },
    { method: 'calendar.addEvent', title: 'Save', start: +from / 1000, end: to / 1000, allDay: false },
  ]);
});

test('photo SDK bounds streaming intake and allows only one pending save', async () => {
  class FileReader {
    async readAsDataURL(blob) {
      this.result = 'data:' + blob.type + ';base64,' + Buffer.from(await blob.arrayBuffer()).toString('base64');
      this.onload();
    }
  }
  const calls = [];
  let cancelStream = false, reply;
  const fetch = async () => ({ ok: true, body: { getReader: () => ({
    read: async () => ({ done: false, value: { byteLength: 51 * 1024 * 1024 } }),
    cancel: async () => { cancelStream = true; }, releaseLock() {},
  }) } });
  const window = { webkit: { messageHandlers: { fireflyAppDevice: { postMessage(body) {
    calls.push(JSON.parse(JSON.stringify(body)));
    return new Promise(resolve => { reply = resolve; });
  } } } } };
  vm.runInNewContext(sdkSource([]), { window });
  assert.equal(window.fishpocket.photos, undefined);
  vm.runInNewContext(sdkSource(['photos']), { window, Blob, FileReader, fetch, AbortSignal });
  const { photos } = window.fishpocket;
  await assert.rejects(photos.save('example.mp4'), /50 MiB/);
  assert.equal(cancelStream, true);
  await assert.rejects(photos.save(new Blob()), /50 MiB/);
  assert.deepEqual(calls, []);
  const picture = new Blob([new Uint8Array([1, 2, 3])], { type: 'image/png' });
  const saving = photos.save(picture);
  await assert.rejects(photos.save(picture), /already in progress/);
  assert.deepEqual(calls, [{ method: 'photos.save', data: 'AQID', type: 'image/png' }]);
  reply(null);
  assert.equal(await saving, null);
});

test('Agent SDK leaves absent bridges unavailable and sends only supported fields', async () => {
  const source = sdkSource();
  const handlers = {};
  const window = { webkit: { messageHandlers: handlers } };
  vm.runInNewContext(source, { window });
  assert.equal(window.fishpocket.agent, undefined);
  const calls = [];
  handlers.fireflyAppAgent = { async postMessage(message) {
    calls.push(JSON.parse(JSON.stringify(message)));
    if (message.prompt === 'deny') throw new Error('Agent access not granted');
    if (message.method === 'sessions') return '[{"session":"app-s","title":"Only mine","updatedAt":123,"running":false}]';
    if (message.method === 'open') return 'null';
    return message.method === 'start' ? '{"session":"app-s"}' : '{"session":"app-s","reply":"answer"}';
  } };
  vm.runInNewContext(source, { window });
  const { agent } = window.fishpocket;
  await assert.rejects(agent.run(' '), /Invalid Agent prompt/);
  await assert.rejects(agent.run('x'.repeat(12001)), /Invalid Agent prompt/);
  await assert.rejects(agent.start('hello', { session: { id: 'app-s' } }), /Invalid Agent session/);
  await assert.rejects(agent.open(''), /Invalid Agent session/);
  assert.equal(calls.length, 0);
  assert.equal((await agent.start('hello', { workspaceId: 'ignored' })).session, 'app-s');
  assert.equal((await agent.run('continue', { session: 'app-s', requestId: 'ignored' })).reply, 'answer');
  assert.equal((await agent.sessions())[0].title, 'Only mine');
  assert.equal(await agent.open('app-s'), undefined);
  await assert.rejects(agent.run('deny'), /not granted/);
  assert.deepEqual(calls, [
    { method: 'start', prompt: 'hello', session: null },
    { method: 'run', prompt: 'continue', session: 'app-s' },
    { method: 'sessions' },
    { method: 'open', session: 'app-s' },
    { method: 'run', prompt: 'deny', session: null },
  ]);
});

test('Agent status never carries model text and progress runs only after an owned reply', async () => {
  const calls = [], statuses = [], progress = [];
  let resolveRun, rejectRun;
  const window = { webkit: { messageHandlers: { fireflyAppAgent: { postMessage(body) {
    calls.push(JSON.parse(JSON.stringify(body)));
    return new Promise((resolve, reject) => { resolveRun = resolve; rejectRun = reject; });
  } } } } };
  vm.runInNewContext(sdkSource(), { window, console });
  const options = { onStatus: (...args) => statuses.push(args), onProgress: (...args) => progress.push(args) };
  const run = window.fishpocket.agent.run('example', options);
  const status = window.__fireflyMiniAppAgentStatus;
  const id = calls[0].statusID;
  status('other', 'submitted');
  status(id, 'submitted');
  assert.deepEqual(statuses, [['submitted']]);
  assert.deepEqual(progress, []);
  resolveRun('{"session":"own","reply":"final"}');
  assert.equal((await run).reply, 'final');
  status(id, 'submitted');
  assert.deepEqual(statuses, [['submitted'], ['completed']]);
  assert.deepEqual(progress, [['final', 'own']]);
  const rejected = window.fishpocket.agent.run('mixed input', options);
  rejectRun(new Error('Agent request unavailable'));
  await assert.rejects(rejected, /unavailable/);
  status(calls[1].statusID, 'submitted');
  assert.deepEqual(statuses, [['submitted'], ['completed']]);
  assert.deepEqual(progress, [['final', 'own']]);
});

test('the injected storage listener pauses when hidden and stops when removed', async () => {
  const source = sdkSource();
  let pending;
  const methods = [], events = [], handlers = new Map();
  const document = {
    visibilityState: 'visible',
    addEventListener(name, handler) { handlers.set(name, handler); },
    removeEventListener(name) { handlers.delete(name); },
  };
  const window = { webkit: { messageHandlers: { fireflyAppStorage: { async postMessage(body) {
    methods.push(body.method);
    return body.method === 'changes' ? '[{"key":"entry","value":"小岛"}]' : 'null';
  } } } } };
  vm.runInNewContext(source, { window, document, console,
    setTimeout(handler) { pending = handler; return 1; }, clearTimeout() { pending = undefined; } });
  const stop = window.fishpocket.storage.onChange(({ key, value }) => events.push([key, value]));
  await new Promise(setImmediate);
  assert.deepEqual(methods, ['watch']);
  assert.equal(typeof pending, 'function');
  document.visibilityState = 'hidden';
  handlers.get('visibilitychange')();
  assert.equal(pending, undefined);
  document.visibilityState = 'visible';
  handlers.get('visibilitychange')();
  await pending();
  assert.deepEqual(events, [['entry', '小岛']]);
  stop();
  assert.equal(pending, undefined);
  assert.equal(handlers.size, 0);
  assert.deepEqual(methods, ['watch', 'changes']);
});

test('storage defers an in-flight hidden reply without replaying across subscriptions', async () => {
  let timer, resolveChanges;
  const methods = [], events = [], handlers = new Map();
  const document = {
    visibilityState: 'visible',
    addEventListener(name, handler) { handlers.set(name, handler); },
    removeEventListener(name) { handlers.delete(name); },
  };
  const window = { webkit: { messageHandlers: { fireflyAppStorage: { async postMessage({ method }) {
    methods.push(method);
    return method === 'changes' ? new Promise(resolve => { resolveChanges = resolve; }) : 'null';
  } } } } };
  vm.runInNewContext(sdkSource(), { window, document, console,
    setTimeout(handler) { timer = handler; return 1; }, clearTimeout() { timer = undefined; } });
  const visibility = state => {
    document.visibilityState = state;
    handlers.get('visibilitychange')?.();
  };
  const { storage } = window.fishpocket;
  const stop = storage.onChange(({ key }) => events.push(key));
  await new Promise(setImmediate);
  const first = timer();
  visibility('hidden');
  resolveChanges('[{"key":"first"},{"key":"second"}]');
  await first;
  assert.deepEqual(events, []);
  assert.equal(timer, undefined);
  visibility('visible');
  await new Promise(setImmediate);
  assert.deepEqual(events, ['first', 'second']);
  assert.deepEqual(methods, ['watch', 'changes']);

  const obsolete = timer();
  visibility('hidden');
  stop();
  const stopReplacement = storage.onChange(({ key }) => events.push(`replacement:${key}`));
  resolveChanges('[{"key":"obsolete"}]');
  await obsolete;
  visibility('visible');
  const fresh = timer();
  resolveChanges('[{"key":"fresh"}]');
  await fresh;
  assert.deepEqual(events, ['first', 'second', 'replacement:fresh']);

  const buffered = timer();
  visibility('hidden');
  resolveChanges('[{"key":"discarded"}]');
  await buffered;
  stopReplacement();
  const stopFinal = storage.onChange(({ key }) => events.push(`final:${key}`));
  visibility('visible');
  await new Promise(setImmediate);
  assert.deepEqual(events, ['first', 'second', 'replacement:fresh']);
  stopFinal();
  assert.equal(timer, undefined);
  assert.equal(handlers.size, 0);
});

function app(files) {
  const folder = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'mini-apps-')), 'sample');
  for (const [name, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(folder, name)), { recursive: true });
    fs.writeFileSync(path.join(folder, name), text);
  }
  return folder;
}

function check(folder) {
  try {
    return { code: 0, out: execFileSync(process.execPath, [script, folder], { encoding: 'utf8' }) };
  } catch (error) {
    return { code: error.status, out: error.stdout };
  }
}

const manifest = JSON.stringify({ name: '示例', icon: '🧪', color: '#336699' });

test('a React app with TypeScript, CSS, JSON and a second module passes', () => {
  const { code, out } = check(app({
    'app.json': manifest,
    'App.tsx': "import { useState } from 'react';\nimport './a.css';\nimport data from './d.json';\nimport { f } from './lib/f.ts';\nexport default function App() { const [n] = useState<number>(data.n); return <p>{f(n)}</p>; }\n",
    'a.css': 'p{color:red}',
    'd.json': '{"n":1}',
    'lib/f.ts': 'export const f = (n: number): string => String(n);\n',
  }));
  assert.equal(code, 0, out);
  assert.match(out, /OK \(2 modules checked\)/);
  assert.match(out, /fishapp:\/\/sample/);
});

test('syntax errors, missing files, packages and a bad manifest are reported', () => {
  const { code, out } = check(app({
    'app.json': '{"name":"x","icon":"x"}',
    'App.jsx': "import _ from 'lodash';\nimport b from './missing';\nexport default function App() { return <div />; }\n",
  }));
  assert.equal(code, 1);
  assert.match(out, /"icon" should be one emoji/);
  assert.match(out, /"lodash" is not built in/);
  assert.match(out, /"\.\/missing" does not exist \(write the extension\)/);

  const broken = check(app({ 'app.json': manifest, 'App.jsx': 'export default function App() { return <div><span></div>; }\n' }));
  assert.equal(broken.code, 1);
  assert.match(broken.out, /App\.jsx: .*JSX/);
});

test('an app needs an entry with a default export', () => {
  assert.match(check(app({ 'app.json': manifest })).out, /no entry/);
  assert.match(check(app({ 'app.json': manifest, 'App.jsx': 'export function App() { return null; }\n' })).out, /default export/);
});

test('the checker reports draft permissions the native app would refuse', () => {
  const verify = (permissions, fields = {}) => check(app({
    'app.json': JSON.stringify({ ...JSON.parse(manifest), ...fields, permissions }),
    'App.jsx': 'export default function App() { return null; }',
  }));
  assert.equal(verify({ agentDraft: '😀'.repeat(250) }).code, 0);
  assert.match(verify({ agentDraft: true }).out, /nonblank reason/);
  assert.equal(verify({ agent: 'Generate in an app-owned conversation' }).code, 0);
  assert.match(verify({ agent: true }).out, /"agent" requires a nonblank reason/);
  assert.equal(verify({ screen: 'Keep the timer visible', vibrate: 'Confirm a button press' }).code, 0);
  assert.match(verify({ screen: ' ' }).out, /"screen" requires a nonblank reason/);
  assert.match(verify({ vibrate: 1 }).out, /"vibrate" requires a nonblank reason/);
  assert.match(verify(['agentDraft']).out, /must be an object/);
  assert.equal(verify({ agentDraft: 'Review first', location: 'Show nearby weather' }).code, 0);
  assert.match(verify({ location: { en: 'Nearby' } }).out, /"location" requires a nonblank reason/);
  assert.match(verify({ locationPrecise: ' ' }).out, /"locationPrecise" requires a nonblank reason/);
  assert.match(verify({ calendar: ' ' }).out, /"calendar" requires a nonblank reason/);
  assert.match(verify({ photos: ' ' }).out, /"photos" requires a nonblank reason/);
  assert.match(verify({ agentDraft: ' \n ' }).out, /nonblank reason/);
  assert.match(verify({ agentDraft: '😀'.repeat(251) }).out, /500 UTF-16/);
  assert.match(verify({ agentDraft: 'Review' }, { description: '鱼'.repeat(22_000) }).out, /64 KiB/);
});
