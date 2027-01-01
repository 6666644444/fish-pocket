import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';
import { Script } from 'node:vm';
import { patchInstalledModule } from '../runtime/package-compatibility.mjs';
import { prepareViewClients } from '../../scripts/bundle-view-clients.mjs';

// This process deliberately does not install Fish's module hook. Pin the
// original boundary separately so upgrades cannot silently invalidate a fix.
test('unmodified upstream web card limit counts serialized UTF-8 bytes, including the title', async () => {
  const { checkShownView } = await import('deep-view/core');
  const title = '示意图';
  const view = { type: 'html', summary: '可拖动', html: '<input type="range">' };
  view.html += ' '.repeat(8192 - Buffer.byteLength(JSON.stringify(view) + title));
  assert.deepEqual(checkShownView(title, view).view, view);
  assert.equal(checkShownView(title + 'a', view).error, 'The view is 8193 bytes; the limit is 8192.');
});

function stage(t) {
  const root = mkdtempSync(join(tmpdir(), 'fish-views-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const dir = pathToFileURL(join(root, 'node_modules') + '/');
  const files = ['ds-bot/src/host/prompt.js', 'deep-view/src/core/views.js', 'deep-view/src/core/tool-schema.js',
    'ds-bot/client.js', 'deep-view/client.js'];
  for (const file of files) {
    const url = new URL(file, dir);
    mkdirSync(new URL('.', url), { recursive: true });
    writeFileSync(url, readFileSync(new URL('../node_modules/' + file, import.meta.url)));
  }
  return dir;
}

test('the packaged clients agree with Fish on large cards and the original component rules', t => {
  const dir = stage(t);
  const prompt = new URL('ds-bot/src/host/prompt.js', dir);
  const raw = readFileSync(prompt, 'utf8');
  const { source } = patchInstalledModule(prompt.href, { source: raw, format: 'module' });
  assert.match(source, /Send the complete view directly/);
  assert.doesNotMatch(source, /limited to 8 KB/);
  assert.match(source, /Never collect a key, token, or password/);
  prepareViewClients(dir);
  assert.equal(readFileSync(prompt, 'utf8'), raw);
  for (const name of ['ds-bot', 'deep-view']) {
    const client = readFileSync(new URL(name + '/client.js', dir), 'utf8');
    new Script(client); // syntax check the full module, without instantiating the UI
    const layout = client.indexOf('var LAYOUT = ["stack", "row"];');
    const start = client.lastIndexOf('src/core/formula.js\n', layout);
    const end = client.indexOf('\n// ', layout);
    assert.ok(start >= 0 && layout > start && end > layout);
    // Evaluate only the pinned package's pure validator, never card HTML.
    const check = new Script(client.slice(client.indexOf('\n', start), end) + '\ncheckShownView').runInNewContext();
    const view = { type: 'html', html: '示意'.repeat(22000), summary: 'demo' };
    assert.equal(check('card', view).view.html, view.html);
    assert.match(check('', { ...view, summary: '' }).error, /summary/);
    assert.match(check('', { ...view, unexpected: 1 }).error, /unexpected/);
    const form = { type: 'stack', children: [view, { type: 'confirm', id: 'done' }] };
    assert.equal(check('', form).interactive, true);
    assert.equal(check('', view).interactive, false);
  }
});

test('package drift aborts assembly before either browser bundle changes', t => {
  const dir = stage(t);
  const first = new URL('deep-view/client.js', dir);
  const second = new URL('ds-bot/client.js', dir);
  const before = readFileSync(first, 'utf8');
  const drift = readFileSync(second, 'utf8') + '\n// different release\n';
  writeFileSync(second, drift);
  const original = { source: drift, format: 'module' };
  assert.equal(patchInstalledModule(second.href, original), original);
  assert.throws(() => prepareViewClients(dir), /ds-bot\/client.js/);
  assert.equal(readFileSync(first, 'utf8'), before);
  assert.equal(readFileSync(second, 'utf8'), drift);
});
