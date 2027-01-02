import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { LearningStore } from '../plugins/learning/store.mjs';
import Learning, { METHODS, ROUTE, call } from '../plugins/learning/index.mjs';

/** A context that keeps the routes and the pre-step handler the plugin registers. */
function fakeContext(config) {
  const routes = new Map();
  const handlers = new Map();
  const disposers = [];
  const ctx = {
    effect: (run) => { const dispose = run(); if (typeof dispose === 'function') disposers.push(dispose); },
    on: (name, handler) => { handlers.set(name, handler); },
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => routes.delete(route.path); } } },
  };
  new Learning(ctx, config);
  return { routes, preStep: handlers.get('agent/pre-step'), dispose: () => disposers.reverse().forEach((d) => d()) };
}

async function post(routes, method, body) {
  const route = routes.get(`${ROUTE}/${method}`);
  assert.ok(route, `route for ${method}`);
  assert.deepEqual(route.methods, ['POST']);
  const response = await route.fetch(new Request(`http://x${ROUTE}/${method}`, {
    method: 'POST', body: typeof body === 'string' ? body : JSON.stringify(body ?? {}),
  }));
  return { status: response.status, body: await response.json() };
}

const library = () => path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-plugin-')), 'learning', 'learning.db');

test('every method has a route under /api/learning, and they go away on dispose', () => {
  const { routes, dispose } = fakeContext({ file: library() });
  assert.deepEqual([...routes.keys()].sort(), Object.keys(METHODS).map((m) => `${ROUTE}/${m}`).sort());
  dispose();
  assert.equal(routes.size, 0);
});

test('nothing is opened until the first request', () => {
  const file = library();
  const { dispose } = fakeContext({ file });
  assert.equal(fs.existsSync(path.dirname(file)), false);
  dispose();
});

test('a round trip over the routes', async () => {
  const file = library();
  const { routes, dispose } = fakeContext({ file });
  const status = await post(routes, 'status');
  assert.equal(status.status, 200);
  assert.equal(status.body.result.search, 'trigram');
  assert.ok(fs.existsSync(file));

  const book = (await post(routes, 'notebooks.create', { title: '化学' })).body.result;
  const note = (await post(routes, 'notes.create', { notebookId: book.id, title: '氧化还原', body: '失电子被氧化' })).body.result;
  assert.equal(note.notebookId, book.id);
  const found = await post(routes, 'notes.search', { query: '被氧化' });
  assert.deepEqual(found.body.result.results.map((r) => r.id), [note.id]);
  const memory = (await post(routes, 'memories.create', { content: '化学方程式要配平' })).body.result;
  assert.equal((await post(routes, 'memories.update', { id: memory.id, content: '先配平再写条件' })).body.result.content, '先配平再写条件');
  assert.deepEqual((await post(routes, 'memories.clear')).body.result, { deleted: 1 });
  assert.equal((await post(routes, 'notes.get', { id: note.id })).status, 200, 'clearing memories leaves notes');
  dispose();
});

test('errors carry a kind and the matching status', async () => {
  const { routes, dispose } = fakeContext({ file: library() });
  assert.deepEqual(await post(routes, 'notes.get', '{not json'), {
    status: 400, body: { error: { kind: 'invalid', message: 'the body is not JSON' } },
  });
  assert.equal((await post(routes, 'notes.get', [])).status, 400);
  assert.equal((await post(routes, 'notes.get', { id: 'x' })).body.error.kind, 'invalid');
  const missing = await post(routes, 'notebooks.get', { id: 42 });
  assert.equal(missing.status, 404);
  assert.equal(missing.body.error.kind, 'not-found');
  dispose();
});

test('a library that cannot be opened answers 409 or 503, not a crash', async () => {
  const file = library();
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, 'this is not sqlite');
  const { routes, dispose } = fakeContext({ file });
  const answer = await post(routes, 'status');
  assert.ok([409, 500, 503].includes(answer.status));
  assert.ok(answer.body.error.message);
  dispose();
  const unknown = call(() => { throw new Error('never'); }, 'nope', {});
  assert.equal(unknown.status, 404);
});

