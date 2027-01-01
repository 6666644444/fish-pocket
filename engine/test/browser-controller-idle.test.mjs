import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

test('the actual controller bundle stays dormant on an ordinary page including hidden lifecycle calls', async () => {
  const source = fs.readFileSync(new URL('../../app/DshIOS/Browser/PageController.js', import.meta.url), 'utf8');
  let domAccesses = 0;
  const world = { get document() { domAccesses++; throw new Error('touched the DOM before use'); } };
  vm.runInNewContext(source, world, { timeout: 1000 });
  const api = world.__dshBrowser;
  assert.equal(api.indexed(), false);
  for (const done of [true, false]) await api.presence({ shown: false, done });
  assert.equal(domAccesses, 0);
  assert.ok(Object.isFrozen(api));
  for (const name of ['read', 'click', 'focus', 'stage', 'dropUpload', 'beginUpload', 'upload', 'presence']) {
    assert.equal(typeof api[name], 'function', name);
  }
});
