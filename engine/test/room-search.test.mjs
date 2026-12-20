import assert from 'node:assert/strict';
import test from 'node:test';
import { searchGroupBook } from '../node_modules/ds-bot/src/host/group-search.js';

test('room search can page past a full raw page of hidden matches without dropping an older result', () => {
  const card = '~~~firefly-view\n{"version":1,"fallback":"visible","root":{"type":"text","text":"hidden"}}\n~~~';
  const rows = [
    { seq: 1, text: 'visible hidden', who: 'User' },
    { seq: 2, event: 'notice', text: 'visible hidden' },
    ...Array.from({ length: 20 }, (_, i) => ({ seq: i + 3, text: card, botId: 'b', who: 'Bot' })),
  ];
  const words = 'HIDDEN visible';
  const page = searchGroupBook(rows, words);
  assert.equal(page.hasMore, true);
  assert.equal(page.results.length, 20);
  assert.equal(page.results.at(-1).seq, 3);
  const older = searchGroupBook(rows, words, { before: page.results.at(-1).seq });
  assert.deepEqual(older, searchGroupBook(rows, words, { offset: page.results.length }));
  assert.equal(older.hasMore, false);
  assert.deepEqual(older.results.map(hit => hit.seq), [1]);
  assert.equal(older.results[0].after.text, card); // neighbors need independent redaction
  assert.equal(older.results[0].after.botId, 'b');
  assert.deepEqual(searchGroupBook(rows, 'missing visible').results, []);
});