const expected = (row) => ({ id: row.id, expectedRevision: row.editRevision });
const inBook = (book) => ({ notebookId: book.id, expectedNotebook: book.editIdentity });

async function editorLibrary(t) {
  const file = library();
  const { routes, dispose } = fakeContext({ file, storeOptions: { now: () => 1234 } });
  t.after(dispose);
  const send = (method, params) => post(routes, method, params);
  const ok = async (method, params) => {
    const reply = await send(method, params);
    assert.equal(reply.status, 200, JSON.stringify(reply.body.error));
    return reply.body.result;
  };
  const conflict = async (method, params) => {
    const reply = await send(method, params);
    assert.deepEqual([reply.status, reply.body.error?.kind], [409, 'conflict'], method);
  };
  const seed = async () => {
    const b = await ok('notebooks.create', { title: '物理' });
    await ok('notes.create', { notebookId: b.id, title: '速度', body: '匀速直线运动' });
    const [book] = await ok('notebooks.list');
    const [note] = await ok('notes.list', inBook(book));
    return { book, note };
  };
  return { file, ok, conflict, seed, ...await seed() };
}

test('a stale flashcard screen cannot remove a reused card from another book, export changed content or write into a replacement', async t => {
  const { book, ok, conflict, note } = await editorLibrary(t);
  const parent = inBook(book);
  const input = { ...parent, front: 'Q', back: 'A' };
  const first = await ok('flashcards.createChecked', input);
  const other = await ok('notebooks.create', { title: 'unrelated' });
  const old = await ok('flashcards.deck', parent);
  assert.equal((await ok('flashcards.count', parent)), 1);
  assert.deepEqual(old.items, [first]);
  assert.ok(old.revision);
  const action = { ...parent, expectedRevision: old.revision };
  const exported = await ok('flashcards.exportAnkiChecked', action);
  assert.equal(exported.count, 1);
  assert.ok(exported.text.includes('Q\tA\t'));
  await ok('flashcards.delete', { id: first.id });
  const reused = await ok('flashcards.create', { notebookId: other.id, front: 'other', back: 'B' });
  assert.equal(first.id, reused.id);
  await conflict('flashcards.deleteChecked', { ...action, id: first.id });
  await conflict('flashcards.exportAnkiChecked', action);
  const empty = await ok('flashcards.deck', parent);
  assert.notEqual(empty.revision, old.revision);
  await conflict('flashcards.deleteChecked', { ...parent, expectedRevision: empty.revision, id: reused.id });
  assert.deepEqual(await ok('flashcards.list', { notebookId: other.id }), [reused]);
  const second = await ok('flashcards.createChecked', input);
  const full = await ok('flashcards.deck', parent);
  await ok('notes.update', { id: note.id, title: 'unrelated note change' });
  assert.equal((await ok('flashcards.deck', parent)).revision, full.revision);
  await ok('flashcards.deleteChecked', { ...parent, id: second.id, expectedRevision: full.revision });
  await ok('notebooks.delete', { id: other.id });
  await ok('notebooks.delete', { id: book.id });
  assert.equal((await ok('notebooks.create', { title: 'replacement' })).id, book.id);
  for (const name of ['count', 'deck', 'createChecked', 'deleteChecked', 'exportAnkiChecked']) {
    await conflict('flashcards.' + name, { ...input, ...action, id: first.id });
  }
  assert.deepEqual(await ok('flashcards.list', { notebookId: book.id }), []);
});

