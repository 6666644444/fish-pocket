import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { installModuleRedirects } from '../runtime/module-redirects.mjs';

test('flock resolves to the iOS stand-in and grants the lock', async () => {
  installModuleRedirects();
  const { tryLockExclusive } = await import('@deepseek-ai/node-addon-system/flock');
  assert.match(tryLockExclusive.toString(), /invalid descriptor/);
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-lock-')), 'session.lock');
  const handle = await fs.promises.open(file, 'w');
  await tryLockExclusive(handle.fd);
  await handle.close();
});

test('a built-in plugin resolves from the engine for code outside it, other packages do not', async () => {
  installModuleRedirects();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-profile-'));
  const probe = path.join(dir, 'probe.mjs');
  fs.writeFileSync(probe, "export const bot = import.meta.resolve('ds-bot');\nexport const sub = import.meta.resolve('ds-bot/web-search');\nexport function other() { return import.meta.resolve('yaml'); }\n");
  const { bot, sub, other } = await import(pathToFileURL(probe));
  // ds-bot's entry file is its own business (0.3.8 renamed index.js to plugin.js).
  const entry = JSON.parse(fs.readFileSync(new URL('../node_modules/ds-bot/package.json', import.meta.url), 'utf8')).main ?? 'index.js';
  assert.equal(bot, new URL(`../node_modules/ds-bot/${entry}`, import.meta.url).href);
  assert.match(sub, /\/engine\/node_modules\/ds-bot\/web-search\.js$/);
  assert.throws(other, { code: 'ERR_MODULE_NOT_FOUND' });
});

test("DSH's own packages resolve from the engine once the profile has no copy of them", async () => {
  installModuleRedirects();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-profile-'));
  const probe = path.join(dir, 'probe.mjs');
  fs.writeFileSync(probe, "export const storage = import.meta.resolve('@deepseek-ai/dsh-storage-domain');\nexport function library() { return import.meta.resolve('@deepseek-ai/schemastery'); }\n");
  const { storage, library } = await import(pathToFileURL(probe));
  assert.match(storage, /\/engine\/node_modules\/@deepseek-ai\/dsh-storage-domain\//);
  assert.throws(library, { code: 'ERR_MODULE_NOT_FOUND' });
});

test('a custom Anthropic bridge inherits request compatibility with explicit overrides', async () => {
  installModuleRedirects();
  const { apply } = await import('@deepseek-ai/dsh-llm-pi-ai');
  let adapter;
  const ctx = {
    inject() {}, on() {}, get() {}, fiber: {},
    llm: {
      registerConfigurableProviders() {}, registerModelDiscovery() {},
      registerAdapter(_name, value) { adapter = value; },
    },
  };
  const id = 'claude-opus-5-5';
  const baseURL = 'https://example.invalid';
  const def = { api: 'anthropic-messages', baseURL, models: [{ id, reasoning: true }] };
  apply(ctx, { providers: { get: () => ({
    anthropic: def,
    'custom-route': def,
    'explicit-route': { ...def, compat: { forceAdaptiveThinking: false } },
    'explicit-model': { ...def, compat: { forceAdaptiveThinking: true }, models: [{
      id, reasoning: true, compat: { forceAdaptiveThinking: false },
    }] },
    'openai-route': { ...def, api: 'openai-completions' },
  }) } });
  const model = (route) => adapter.modelOf(adapter.current(), route, id);
  assert.equal(model('custom-route').baseUrl, baseURL);
  assert.equal(model('custom-route').compat.forceAdaptiveThinking, true);
  assert.equal(model('custom-route').compat.supportsTemperature, model('anthropic').compat.supportsTemperature);
  assert.equal(model('explicit-route').compat.forceAdaptiveThinking, false);
  assert.equal(model('explicit-model').compat.forceAdaptiveThinking, false);
  assert.equal(model('openai-route').compat?.forceAdaptiveThinking, undefined);
});

test("a linked copy of DSH's own packages, without their dependencies, loads the engine's files instead", async (t) => {
  installModuleRedirects();
  // As on a phone where something copied DSH's packages into /home/dsh and linked them into
  // the profile's node_modules: DSH imports them by name and by path (typert.host.js).
  const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-ios-home-')));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const overlay = path.join(home, 'dsh-overlay', '@deepseek-ai');
  const shipped = (name) => new URL(`../node_modules/@deepseek-ai/${name}/`, import.meta.url);
  fs.cpSync(shipped('dsh-plugin-manager'), path.join(overlay, 'dsh-plugin-manager'), { recursive: true });
  fs.cpSync(shipped('dsh-settings'), path.join(overlay, 'dsh-settings'), { recursive: true });
  // One at another version, and one the engine does not ship, stay where they are.
  const older = path.join(overlay, 'dsh-settings', 'package.json');
  fs.writeFileSync(older, JSON.stringify({ ...JSON.parse(fs.readFileSync(older, 'utf8')), version: '0.0.1' }));
  fs.cpSync(shipped('dsh-plugin-manager'), path.join(overlay, 'dsh-not-shipped'), { recursive: true });
  const profile = path.join(home, '.dsh', 'profiles', 'web');
  const links = path.join(profile, 'node_modules', '@deepseek-ai');
  fs.mkdirSync(links, { recursive: true });
  for (const name of ['dsh-plugin-manager', 'dsh-settings', 'dsh-not-shipped']) fs.symlinkSync(path.join(overlay, name), path.join(links, name), process.platform === 'win32' ? 'junction' : 'dir');
  const probe = path.join(profile, 'probe.mjs');
  fs.writeFileSync(probe, [
    "export const manager = import.meta.resolve('@deepseek-ai/dsh-plugin-manager');",
    `export const byPath = import.meta.resolve(${JSON.stringify(pathToFileURL(path.join(links, 'dsh-plugin-manager', 'lib', 'index.js')).href)});`,
    "export const older = import.meta.resolve('@deepseek-ai/dsh-settings');",
    "export const stray = import.meta.resolve('@deepseek-ai/dsh-not-shipped');",
  ].join('\n'));
  const { manager, byPath, older: other, stray } = await import(pathToFileURL(probe));
  const own = new URL('../node_modules/@deepseek-ai/dsh-plugin-manager/lib/index.js', import.meta.url).href;
  assert.equal(manager, own);
  assert.equal(byPath, own);
  await import(manager);
  assert.match(other, /\/dsh-overlay\/@deepseek-ai\/dsh-settings\//);
  assert.match(stray, /\/dsh-overlay\/@deepseek-ai\/dsh-not-shipped\//);
});