test('a path can be refreshed after a step but a stale node edit or confirmation cannot alter its successor', async t => {
  const { ok, conflict } = await editorLibrary(t);
  const create = { title: 'Algebra', nodes: [{ title: 'A' }, { title: 'B', prerequisites: [1] }] };
  await ok('mastery.create', create);
  const [initial] = await ok('mastery.listChecked');
  const identity = { id: initial.id, expectedIdentity: initial.editIdentity };
  const first = await ok('mastery.getChecked', identity);
  assert.ok(first.editRevision && first.editIdentity);
  assert.equal(initial.editRevision, first.editRevision);
  const params = { ...expected(first), ordinal: 1, status: 'mastered', masteryScore: 1 };
  const fresh = await ok('mastery.updateNodeChecked', params);
  assert.deepEqual(fresh.nodes.map(n => n.status), ['mastered', 'available']);
  assert.equal(first.editIdentity, fresh.editIdentity);
  assert.notEqual(first.editRevision, fresh.editRevision);
  assert.deepEqual(await ok('mastery.getChecked', identity), fresh);
  await conflict('mastery.updateNodeChecked', { ...params, status: 'learning' });
  await conflict('mastery.deleteChecked', expected(initial));
  await ok('mastery.updateNode', { pathId: initial.id, ordinal: 2, status: 'learning' });
  await conflict('mastery.deleteChecked', expected(fresh));
  const current = await ok('mastery.getChecked', identity);
  await ok('mastery.deleteChecked', expected(current));
  const next = await ok('mastery.create', { ...create, title: 'replacement' });
  assert.equal(next.id, initial.id);
  await conflict('mastery.getChecked', identity);
  await conflict('mastery.updateNodeChecked', { ...params, ...expected(current) });
  await conflict('mastery.deleteChecked', expected(current));
  assert.deepEqual(await ok('mastery.get', { id: next.id }), next);
});

test('a visual opened or deleted from a stale page never resolves to a replacement with the same id', async t => {
  const { ok, conflict } = await editorLibrary(t);
  const input = { title: 'diagram', kind: 'svg', code: '<svg/>' };
  const saved = await ok('visuals.create', input);
  const [v] = await ok('visuals.page', { limit: 20 });
  assert.ok(v.editRevision);
  assert.equal((await ok('visuals.getChecked', expected(v))).code, input.code);
  await ok('visuals.deleteChecked', expected(v));
  const replacement = await ok('visuals.create', { ...input, code: '<svg><!--second--></svg>' });
  assert.equal(replacement.id, saved.id);
  await conflict('visuals.getChecked', expected(v));
  await conflict('visuals.deleteChecked', expected(v));
  await conflict('visuals.deleteChecked', { id: replacement.id });
  assert.equal((await ok('visuals.get', { id: replacement.id })).code, replacement.code);
});

test('deleting the whole library checks the reviewed counts, backup changes and even a same-count update', async t => {
  const { ok, conflict, book, note } = await editorLibrary(t);
  await ok('flashcards.create', { notebookId: book.id, front: 'f', back: 'b' });
  await ok('mastery.create', { title: 'path', nodes: [{ title: 'A' }] });
  await ok('visuals.create', { title: 'figure', kind: 'svg', code: '<svg/>' });
  const review = () => ok('data.reviewDeletion');
  const request = row => ({ confirm: 'delete-learning-data', expectedRevision: row.revision });
  const first = await review();
  assert.ok(first.revision);
  assert.deepEqual([first.flashcards, first.paths, first.visuals, first.backups], [1, 1, 1, 0]);
  await ok('notes.update', { id: note.id, title: 'same timestamp and count' });
  await conflict('data.deleteChecked', request(first));
  const second = await review();
  await ok('backup.create');
  await conflict('data.deleteChecked', request(second));
  const third = await review();
  assert.equal(third.backups, 1);
  await ok('data.export');
  await conflict('data.deleteChecked', request(third));
  assert.equal((await ok('notes.get', { id: note.id })).title, 'same timestamp and count');
  await conflict('data.deleteChecked', { confirm: 'delete-learning-data' });
  const final = await review();
  assert.equal((await ok('data.deleteChecked', request(final))).deleted, true);
  await ok('notebooks.create', { title: 'new' });
  await conflict('data.deleteChecked', request(final));
  assert.equal((await ok('data.summary')).notebooks, 1);
});

test('native memory pages report the full deletion count and refuse a stale confirmation', async (t) => {
  const { ok, conflict, book, note } = await editorLibrary(t);
  for (let i = 1; i <= 235; i++) await ok('memories.create', { content: 'revision ' + i });
  const page = offset => ok('memories.page', { limit: 100, offset });
  const confirm = ({ total, revision }) => ({ expectedCount: total, expectedRevision: revision });
  const first = await page(0), second = await page(100), last = await page(200);
  assert.deepEqual([first.items.length, second.items.length, last.items.length], [100, 100, 35]);
  assert.ok(first.snapshot.revision);
  for (const part of [first, second, last]) {
    assert.equal(part.snapshot.total, 235);
    assert.deepEqual(part.snapshot, first.snapshot);
    assert.ok(part.items.every(m => m.editRevision));
  }
  assert.deepEqual([...first.items, ...second.items, ...last.items].map(m => m.id),
    Array.from({ length: 235 }, (_, i) => 235 - i));
  const target = confirm(first.snapshot);
  await conflict('memories.clearChecked', { ...target, expectedCount: 100 });
  await conflict('memories.clearChecked', { expectedCount: 235 });
  await conflict('memories.clearChecked', { expectedRevision: target.expectedRevision });
  const oldest = last.items.at(-1);
  const changed = await ok('memories.updateChecked', { ...expected(oldest), content: 'new value' });
  assert.notEqual(changed.editRevision, oldest.editRevision);
  assert.equal(changed.updatedAt, oldest.updatedAt);
  await conflict('memories.updateChecked', { ...expected(oldest), content: 'stale' });
  await conflict('memories.deleteChecked', expected(oldest));
  await conflict('memories.clearChecked', target);
  const afterEdit = (await page(0)).snapshot;
  assert.equal(afterEdit.total, 235);
  assert.notEqual(afterEdit.revision, first.snapshot.revision);
  await ok('memories.create', { content: 'created during confirmation', source: 'agent' });
  await conflict('memories.clearChecked', confirm(afterEdit));
  const current = await page(0);
  assert.equal(current.snapshot.total, 236);
  assert.deepEqual(await ok('memories.clearChecked', confirm(current.snapshot)), { deleted: 236 });
  await conflict('memories.clearChecked', confirm(current.snapshot));
  assert.equal((await page(0)).snapshot.total, 0);
  assert.equal((await ok('notes.list', inBook(book)))[0].id, note.id);
});

test('memory targets cannot follow an ID reused after deletion or another library opening', async (t) => {
  const { ok, conflict, file } = await editorLibrary(t);
  await ok('memories.create', { content: 'before' });
  const { items: [old], snapshot } = await ok('memories.page');
  const clear = { expectedRevision: snapshot.revision, expectedCount: 1 };
  await ok('memories.deleteChecked', expected(old));
  await ok('memories.create', { content: 'after' });
  const { items: [now], snapshot: latest } = await ok('memories.page');
  assert.equal(now.id, old.id);
  await conflict('memories.deleteChecked', expected(old));
  await conflict('memories.clearChecked', clear);
  const other = new LearningStore(file);
  t.after(() => other.close());
  assert.throws(() => METHODS['memories.deleteChecked']({ store: other }, expected(now)), { kind: 'conflict' });
  other.updateMemory({ id: now.id, content: 'saved elsewhere' });
  await conflict('memories.clearChecked', { expectedCount: 1, expectedRevision: latest.revision });
  await conflict('memories.updateChecked', { ...expected(now), content: 'late edit' });
  assert.equal((await ok('memories.page')).items[0].content, 'saved elsewhere');
});

test('visuals and research lists page across timestamp ties without reading unrelated sessions', (t) => {
  const store = new LearningStore(':memory:', { now: () => 1234 });
  t.after(() => store.close());
  for (let i = 1; i <= 235; i++) {
    store.saveVisual({ title: 'diagram ' + i, kind: 'svg', code: '<svg/>' });
    store.createResearchJob({ topic: 'job ' + i, sessionId: i % 2 ? 'math' : 'arts' });
  }
  const all = Array.from({ length: 235 }, (_, i) => 235 - i);
  for (const key of ['visuals.list', 'research.list']) {
    const rows = [0, 100, 200, 300].flatMap(offset => METHODS[key]({ store }, { limit: 100, offset }));
    assert.deepEqual(rows.map(m => m.id), all);
    assert.ok(rows.every(m => m.code === undefined && m.report === undefined));
  }
  const mine = store.listResearchJobs({ limit: 100, offset: 100 }, sid => sid === 'math');
  assert.deepEqual(mine.map(j => j.id), all.filter(id => id % 2).slice(100));
});

test('a stale editor and search result cannot overwrite or delete a newer same-millisecond note', async (t) => {
  const { ok, conflict, book, note } = await editorLibrary(t);
  const [hit] = (await ok('notes.search', { ...inBook(book), query: '直线运动' })).results;
  const opened = await ok('notes.get', expected(hit));
  assert.equal(opened.editRevision, note.editRevision);
  const newer = await ok('notes.update', { id: note.id, body: '其他渠道已更新' });
  assert.equal(newer.updatedAt, note.updatedAt);
  await conflict('notes.updateChecked', { ...expected(note), body: '过期草稿' });
  await conflict('notes.deleteChecked', expected(note));
  await conflict('notes.get', expected(hit));
  await conflict('notebooks.deleteChecked', expected(book));
  const current = await ok('notes.get', { id: note.id });
  assert.equal(current.body, newer.body);
  const saved = await ok('notes.updateChecked', { ...expected(current), body: '✅ 已复习' });
  assert.equal(saved.body, '✅ 已复习');
  await conflict('notes.updateChecked', { ...expected(current), body: '重复提交' });
  await ok('notes.deleteChecked', expected(saved));
  assert.deepEqual(await ok('notes.list', inBook(book)), []);
});

test('recreated identical note and notebook IDs are not the targets of discarded drafts', async (t) => {
  const { ok, conflict, book, note, seed } = await editorLibrary(t);
  await ok('notebooks.delete', { id: book.id });
  const replacement = await seed();
  assert.equal(replacement.note.id, note.id);
  assert.equal(replacement.book.id, book.id);
  assert.equal(replacement.note.body, note.body);
  assert.equal(replacement.note.createdAt, note.createdAt);
  await conflict('notes.createChecked', { ...inBook(book), body: '新建旧草稿' });
  await conflict('notes.updateChecked', { ...expected(note), title: '旧草稿' });
  await conflict('notes.list', inBook(book));
  await conflict('notes.search', { ...inBook(book), query: '直线' });
  await conflict('notebooks.updateChecked', { ...expected(book), title: '旧名称' });
  await conflict('notebooks.deleteChecked', expected(book));
  assert.deepEqual(await ok('notes.list', inBook(replacement.book)), [replacement.note]);
  const renamed = await ok('notebooks.updateChecked', { ...expected(replacement.book), title: '复习' });
  assert.equal(renamed.title, '复习');
  await ok('notebooks.deleteChecked', expected(renamed));
  assert.deepEqual(await ok('notebooks.list'), []);
});

test('checked writes require the exact target, not just a valid revision from the open library', async (t) => {
  const { ok, conflict, book, note } = await editorLibrary(t);
  const other = await ok('notes.createChecked', { ...inBook(book), title: '另一条' });
  for (const expectedRevision of [undefined, null, '', other.editRevision, book.editIdentity, book.editRevision]) {
    await conflict('notes.updateChecked', { id: note.id, expectedRevision, body: '错选' });
  }
  await conflict('notes.createChecked', { notebookId: book.id, body: '不应创建' });
  // Other notes may change without invalidating this one.
  await ok('notes.updateChecked', { ...expected(note), body: '正确修改' });
  assert.equal((await ok('notes.get', { id: other.id })).title, '另一条');
  await conflict('notebooks.deleteChecked', expected(book));
});

test('restoring even the same backup invalidates open note editors, not restored data', async (t) => {
  const { ok, conflict, book, note } = await editorLibrary(t);
  const { name } = await ok('backup.create');
  await ok('backup.restore', { name });
  await conflict('notes.createChecked', { ...inBook(book), body: '过期草稿' });
  await conflict('notes.updateChecked', { ...expected(note), title: '过期修改' });
  const [currentBook] = await ok('notebooks.list');
  const [restored] = await ok('notes.list', inBook(currentBook));
  assert.equal(restored.body, note.body);
  await ok('notes.updateChecked', { ...expected(restored), title: '恢复后' });
});

test('a second SQLite writer invalidates the editor even when the row is identical again', async (t) => {
  const { file, ok, conflict, note } = await editorLibrary(t);
  const other = new LearningStore(file, { now: () => 1234 });
  try {
    other.deleteNote({ id: note.id });
    const next = other.createNote(note);
    assert.deepEqual([next.id, next.createdAt, next.body], [note.id, note.createdAt, note.body]);
  } finally { other.close(); }
  await conflict('notes.updateChecked', { ...expected(note), body: '外部写入后' });
  const fresh = await ok('notes.get', { id: note.id });
  assert.equal(fresh.body, note.body);
  await ok('notes.updateChecked', { ...expected(fresh), body: '重新打开后' });
});

test('the note editor sees in-process non-RPC changes, but a rolled-back edit does not consume its revision', async (t) => {
  const store = new LearningStore(':memory:', { now: () => 1234, fts: false });
  t.after(() => store.close());
  const book = store.createNotebook({ title: '数学' });
  const initial = store.createNote({ notebookId: book.id, body: '二次函数' });
  const request = (method, params) => call(() => store, method, params);
  const first = (await request('notes.get', { id: initial.id }).json()).result;
  assert.throws(() => store.transaction(() => {
    store.updateNote({ id: initial.id, body: '未提交' });
    throw new Error('rollback');
  }), /rollback/);
  assert.equal((await request('notes.get', { id: initial.id }).json()).result.editRevision, first.editRevision);
  store.updateNote({ id: initial.id, body: '工具合编' });
  const stale = request('notes.updateChecked', { ...expected(first), body: '过期' });
  assert.equal(stale.status, 409);
  assert.equal(store.getNote({ id: initial.id }).body, '工具合编');
  const current = (await request('notes.get', { id: initial.id }).json()).result;
  store.db.prepare('UPDATE notes SET body = body WHERE id = ?').run(initial.id);
  assert.equal(request('notes.deleteChecked', expected(current)).status, 409);
  assert.equal(store.db.prepare("SELECT count(*) n FROM main.sqlite_schema WHERE name LIKE 'editor_%'").get().n, 0);
});

test('a note reader does not acquire the main WAL write lock and cannot overwrite a later commit', async (t) => {
  const file = library();
  const writer = new LearningStore(file);
  const reader = new LearningStore(file);
  t.after(() => { writer.close(); reader.close(); });
  const parent = writer.createNotebook({ title: '复习' });
  const original = writer.createNote({ notebookId: parent.id, title: '几何', body: '已有笔记' });
  const request = (method, params) => call(() => reader, method, params);
  writer.db.exec('BEGIN IMMEDIATE');
  writer.updateNote({ id: original.id, body: '其他编辑器' });
  const books = request('notebooks.list', {});
  assert.equal(books.status, 200);
  const [book] = (await books.json()).result;
  const notes = request('notes.list', inBook(book));
  assert.equal(notes.status, 200);
  const [draft] = (await notes.json()).result;
  assert.equal(draft.body, original.body);
  writer.db.exec('COMMIT');
  assert.equal(request('notes.updateChecked', { ...expected(draft), body: '旧草稿' }).status, 409);
  assert.equal(reader.getNote({ id: original.id }).body, '其他编辑器');
});
