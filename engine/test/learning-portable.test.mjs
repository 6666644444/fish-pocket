import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import Learning, { ROUTE } from '../plugins/learning/index.mjs';
import { pickMemories } from '../plugins/learning/modes.mjs';
import {
  EXPORT_FORMAT, BEFORE_RESTORE, backupLibrary, documentText, dumpLibrary, exportLibrary, importExport, importLibrary, inspectBackup,
  isEmpty, listBackups, restoreLibrary, safeName, stamp,
} from '../plugins/learning/portable.mjs';
import { APPLICATION_ID, LearningStore, MIGRATIONS, SCHEMA_VERSION } from '../plugins/learning/store.mjs';

const temp = (prefix) => fs.mkdtempSync(path.join(os.tmpdir(), prefix));

test('data.json preserves study progress, note links and the next real SM-2 interval', t => {
  const dir = temp('dsh-review-export-');
  const source = new LearningStore(':memory:');
  const target = new LearningStore(':memory:');
  t.after(() => { source.close(); target.close(); fs.rmSync(dir, { recursive: true, force: true }); });
  const b = source.createNotebook({ title: '笔记' });
  const other = source.createNotebook({ title: '其他' });
  const discarded = source.createNote({ notebookId: other.id, body: 'discard' });
  const note = source.createNote({ notebookId: b.id, body: '答题记录' });
  source.deleteNote({ id: discarded.id });
  source.createFlashcard({ notebookId: b.id, noteId: note.id, front: '#include <vector>', back: '模板', tags: 'cpp' });
  source.createFlashcard({ notebookId: b.id, front: '独立', back: '无关联' });
  const pa = source.createMasteryPath({ title: '实践', goal: '巩固', nodes: [
    { title: '计算' }, { title: '运用', prerequisites: [1] }, { title: '综合', prerequisites: [2] },
  ] });
  source.updateMasteryNode({ pathId: pa.id, ordinal: 1, status: 'mastered', masteryScore: 0.9, evidence: 'private evidence marker' });
  const [q] = source.saveQuestions({ questions: [{
    kind: 'blank', prompt: '2+2', answer: '4', difficulty: 'hard', knowledgePoint: '加法', sourceRef: '课本 p.12',
  }] });
  source.answerQuestion({ id: q.id, answer: '5' });
  source.rateQuestion({ id: q.id, rating: 'good' });
  const file = path.join(exportLibrary(source, dir).path, 'data.json');
  const data = JSON.parse(fs.readFileSync(file, 'utf8'));
  assert.equal(data.version, 3);
  assert.ok(!JSON.stringify(data).includes('private evidence marker'));
  importLibrary(target, data);
  const [restored] = target.listQuestions({ withAnswer: true });
  assert.equal(restored.difficulty, 'hard');
  assert.equal(restored.knowledgePoint, '加法');
  assert.equal(restored.sourceRef, '课本 p.12');
  assert.equal(Object.hasOwn(target.listQuestions()[0], 'sourceRef'), false, 'no answer hints in practice lists');
  const [pathInfo] = target.listMasteryPaths();
  assert.deepEqual(target.getMasteryPath({ id: pathInfo.id }).nodes.map(n => n.status), ['mastered', 'available', 'locked']);
  assert.equal(pathInfo.masteredNodes, 1);
  const cards = target.listFlashcards({ notebookId: target.listNotebooks().find(v => v.title === b.title).id });
  assert.equal(cards.length, 2);
  const linked = cards.find(v => v.tags === 'cpp');
  assert.equal(target.getNote({ id: linked.noteId }).body, note.body);
  assert.equal(cards.find(v => v.front === '独立').noteId, null);
  assert.deepEqual(dumpLibrary(target).questions, data.questions);
  assert.deepEqual(dumpLibrary(target).mistakes, data.mistakes);
  assert.deepEqual(dumpLibrary(target).reviewEvents, data.reviewEvents);
  assert.equal(target.db.prepare('PRAGMA foreign_key_check').get(), undefined);
  assert.equal(target.rateQuestion({ id: restored.id, rating: 'easy' }).intervalDays, 9.75);
  assert.equal(source.rateQuestion({ id: q.id, rating: 'easy' }).intervalDays, 9.75);
  const full = dumpLibrary(source, { includeMemoryEvidence: true });
  const copy = new LearningStore(':memory:');
  try {
    importLibrary(copy, full);
    assert.deepEqual(copy.getMasteryPath({ id: copy.listMasteryPaths()[0].id }).nodes[0].evidence, ['private evidence marker']);
    assert.deepEqual(dumpLibrary(copy, { includeMemoryEvidence: true }).masteryPaths, full.masteryPaths);
    assert.deepEqual(dumpLibrary(copy).flashcards, full.flashcards);
  } finally { copy.close(); }
});

test('import checks for existing records again while holding the write lock', t => {
  const source = new LearningStore(':memory:');
  const target = new LearningStore(':memory:');
  t.after(() => { source.close(); target.close(); });
  source.createNotebook({ title: 'incoming' });
  const data = dumpLibrary(source);
  const transaction = target.transaction.bind(target);
  // Simulate a writer that got in between validation and BEGIN IMMEDIATE.
  target.transaction = work => {
    target.createNotebook({ title: 'mine' });
    return transaction(work);
  };
  assert.throws(() => importLibrary(target, data), err => err.kind === 'conflict' &&
    err.message.includes('not empty') && !err.message.includes('delete the learning data'));
  assert.deepEqual(target.listNotebooks().map(n => n.title), ['mine']);
});

test('a malformed study export cannot partially restore or mislink learning records', t => {
  const s = new LearningStore(':memory:');
  t.after(() => s.close());
  const b = s.createNotebook({ title: 'first' });
  const other = s.createNotebook({ title: 'second' });
  const note = s.createNote({ notebookId: b.id, body: 'study' });
  s.createFlashcard({ notebookId: b.id, noteId: note.id, front: 'Q', back: 'A' });
  s.createMasteryPath({ title: 'P', nodes: [{ title: 'step' }] });
  const [q] = s.saveQuestions({ questions: [{ kind: 'blank', prompt: '1+2', answer: '3' }] });
  s.rateQuestion({ id: q.id, rating: 'again' });
  const snapshot = dumpLibrary(s);
  for (const mutate of [
    x => { x.flashcards[0].note = 5; }, x => { x.flashcards[0].notebook = 1; },
    x => { x.masteryPaths[0].nodes[0].prerequisites = [1]; },
    x => { x.masteryPaths[0].nodes[0].masteryScore = 2; },
    x => { x.masteryPaths[0].nodes[0].evidence = ['private marker']; },
    x => { x.mistakes[0].reviewCount = -2; }, x => { x.mistakes[0].ease = null; },
    x => { x.reviewEvents[0].rating = 'invalid'; }, x => { x.reviewEvents[0].question = 7; },
    x => { x.questions[0].difficulty = 'extreme'; }, x => { delete x.reviewEvents; },
  ]) {
    const data = structuredClone(snapshot);
    mutate(data);
    const dest = new LearningStore(':memory:');
    try {
      assert.throws(() => importLibrary(dest, data), e => e.kind === 'invalid' && !e.message.includes('private marker'));
      assert.equal(isEmpty(dest), true);
    } finally { dest.close(); }
  }
  assert.throws(() => s.createFlashcard({ notebookId: other.id, noteId: note.id, front: 'bad', back: 'link' }), { kind: 'invalid' });
  assert.equal(s.listFlashcards({ notebookId: other.id }).length, 0);
});

test('v1 and v2 quizzes still import with the historical review defaults', () => {
  for (const version of [1, 2]) {
    const target = new LearningStore(':memory:');
    try {
      importLibrary(target, { format: EXPORT_FORMAT, version, collections: [],
        questions: [{ kind: 'short', prompt: 'p', answer: 'answer', source: 'user', createdAt: 10 }],
        mistakes: [{ question: 0, addedAt: 11, updatedAt: 12, streak: 1 }] });
      const [q] = target.listQuestions({ mistakes: true });
      assert.equal(q.reviewAt, 12);
      assert.equal(q.mistakeStreak, 1);
      assert.equal(q.intervalDays, 1);
      assert.equal(target.rateQuestion({ id: q.id, rating: 'good' }).intervalDays, 3);
    } finally { target.close(); }
  }
});

test('Anki treats code, operators, answer blanks and leading headers as text, one row per flashcard', t => {
  const s = new LearningStore(':memory:');
  t.after(() => s.close());
  const notebookId = s.createNotebook({ title: '编程' }).id;
  s.createFlashcard({ notebookId, front: '#include <vector>', back: 'a < b && x > y\r\n___\rB', tags: 'cpp basics' });
  s.createFlashcard({ notebookId, front: '"1"\t&\t2', back: '<b>标签</b>\n<br>' });
  const { text } = s.exportAnki({ notebookId });
  const rows = text.trimEnd().split('\n').filter(r => !r.startsWith('#'));
  assert.equal(rows.length, 2);
  assert.ok(text.includes('#tags column:3\n'));
  assert.ok(!text.includes('\r'));
  assert.deepEqual(rows.map(r => r.split('\t').length), [3, 3]);
  assert.ok(rows.includes('&#35;include &lt;vector&gt;\ta &lt; b &amp;&amp; x &gt; y<br>___<br>B\tcpp basics'));
  assert.ok(rows.some(r => r.startsWith('&quot;1&quot; &amp; 2\t&lt;b&gt;标签&lt;/b&gt;<br>&lt;br&gt;')));
});

test('a failed backup copy leaves the live learning database intact', (t) => {
  const dir = temp('learning-restore-copy-');
  const file = path.join(dir, 'learning.db');
  const live = new LearningStore(file);
  const backup = backupLibrary(live, dir);
  live.createMemory({ content: 'written after the backup' });
  live.close();
  const before = fs.readFileSync(file);
  t.mock.method(fs, 'copyFileSync', () => { throw Object.assign(new Error('disk full'), { code: 'ENOSPC' }); });
  assert.throws(() => restoreLibrary(file, backup.path, () => null), { code: 'ENOSPC' });
  assert.deepEqual(fs.readFileSync(file), before);
});

test('restore rejects structurally incomplete SQLite backups before replacing live data', (t) => {
  const dir = temp('learning-restore-schema-');
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'learning.db');
  const live = new LearningStore(file);
  live.createMemory({ content: 'retain this live memory' });
  const backup = backupLibrary(live, dir);
  live.close();
  const before = fs.readFileSync(file);
  for (const corrupt of ['DROP TABLE memories', 'ALTER TABLE memories DROP COLUMN content',
                        'DROP TABLE meta; PRAGMA user_version=1']) {
    const broken = path.join(dir, 'broken.db');
    fs.copyFileSync(backup.path, broken);
    const db = new DatabaseSync(broken);
    db.exec(corrupt);
    assert.equal(db.prepare('PRAGMA quick_check').get().quick_check, 'ok');
    db.close();
    assert.throws(() => restoreLibrary(file, broken, () => assert.fail('do not replace a live library with an unusable copy')),
      { kind: 'invalid' });
    assert.deepEqual(fs.readFileSync(file), before);
  }
});

test('restore upgrades a genuine v1 backup without changing the original or losing migrated pages', (t) => {
  const dir = temp('learning-restore-v1-');
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'learning.db');
  const source = path.join(dir, 'v1.db');
  const live = new LearningStore(file);
  live.createNotebook({ title: 'replaced by restore' });
  live.close();
  const old = new DatabaseSync(source);
  MIGRATIONS[0](old, {});
  old.exec(`PRAGMA application_id = ${APPLICATION_ID}; PRAGMA user_version = 1`);
  old.exec("INSERT INTO notebooks(id, title, created_at, updated_at) VALUES (1, '旧本', 1, 1)");
  old.exec("INSERT INTO notes(notebook_id,title,body,created_at,updated_at) VALUES (1,'旧笔记','牛顿第二定律',1,1)");
  old.close();
  const before = fs.readFileSync(source);
  assert.equal(restoreLibrary(file, source, () => null, { fts: false }).schemaVersion, 1);
  assert.deepEqual(fs.readFileSync(source), before);
  assert.equal(inspectBackup(file).schemaVersion, SCHEMA_VERSION, 'migration was already checkpointed before reopening');
  const restored = new LearningStore(file);
  try {
    assert.equal(restored.fts, 'none');
    assert.deepEqual(restored.searchNotes({ query: '第二定律' }).results.map(n => n.title), ['旧笔记']);
  } finally { restored.close(); }
});

test('restoring a different backup rejects old citations and restoring their original snapshot reopens them', (t) => {
  const dir = temp('learning-restore-citation-');
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'learning.db');
  const other = path.join(dir, 'other.db');
  function setup(pathname, label) {
    const store = new LearningStore(pathname);
    try {
      const doc = store.importDocument({ title: 'Shared title', kind: 'pdf', text: `${label} content` });
      store.db.prepare('INSERT INTO kb_pdf_sources(document_id, data) VALUES (?, ?)').run(doc.id, Buffer.from(`%PDF-1.7\n${label}`));
      return store.searchKnowledge({ query: label }).results[0];
    } finally { store.close(); }
  }
  const original = setup(file, 'original');
  const replacement = setup(other, 'replacement');
  assert.equal(original.documentId, replacement.documentId);
  assert.equal(original.chunkId, replacement.chunkId);
  const saved = path.join(dir, 'original.db');
  fs.copyFileSync(file, saved);
  const source = { id: original.documentId, sourceRevision: original.sourceRevision };
  const chunk = { id: original.chunkId, documentId: original.documentId, sourceRevision: original.sourceRevision };
  restoreLibrary(file, other, () => null);
  const swapped = new LearningStore(file);
  try {
    assert.throws(() => swapped.getChunk(chunk), { kind: 'conflict' });
    assert.throws(() => swapped.documentPDF(source), { kind: 'conflict' });
    assert.equal(Buffer.from(swapped.documentPDF({ ...source, sourceRevision: replacement.sourceRevision })).toString(), '%PDF-1.7\nreplacement');
  } finally { swapped.close(); }
  restoreLibrary(file, saved, () => null);
  const restored = new LearningStore(file);
  try {
    assert.equal(restored.getChunk(chunk).text, 'original content');
    assert.equal(Buffer.from(restored.documentPDF(source)).toString(), '%PDF-1.7\noriginal');
  } finally { restored.close(); }
});

/** A library with something in every part. */
function filled(store) {
  let now = 1_000;
  store.now = () => (now += 7);
  const book = store.createNotebook({ title: '高中数学/代数' });
  store.createNote({ notebookId: book.id, title: '二次函数', body: '图像是抛物线。' });
  store.createNote({ notebookId: book.id, title: '二次函数', body: '同名的第二条。' });
  store.createNote({ notebookId: store.createNotebook({ title: 'English' }).id, title: '', body: 'untitled note' });
  store.createMemory({ content: '喜欢先看例题' });
  store.updateSettings({ injectMemories: false });
  store.setSessionMode({ sessionId: 'sess-1', mode: 'socratic' });
  store.importDocument({ title: '讲义', kind: 'md', text: `# 导数\n\n${'导数是函数的瞬时变化率。'.repeat(120)}\n\n# 积分\n\n积分是导数的逆运算。` });
  const [c] = store.saveQuestions({ questions: [{ kind: 'choice', prompt: '2+2?', options: ['3', '4'], answer: 'B', topic: '算术' }] });
  store.answerQuestion({ id: c.id, answer: 'A' });
  const job = store.createResearchJob({ topic: '算盘的历史', depth: 'quick' });
  store.addCitations({ jobId: job.id, blockId: null, tool: 'search', query: 'q', stepKey: 'plan', items: [{ title: 'Src', url: 'https://x', raw: 'raw' }] });
  store.putClaim({ jobId: job.id, key: 'k', claim: '很古老', status: 'corroborated', note: 'n', citations: ['CIT-plan-1'] });
  store.finishResearch({ id: job.id, status: 'done', report: '# 报告\n\n算盘很古老 [1]。' });
  return store;
}

/** A dump without timestamps the import cannot keep (research jobs keep theirs). */
const comparable = (dump) => JSON.parse(JSON.stringify(dump));

test('learning transfers keep complete Unicode characters in titles, filenames and mastery evidence', t => {
  const from = new LearningStore(':memory:');
  const to = new LearningStore(':memory:');
  t.after(() => { from.close(); to.close(); });
  const title = '题'.repeat(199) + '📚';
  from.createNotebook({ title });
  const path = from.createMasteryPath({ title: '冲刺', nodes: [{ title: '复习' }] });
  const proof = '练'.repeat(299) + '🎯';
  from.updateMasteryNode({ pathId: path.id, ordinal: 1, evidence: proof });
  const data = dumpLibrary(from, { includeMemoryEvidence: true });
  importLibrary(to, data);
  assert.equal(to.listNotebooks()[0].title, title);
  assert.equal(safeName('章'.repeat(79) + '📖'), '章'.repeat(79));
  assert.deepEqual(to.getMasteryPath({ id: to.listMasteryPaths()[0].id }).nodes[0].evidence, [proof]);
  assert.equal(data.masteryPaths[0].nodes[0].evidence[0].isWellFormed(), true);
});

test('safe names and document text from overlapping chunks', () => {
  assert.equal(safeName('高中数学/代数'), '高中数学_代数');
  assert.equal(safeName('  ..hidden  '), 'hidden');
  assert.equal(safeName(''), 'untitled');
  assert.equal(safeName('a:b*c?'), 'a_b_c_');
  const text = 'abcdefghij';
  assert.equal(documentText([{ start: 0, end: 6, text: 'abcdef' }, { start: 4, end: 10, text: 'efghij' }]), text);
  assert.equal(documentText([]), '');
});

test('a document comes back exactly from its chunks', () => {
  const store = new LearningStore(':memory:');
  const original = `# 导数\n\n${'导数是函数的瞬时变化率。'.repeat(120)}\n\nEnglish too. ${'More words here. '.repeat(80)}`;
  store.importDocument({ title: 't', kind: 'md', text: original });
  assert.equal(dumpLibrary(store).documents[0].text, original);
  store.close();
});

test('export writes notes as Markdown, reports as Markdown and everything as data.json', () => {
  const dir = temp('dsh-learning-export-');
  const store = filled(new LearningStore(':memory:'));
  const result = exportLibrary(store, dir, Date.UTC(2026, 10, 25, 9, 30));
  assert.equal(path.basename(result.path), 'learning-export-2026-11-25-09-30-00');
  assert.deepEqual({ n: result.notes, b: result.notebooks, d: result.documents, q: result.questions, r: result.research }, { n: 3, b: 2, d: 1, q: 1, r: 1 });
  const notes = path.join(result.path, 'notes');
  assert.deepEqual(fs.readdirSync(notes).sort(), ['English', '高中数学_代数']);
  assert.deepEqual(fs.readdirSync(path.join(notes, '高中数学_代数')).sort(), ['二次函数 (2).md', '二次函数.md']);
  assert.equal(fs.readFileSync(path.join(notes, '高中数学_代数', '二次函数.md'), 'utf8'), '# 二次函数\n\n图像是抛物线。\n');
  assert.deepEqual(fs.readdirSync(path.join(notes, 'English')), ['note.md']);
  assert.equal(fs.readFileSync(path.join(result.path, 'research', '算盘的历史.md'), 'utf8'), '# 报告\n\n算盘很古老 [1]。\n');
  const data = JSON.parse(fs.readFileSync(path.join(result.path, 'data.json'), 'utf8'));
  assert.equal(data.format, EXPORT_FORMAT);
  assert.equal(data.schemaVersion, SCHEMA_VERSION);
  assert.ok(fs.existsSync(path.join(result.path, 'README.md')));
  store.close();
});

test('export then import into an empty library gives the same data', () => {
  const dir = temp('dsh-learning-roundtrip-');
  const source = filled(new LearningStore(':memory:'));
  const before = comparable(dumpLibrary(source));
  const { path: folder } = exportLibrary(source, dir);
  const target = new LearningStore(':memory:');
  assert.ok(isEmpty(target));
  assert.deepEqual(importExport(target, folder), { imported: true });
  const after = comparable(dumpLibrary(target));
  assert.deepEqual(after, before);
  assert.equal(target.searchKnowledge({ query: '瞬时变化率' }).results.length > 0, true, 'the imported document is searchable');
  assert.equal(target.listQuestions({ mistakes: true }).length, 1, 'the mistake book came back');
  assert.equal(target.getSettings().injectMemories, false);
  // A library that already holds data refuses, and stays as it was.
  assert.throws(() => importExport(target, folder), { kind: 'conflict' });
  assert.deepEqual(comparable(dumpLibrary(target)), before);
  source.close();
  target.close();
});

test('portable memory fields survive a real data.json round trip, not just a comparison of two dumps', (t) => {
  const dir = temp('learning-memory-roundtrip-');
  const source = new LearningStore(':memory:', { now: () => 42 });
  const target = new LearningStore(':memory:');
  t.after(() => { source.close(); target.close(); fs.rmSync(dir, { recursive: true, force: true }); });
  source.createMemory({ content: '待核对', source: 'agent', tier: 'L3', category: '观察',
    confidence: 0.01, evidence: ['note#37', '仅一次观察，尚未确认'] });
  source.createMemory({ content: '目标', source: 'user', tier: 'L1', category: 'goal', confidence: 1 });
  target.updateSettings({ injectMemories: false, researchWeb: false });
  importExport(target, exportLibrary(source, dir, 42, { includeMemoryEvidence: true }).path);
  const records = (store) => store.listMemories().map(({ id, ...fields }) => fields);
  assert.deepEqual(records(target), records(source));
  assert.equal(target.getSettings().injectMemories, false);
  assert.equal(target.getSettings().researchWeb, false);
});

test('portable memory evidence requires explicit true on each export, not a string, a number or an old request', async (t) => {
  const home = fakeHome();
  const { post, tools, student, dispose } = plugin(home);
  t.after(() => { dispose(); fs.rmSync(home, { recursive: true, force: true }); });
  const privateText = 'synthetic private dialogue — not an id';
  const tool = tools.get('learning_memory');
  await post('sessions.setMode', { sessionId: 'student', mode: 'qa' });
  await tool.execute({ action: 'write', content: '学习线索', category: '观察', confidence: 0.01, evidence: [privateText] }, await student());
  const backup = (await post('backup.create')).body.result;
  const local = '2026-11-27-01-00-00';
  const paths = new Map();
  for (const choice of [undefined, true, false, 'true', 1, null]) {
    const result = await post('data.export', { local, includeMemoryEvidence: choice });
    assert.equal(result.status, 200);
    const included = choice === true;
    const folder = result.body.result.path;
    paths.set(included, folder);
    const json = fs.readFileSync(path.join(folder, 'data.json'), 'utf8');
    assert.equal(json.includes(privateText), included);
    assert.equal(result.body.result.includesMemoryEvidence, included);
    const data = JSON.parse(json);
    assert.equal(data.includesMemoryEvidence, included);
    assert.equal(Object.hasOwn(data.memories[0], 'evidence'), included);
    const copy = new LearningStore(':memory:');
    try {
      importExport(copy, folder);
      const [m] = copy.listMemories();
      assert.equal(m.source, 'agent');
      assert.equal(m.confidence, 0.01);
      assert.equal(m.category, '观察');
      assert.deepEqual(m.evidence, included ? [privateText] : []);
    } finally { copy.close(); }
  }
  assert.notEqual(paths.get(false), paths.get(true), 'a stale share item must not alias a private export in the same second');
  assert.equal(fs.existsSync(paths.get(true)), false);
  await post('memories.clear');
  assert.equal((await post('backup.restore', { name: backup.name })).status, 200);
  assert.deepEqual((await post('memories.list')).body.result[0].evidence, [privateText]);
});

test('portable memory preserves old null/empty confidence behavior and cuts evidence at a scalar boundary', () => {
  const store = new LearningStore(':memory:');
  try {
    for (const confidence of [null, '', undefined]) {
      assert.equal(store.createMemory({ content: '未指定', confidence }).confidence, 0.8);
    }
    const evidence = ['文'.repeat(299) + '🪁', '文'.repeat(298) + '🪁'];
    const row = store.createMemory({ content: '分隔', source: 'agent', evidence });
    assert.deepEqual(row.evidence, ['文'.repeat(299), evidence[1]]);
    assert.equal(Object.hasOwn(dumpLibrary(store).memories.at(-1), 'evidence'), false);
  } finally { store.close(); }
});

test('portable memory refuses unreadable private evidence without echoing it or replacing a prior export', (t) => {
  const dir = temp('learning-memory-corrupt-');
  const store = new LearningStore(':memory:');
  t.after(() => { store.close(); fs.rmSync(dir, { recursive: true, force: true }); });
  store.createMemory({ content: '普通记忆', source: 'agent', evidence: ['original'] });
  const prior = path.join(exportLibrary(store, dir, 0, { includeMemoryEvidence: true }).path, 'data.json');
  const original = fs.readFileSync(prior);
  for (const raw of ['secret', '{"secret":true}', '[1]', JSON.stringify(['secret'.repeat(51)])]) {
    store.db.prepare('UPDATE memories SET evidence_json = ?').run(raw);
    assert.throws(() => exportLibrary(store, dir, 1, { includeMemoryEvidence: true }), (error) =>
      error.kind === 'invalid' && error.message.includes('memories[0].evidence') && !error.message.includes('secret'));
    assert.deepEqual(fs.readFileSync(prior), original);
    assert.equal(Object.hasOwn(dumpLibrary(store).memories[0], 'evidence'), false);
  }
  assert.ok(fs.existsSync(exportLibrary(store, dir, 2).path), 'ordinary export still works');
});

test('portable memory refuses contradictory evidence scope instead of silently discarding data', () => {
  const store = new LearningStore(':memory:');
  try {
    const record = { content: '核验', source: 'agent', createdAt: 1, updatedAt: 2 };
    const data = { format: EXPORT_FORMAT, version: 2, collections: [], memories: [record] };
    assert.throws(() => importLibrary(store, { ...data, includesMemoryEvidence: true }), { kind: 'invalid' });
    assert.throws(() => importLibrary(store, { ...data, includesMemoryEvidence: 'false' }), { kind: 'invalid' });
    assert.throws(() => importLibrary(store, { ...data, includesMemoryEvidence: false, memories: [{ ...record, evidence: ['x'] }] }), { kind: 'invalid' });
    assert.ok(isEmpty(store));
  } finally { store.close(); }
});

test('portable memory confidence zero is not silently replaced by the creation default', () => {
  const source = new LearningStore(':memory:');
  const target = new LearningStore(':memory:');
  try {
    assert.equal(source.createMemory({ content: '未证实', source: 'agent', confidence: 0 }).confidence, 0);
    importLibrary(target, comparable(dumpLibrary(source)));
    assert.equal(target.listMemories()[0].confidence, 0);
  } finally { source.close(); target.close(); }
});

test('portable memory keeps tie order for retrieval when creation clocks run backwards', () => {
  let now = 20;
  const source = new LearningStore(':memory:', { now: () => now });
  const target = new LearningStore(':memory:');
  try {
    const a = source.createMemory({ content: 'first', source: 'agent', confidence: 0.01 });
    now = 10;
    const b = source.createMemory({ content: 'second', source: 'user' });
    now = 30;
    for (const row of [a, b]) source.updateMemory(row);
    const pick = (store) => pickMemories(store.recentMemories(), '').map((m) => m.text);
    assert.deepEqual(pick(source), ['second']);
    importLibrary(target, comparable(dumpLibrary(source)));
    assert.deepEqual(pick(target), pick(source));
  } finally { source.close(); target.close(); }
});

test('portable memory accepts old v1/v2 records without inventing confidence for agent observations', () => {
  for (const version of [1, 2]) {
    const target = new LearningStore(':memory:');
    try {
      const record = { content: '旧记录', createdAt: 4, updatedAt: 5 };
      importLibrary(target, { format: EXPORT_FORMAT, version, ...(version === 2 ? { collections: [] } : {}),
        memories: [{ ...record, source: 'user' }, { ...record, source: 'agent' }] });
      const [agent, user] = target.listMemories();
      assert.equal(user.source, 'user');
      assert.deepEqual(agent, { id: 2, ...record, source: 'agent', tier: 'L2', category: 'general', confidence: 0, evidence: [] });
    } finally { target.close(); }
  }
});

test('portable memory refuses ambiguous provenance atomically, keeping the original for a verified retry', (t) => {
  const dir = temp('learning-memory-retry-');
  const file = path.join(dir, 'data.json');
  const target = new LearningStore(':memory:');
  t.after(() => { target.close(); fs.rmSync(dir, { recursive: true, force: true }); });
  target.updateSettings({ researchWeb: false });
  const record = { content: '原文不应进入错误提示', createdAt: 1, updatedAt: 2 };
  const good = { ...record, source: 'user' };
  const data = { format: EXPORT_FORMAT, version: 1, settings: { injectMemories: false, researchWeb: true },
    notebooks: [{ title: '笔记本', createdAt: 1, updatedAt: 2 }],
    notes: [{ notebook: 0, title: '笔记', body: '内容', createdAt: 1, updatedAt: 2 }], memories: [good, record] };
  const bytes = JSON.stringify(data);
  fs.writeFileSync(file, bytes);
  assert.throws(() => importExport(target, file), { kind: 'invalid', message: /memories\[1\].*source/ });
  assert.equal(fs.readFileSync(file, 'utf8'), bytes);
  for (const invalid of [{ source: 'other' }, { confidence: null }, { confidence: 1.1 }, { confidence: '0' },
    { tier: 'L0' }, { category: 7 }, { evidence: [{}] }, { evidence: 'bad' }]) {
    assert.throws(() => importLibrary(target, { ...data, memories: [good, { ...good, ...invalid }] }), { kind: 'invalid' });
  }
  assert.throws(() => importLibrary(target, { ...data, memories: {} }), { kind: 'invalid' });
  assert.ok(isEmpty(target), 'notes, notebooks and earlier memories all rolled back');
  assert.equal(target.hasExplicitSetting('injectMemories'), false);
  assert.equal(target.getSettings().researchWeb, false);
  importLibrary(target, { ...data, memories: [good, { ...record, source: 'agent' }] });
  assert.equal(target.listMemories().length, 2);
  assert.equal(target.getSettings().injectMemories, false);
  assert.equal(target.getSettings().researchWeb, false);
});

test('import refuses what is not an export, a newer format, and broken references, writing nothing', () => {
  const store = new LearningStore(':memory:');
  assert.throws(() => importLibrary(store, { hello: 1 }), { kind: 'invalid' });
  assert.throws(() => importLibrary(store, { format: EXPORT_FORMAT, version: 99 }), { kind: 'conflict' });
  assert.throws(() => importLibrary(store, { format: EXPORT_FORMAT, version: 1, notebooks: [], notes: [{ notebook: 3, title: 'x', body: '' }] }), { kind: 'invalid' });
  assert.ok(isEmpty(store));
  assert.throws(() => importExport(store, temp('dsh-learning-noexport-')), { kind: 'invalid' });
  store.close();
});

test('backup: a consistent copy; inspection checks application id and schema version', () => {
  const dir = temp('dsh-learning-backup-');
  const store = filled(new LearningStore(path.join(dir, 'learning.db')));
  const backup = backupLibrary(store, dir, Date.UTC(2026, 0, 2, 3, 4, 5));
  assert.equal(backup.name, 'learning-2026-01-02-03-04-05.db');
  assert.equal(backup.kind, 'manual');
  assert.deepEqual(inspectBackup(backup.path), { schemaVersion: SCHEMA_VERSION });
  assert.deepEqual(listBackups(dir).map((b) => b.name), [backup.name]);
  assert.equal(backupLibrary(store, dir, Date.UTC(2026, 0, 2, 3, 4, 5)).name, 'learning-2026-01-02-03-04-05-2.db', 'the same second gets a new name');
  const copy = new LearningStore(backup.path);
  assert.deepEqual(comparable(dumpLibrary(copy)), comparable(dumpLibrary(store)));
  copy.close();
  // Not ours, and newer than this app: both refused.
  const other = path.join(dir, 'other.db');
  const db = new DatabaseSync(other);
  db.exec('CREATE TABLE x (y)');
  db.close();
  assert.throws(() => inspectBackup(other), { kind: 'invalid' });
  const newer = path.join(dir, 'newer.db');
  fs.copyFileSync(backup.path, newer);
  const n = new DatabaseSync(newer);
  n.exec(`PRAGMA user_version = ${SCHEMA_VERSION + 1}`);
  n.close();
  assert.throws(() => inspectBackup(newer), { kind: 'conflict' });
  const text = path.join(dir, 'notes.txt');
  fs.writeFileSync(text, 'not sqlite');
  assert.throws(() => inspectBackup(text), { kind: 'invalid' });
  assert.throws(() => inspectBackup(path.join(dir, 'missing.db')), { kind: 'not-found' });
  store.close();
});

// The plugin, on a fake $DSH_HOME

function listFiles(root, skip) {
  const out = {};
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      const rel = path.relative(root, full);
      if (rel === skip || rel.startsWith(`${skip}${path.sep}`)) continue;
      if (entry.isDirectory()) walk(full);
      else out[rel] = crypto.createHash('sha256').update(fs.readFileSync(full)).digest('hex');
    }
  };
  walk(root);
  return out;
}

function plugin(home, config = {}) {
  const routes = new Map();
  const tools = new Map();
  const handlers = new Map(), disposers = [];
  const ctx = {
    effect: run => { const dispose = run(); if (dispose) disposers.push(dispose); },
    on: (name, fn) => handlers.set(name, fn),
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => {}; } } },
    tools: { register: (tool) => { tools.set(tool.name, tool); return () => {}; } },
  };
  const instance = new Learning(ctx, { file: path.join(home, 'learning', 'learning.db'), embedder: null, skillsDir: path.join(home, 'skills'), services: {}, ...config });
  const post = async (method, body) => {
    const response = await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, { method: 'POST', body: JSON.stringify(body ?? {}) }));
    return { status: response.status, body: await response.json() };
  };
  const student = async () => {
    const agent = { session: { id: 'student', header: {} } }, signal = new AbortController().signal;
    const messages = [{ role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'study' }] }];
    await handlers.get('agent/pre-step')({ agent, signal, messages, step: 1, turn: 1 }, async () => ({ kind: 'proceed', messages }));
    return { agent, signal };
  };
  return { instance, post, tools, student, dispose: () => disposers.reverse().forEach(fn => fn()) };
}

function fakeHome() {
  const home = temp('dsh-learning-home-');
  fs.writeFileSync(path.join(home, 'settings.json'), '{"theme":"dark"}');
  fs.mkdirSync(path.join(home, 'sessions'), { recursive: true });
  fs.writeFileSync(path.join(home, 'sessions', 'a.jsonl'), '{"turn":1}\n');
  fs.mkdirSync(path.join(home, 'profiles', 'web'), { recursive: true });
  fs.writeFileSync(path.join(home, 'profiles', 'web', 'bot.json'), '{}');
  fs.mkdirSync(path.join(home, 'skills', 'mine'), { recursive: true });
  fs.writeFileSync(path.join(home, 'skills', 'mine', 'SKILL.md'), '---\nname: mine\ndescription: d\n---\nbody\n');
  return home;
}

for (const lock of ['BEGIN IMMEDIATE', 'BEGIN; SELECT count(*) FROM notebooks']) {
  test('restore refuses another live SQLite transaction and keeps committed rows: ' + lock, async t => {
    const home = fakeHome(), file = path.join(home, 'learning', 'learning.db');
    const { post, dispose } = plugin(home);
    t.after(() => { dispose(); fs.rmSync(home, { recursive: true, force: true }); });
    const selected = (await post('backup.create')).body.result;
    const other = new DatabaseSync(file);
    try {
      other.exec(lock);
      if (lock.startsWith('BEGIN;')) {
        assert.equal((await post('notebooks.create', { title: 'newer than reader' })).status, 200);
      } else {
        other.exec("INSERT INTO notebooks VALUES (1,'writer',1,1)");
      }
      const result = await post('backup.restore', { name: selected.name });
      assert.equal(result.status, 409, JSON.stringify(result.body));
      assert.equal((await post('backup.list')).body.result.length, 1);
      other.exec('COMMIT');
    } finally { other.close(); }
    const before = (await post('notebooks.list')).body.result;
    assert.equal(before[0].title, lock.startsWith('BEGIN;') ? 'newer than reader' : 'writer');
    const retry = await post('backup.restore', { name: selected.name });
    assert.equal(retry.status, 200, JSON.stringify(retry.body));
    assert.equal((await post('notebooks.list')).body.result.length, 0);
    assert.equal((await post('backup.restore', { name: retry.body.result.previous })).status, 200);
    const after = (await post('notebooks.list')).body.result;
    const data = ({ editIdentity, editRevision, ...record }) => record;
    assert.deepEqual(after.map(data), before.map(data));
    // Editors from the previous library must not be able to overwrite this one.
    assert.notEqual(after[0].editIdentity, before[0].editIdentity);
    assert.notEqual(after[0].editRevision, before[0].editRevision);
  });
}

test('failed replacement preserves the latest WAL data, the opt-out and a verified safety copy', async t => {
  const home = fakeHome(), file = path.join(home, 'learning', 'learning.db');
  const { post, dispose } = plugin(home);
  t.after(() => { dispose(); fs.rmSync(home, { recursive: true, force: true }); });
  const backup = (await post('backup.create')).body.result;
  await post('notebooks.create', { title: 'keep me' });
  await post('settings.update', { researchWeb: false });
  const rename = fs.renameSync;
  const fail = t.mock.method(fs, 'renameSync', (from, to) => {
    if (to === file) throw Object.assign(new Error('disk full'), { code: 'ENOSPC' });
    return rename(from, to);
  });
  try { assert.equal((await post('backup.restore', { name: backup.name })).status, 503); }
  finally { fail.mock.restore(); }
  assert.equal((await post('notebooks.list')).body.result[0].title, 'keep me');
  assert.equal((await post('settings.get')).body.result.researchWeb, false);
  const previous = (await post('backup.list')).body.result.find(b => b.kind === BEFORE_RESTORE);
  assert.ok(previous?.name);
  assert.equal((await post('backup.restore', { name: backup.name })).status, 200);
  assert.equal((await post('settings.get')).body.result.researchWeb, false);
  assert.equal((await post('backup.restore', { name: previous.name })).status, 200);
  assert.equal((await post('notebooks.list')).body.result[0].title, 'keep me');
});

test('a failed safety snapshot never publishes a partial backup or replaces the live library', async t => {
  const home = fakeHome(), dir = path.join(home, 'learning');
  const { post, dispose } = plugin(home);
  t.after(() => { dispose(); fs.rmSync(home, { recursive: true, force: true }); });
  const selected = (await post('backup.create')).body.result;
  await post('notebooks.create', { title: 'survives' });
  const sync = fs.fsyncSync;
  let writes = 0;
  const fail = t.mock.method(fs, 'fsyncSync', fd => {
    if (++writes === 2) throw Object.assign(new Error('synthetic sync failure'), { code: 'EIO' });
    sync(fd);
  });
  try {
    assert.equal((await post('backup.restore', { name: selected.name })).status, 503);
    assert.equal(writes, 2);
  } finally { fail.mock.restore(); }
  assert.deepEqual(fs.readdirSync(path.join(dir, 'backups')), [selected.name]);
  assert.equal((await post('notebooks.list')).body.result[0].title, 'survives');
});

test('restore will not unlink a journal that appears just before replacement', t => {
  const dir = temp('learning-late-journal-'), file = path.join(dir, 'learning.db');
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const store = new LearningStore(file);
  const backup = backupLibrary(store, dir);
  store.createNotebook({ title: 'original' });
  store.close();
  const before = fs.readFileSync(file);
  for (const suffix of ['-wal', '-shm', '-journal']) {
    const sidecar = file + suffix;
    assert.throws(() => restoreLibrary(file, backup.path, () => {
      fs.writeFileSync(sidecar, 'in use', { flag: 'wx' });
    }), { kind: 'conflict' });
    assert.equal(fs.readFileSync(sidecar, 'utf8'), 'in use');
    assert.deepEqual(fs.readFileSync(file), before);
    fs.unlinkSync(sidecar);
  }
});

test('concurrent backup publication cannot replace an existing snapshot with the same name', t => {
  const dir = temp('learning-backup-race-'), file = path.join(dir, 'learning.db');
  const store = new LearningStore(file);
  t.after(() => { store.close(); fs.rmSync(dir, { recursive: true, force: true }); });
  store.createNotebook({ title: 'new data' });
  const target = path.join(dir, 'backups', 'learning-2026-01-02-03-04-05.db');
  const sync = fs.fsyncSync;
  let raced = false;
  t.mock.method(fs, 'fsyncSync', fd => {
    sync(fd);
    if (!raced) {
      raced = true;
      fs.writeFileSync(target, 'existing backup', { flag: 'wx' });
    }
  });
  const backup = backupLibrary(store, dir, Date.UTC(2026, 0, 2, 3, 4, 5));
  assert.equal(raced, true);
  assert.ok(fs.readFileSync(target).equals(Buffer.from('existing backup')));
  assert.equal(backup.name, 'learning-2026-01-02-03-04-05-2.db');
  assert.equal(inspectBackup(backup.path).schemaVersion, SCHEMA_VERSION);
});

test('a new local opt-out during staging stops the restore until the caller can retry', async t => {
  const home = fakeHome(), file = path.join(home, 'learning', 'learning.db');
  const { post, dispose } = plugin(home);
  t.after(() => { dispose(); fs.rmSync(home, { recursive: true, force: true }); });
  assert.equal((await post('settings.update', { researchWeb: true })).status, 200);
  const selected = (await post('backup.create')).body.result;
  const copy = fs.copyFileSync;
  const change = t.mock.method(fs, 'copyFileSync', (...args) => {
    copy(...args);
    const other = new DatabaseSync(file);
    try {
      assert.equal(other.prepare("UPDATE meta SET value='off' WHERE key='research_web'").run().changes, 1);
      assert.equal(other.prepare("SELECT value FROM meta WHERE key='research_web'").get().value, 'off');
    }
    finally { other.close(); }
  });
  try { assert.equal((await post('backup.restore', { name: selected.name })).status, 409); }
  finally { change.mock.restore(); }
  assert.equal((await post('settings.get')).body.result.researchWeb, false);
  assert.equal((await post('backup.restore', { name: selected.name })).status, 200);
  assert.equal((await post('settings.get')).body.result.researchWeb, false);
});

test('one-click delete: the learning library is empty after, nothing else in $DSH_HOME changed', async () => {
  const home = fakeHome();
  const { post } = plugin(home);
  await post('notebooks.create', { title: 'n' });
  await post('memories.create', { content: 'm' });
  await post('kb.documents.import', { title: 'd', kind: 'txt', text: '一些资料。'.repeat(50) });
  await post('backup.create');
  await post('data.export');
  const others = listFiles(home, 'learning');
  assert.ok(Object.keys(others).length >= 4);
  assert.equal((await post('data.summary')).body.result.notebooks, 1);
  assert.equal((await post('data.delete', {})).status, 400, 'needs the confirmation word');
  assert.equal((await post('data.delete', { confirm: 'yes' })).status, 400);
  assert.deepEqual((await post('data.delete', { confirm: 'delete-learning-data' })).body.result, { deleted: true });
  assert.equal(fs.existsSync(path.join(home, 'learning')), false, 'library, exports and backups are gone');
  assert.deepEqual(listFiles(home, 'learning'), others, 'every other file is byte for byte the same');
  // The library opens again, empty.
  const summary = (await post('data.summary')).body.result;
  assert.deepEqual(summary, { notebooks: 0, notes: 0, memories: 0, documents: 0, questions: 0, mistakes: 0, research: 0 });
});

test('restore: a backup replaces the library, the current one is kept as a backup first', async () => {
  const home = fakeHome();
  const { post } = plugin(home);
  await post('notebooks.create', { title: 'before' });
  const backup = (await post('backup.create')).body.result;
  await post('notebooks.create', { title: 'after' });
  assert.equal((await post('notebooks.list')).body.result.length, 2);
  assert.equal((await post('backup.restore', { name: '../../settings.json' })).status, 404, 'only names in backups/');
  const restored = (await post('backup.restore', { name: backup.name })).body.result;
  assert.equal(restored.restored, backup.name);
  assert.ok(restored.previous);
  assert.deepEqual((await post('notebooks.list')).body.result.map((b) => b.title), ['before']);
  assert.equal((await post('backup.list')).body.result.length, 2, 'the replaced library is a backup now');
  // Restoring the safety copy brings "after" back.
  const back = (await post('backup.restore', { name: restored.previous })).body.result;
  assert.equal(back.restored, restored.previous);
  assert.equal((await post('notebooks.list')).body.result.length, 2);
});

test('restore refuses new writes and deletion while draining the live indexer', async (t) => {
  const home = fakeHome();
  let release, entered;
  t.after(() => { release?.('en'); });
  const started = new Promise(resolve => { entered = resolve; });
  const { post, instance } = plugin(home, { embedder: {
    detect: () => new Promise(resolve => { release = resolve; entered(); }),
    embed: async () => ({ available: false }),
  } });
  await post('notebooks.create', { title: 'backup original' });
  const backup = (await post('backup.create')).body.result;
  await post('settings.update', { appleEmbedding: true });
  await post('notebooks.create', { title: 'write acknowledged before restore' });
  await post('kb.documents.import', { title: 'live', kind: 'txt', text: 'An example document.' });
  assert.ok(instance.indexing(), 'the indexing promise must be pending before restore');
  await started;
  const restoring = post('backup.restore', { name: backup.name });
  // Inline request handlers reach closeLibrary before this next event-loop callback.
  await new Promise(resolve => setImmediate(resolve));
  try {
    assert.equal((await post('notebooks.create', { title: 'write made during restore' })).status, 409);
    assert.equal((await post('data.delete', { confirm: 'delete-learning-data' })).status, 409);
    assert.equal((await post('backup.delete', { name: backup.name })).status, 409);
  } finally { release('en'); await restoring; }
  assert.equal((await restoring).body.result.restored, backup.name);
  assert.deepEqual((await post('notebooks.list')).body.result.map(n => n.title), ['backup original']);
  const safety = (await restoring).body.result.previous;
  assert.equal((await post('backup.restore', { name: safety })).status, 200);
  assert.deepEqual((await post('notebooks.list')).body.result.map(n => n.title).sort(),
    ['backup original', 'write acknowledged before restore']);
  assert.equal((await post('notebooks.create', { title: 'write after restore' })).status, 200);
});

test('in-flight semantic searches return a conflict after the library they read is replaced', async () => {
  const home = fakeHome();
  const pending = [];
  const model = 'apple-nl-sentence/en/r1';
  const { post, tools, student } = plugin(home, { embedder: {
    detect: async () => null,
    embed: () => new Promise(resolve => pending.push(resolve)),
  } });
  await post('kb.documents.import', { title: 'Original', kind: 'txt', text: 'original archive' });
  const backup = (await post('backup.create')).body.result;
  const live = (await post('kb.documents.import', { title: 'Live only', kind: 'txt', text: 'retired library' })).body.result;
  const [chunk] = (await post('kb.vectors.pending', { model, documentId: live.id })).body.result;
  assert.ok(chunk);
  assert.equal((await post('kb.vectors.put', { model, items: [{ chunkId: chunk.chunkId, vector: [1, 0, 0] }] })).status, 200);
  await post('settings.update', { appleEmbedding: true });
  const searches = ['kb.search', 'kb.smartSearch'].map(method => post(method, { query: 'retired library' }));
  const kb = tools.get('learning_kb');
  const exec = await student();
  const toolSearch = kb.execute({ action: 'search', query: 'retired library' }, exec).then(
    result => ({ result }), error => ({ error }),
  );
  try {
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(pending.length, 3, 'all three queries must be suspended in embedding');
    assert.equal((await post('backup.restore', { name: backup.name })).status, 200);
  } finally { for (const resume of pending) resume({ available: true, model, vectors: [[1, 0, 0]] }); }
  for (const result of await Promise.all(searches)) {
    assert.equal(result.status, 409);
    assert.equal(result.body.error.kind, 'conflict');
  }
  assert.equal((await toolSearch).error?.kind, 'conflict');
  assert.equal((await post('kb.search', { query: 'original archive' })).body.result.results[0].documentTitle, 'Original');
  assert.equal((await kb.execute({ action: 'search', query: 'original archive' }, exec)).results[0].documentTitle, 'Original');
});

test('names: the phone\'s local time when the app sends it, UTC otherwise; a bad one is ignored', () => {
  assert.equal(stamp(Date.UTC(2026, 10, 26, 17, 42, 17)), '2026-11-26-17-42-17');
  assert.equal(stamp(Date.UTC(2026, 10, 26, 17, 42, 17), '2026-11-27-01-42-17'), '2026-11-27-01-42-17');
  for (const bad of ['../x', '2026-11-27 01:42:17', '2026-11-27-01-42-17/..', 5]) {
    assert.equal(stamp(Date.UTC(2026, 10, 26, 17, 42, 17), bad), '2026-11-26-17-42-17');
  }
  const dir = temp('dsh-learning-local-');
  const store = new LearningStore(':memory:');
  assert.equal(backupLibrary(store, dir, 0, { local: '2026-11-27-01-42-17' }).name, 'learning-2026-11-27-01-42-17.db');
  assert.equal(path.basename(exportLibrary(store, dir, 0, { local: '2026-11-27-01-42-18' }).path), 'learning-export-2026-11-27-01-42-18');
  store.close();
});

test('backups list newest first by time, old UTC names and new local ones together', () => {
  const dir = temp('dsh-learning-order-');
  const store = new LearningStore(':memory:');
  const older = backupLibrary(store, dir, 0, { local: '2026-11-27-09-00-00' });
  const old = path.join(dir, 'backups', 'learning-20261126-150349.db');
  fs.copyFileSync(older.path, old);
  const t = Date.now() / 1000;
  fs.utimesSync(older.path, t - 200, t - 200);
  fs.utimesSync(old, t - 100, t - 100);
  const safety = backupLibrary(store, dir, 0, { local: '2026-11-27-08-00-00', tag: BEFORE_RESTORE });
  assert.equal(safety.kind, BEFORE_RESTORE);
  assert.deepEqual(listBackups(dir).map((b) => [b.name, b.kind]), [
    ['learning-2026-11-27-08-00-00-before-restore.db', BEFORE_RESTORE],
    ['learning-20261126-150349.db', 'manual'],
    ['learning-2026-11-27-09-00-00.db', 'manual'],
  ]);
  store.close();
});

test('a failed export preserves the last shared copy and leaves no partial private folder', t => {
  const dir = temp('dsh-study-publish-');
  const store = new LearningStore(':memory:');
  t.after(() => { store.close(); fs.rmSync(dir, { recursive: true, force: true }); });
  store.createMemory({ content: 'original' });
  const first = exportLibrary(store, dir, 0).path;
  const read = () => fs.readFileSync(path.join(first, 'data.json'));
  const original = read();
  store.createMemory({ content: 'newer' });
  const folder = path.dirname(first);
  fs.mkdirSync(path.join(folder, 'learning-export-my-notes'));
  const listing = fs.readdirSync(folder).sort();
  for (const method of ['writeFileSync', 'renameSync']) {
    const system = fs[method];
    const error = t.mock.method(fs, method, (...args) => {
      if (method === 'renameSync' || path.basename(args[0]) === 'README.md') {
        throw Object.assign(new Error('disk full'), { code: 'ENOSPC' });
      }
      return system(...args);
    });
    try {
      assert.throws(() => exportLibrary(store, dir, 0, { includeMemoryEvidence: true }), { code: 'ENOSPC' });
    } finally { error.mock.restore(); }
    assert.deepEqual(fs.readdirSync(folder).sort(), listing);
    assert.deepEqual(read(), original);
  }
  const retry = exportLibrary(store, dir, 0).path;
  assert.notEqual(first, retry);
  assert.equal(fs.existsSync(first), false);
  assert.ok(fs.existsSync(path.join(folder, 'learning-export-my-notes')));
  assert.equal(JSON.parse(fs.readFileSync(path.join(retry, 'data.json'))).memories.length, 2);
});

test('a new export replaces the earlier ones: only the newest folder is kept', () => {
  const dir = temp('dsh-learning-exports-');
  const store = new LearningStore(':memory:');
  const first = exportLibrary(store, dir, 0, { local: '2026-11-27-01-00-00' }).path;
  fs.mkdirSync(path.join(dir, 'exports', 'kept-by-someone-else'));
  const second = exportLibrary(store, dir, 0, { local: '2026-11-27-01-00-05' }).path;
  assert.equal(fs.existsSync(first), false);
  assert.equal(fs.existsSync(second), true);
  assert.deepEqual(fs.readdirSync(path.join(dir, 'exports')).sort(), ['kept-by-someone-else', path.basename(second)].sort(), 'only export folders are removed');
  store.close();
});

test('deleting one backup: only an exact name from the list, nothing outside backups/', async () => {
  const home = fakeHome();
  const { post } = plugin(home);
  await post('notebooks.create', { title: 'x' });
  const a = (await post('backup.create', { local: '2026-11-27-01-00-00' })).body.result;
  const b = (await post('backup.create', { local: '2026-11-27-01-00-01' })).body.result;
  assert.equal('path' in a, false, 'the app is not given engine paths');
  for (const bad of ['../learning.db', `../backups/${a.name}`, 'learning.db', '', a.name.toUpperCase()]) {
    assert.equal((await post('backup.delete', { name: bad })).status, 404, bad);
  }
  assert.deepEqual((await post('backup.delete', { name: a.name })).body.result, { deleted: a.name });
  assert.deepEqual((await post('backup.list')).body.result.map((x) => x.name), [b.name]);
  assert.equal((await post('notebooks.list')).body.result.length, 1, 'the library is untouched');
  assert.equal((await post('backup.delete', { name: a.name })).status, 404, 'already gone');
});

test('the backup taken before a restore is marked as such', async () => {
  const home = fakeHome();
  const { post } = plugin(home);
  const backup = (await post('backup.create', { local: '2026-11-27-01-00-00' })).body.result;
  const restored = (await post('backup.restore', { name: backup.name, local: '2026-11-27-01-05-00' })).body.result;
  assert.equal(restored.previous, 'learning-2026-11-27-01-05-00-before-restore.db');
  const list = (await post('backup.list')).body.result;
  assert.deepEqual(list.map((x) => x.kind), ['before-restore', 'manual']);
  assert.ok(list.every((x) => Number.isInteger(x.createdAt)));
});

test('import over the route: data.json content into an empty library', async () => {
  const home = fakeHome();
  const source = filled(new LearningStore(':memory:'));
  const data = dumpLibrary(source);
  const { post } = plugin(home);
  assert.deepEqual((await post('data.import', { data })).body.result, { imported: true });
  assert.equal((await post('notebooks.list')).body.result.length, 2);
  assert.equal((await post('data.import', { data })).status, 409);
  source.close();
});

test('portable data never grants automatic drafts or replaces an explicit local preference', () => {
  for (const source of [true, false, null]) for (const local of [true, false, null]) {
    const from = new LearningStore(':memory:');
    const to = new LearningStore(':memory:');
    try {
      if (source !== null) from.updateSettings({ taskEndSkillProposals: source });
      if (local !== null) to.updateSettings({ taskEndSkillProposals: local });
      importLibrary(to, dumpLibrary(from));
      assert.equal(to.taskEndSkillProposalPreference(), local ?? (source === false ? false : null));
    } finally { from.close(); to.close(); }
  }
});

test('a portable learning import respects local privacy and device preferences', () => {
  const store = new LearningStore(':memory:');
  try {
    store.updateSettings({ injectMemories: false, appleEmbedding: true, researchWeb: false, taskEndSkillProposals: false });
    assert.equal(isEmpty(store), true, 'settings do not by themselves block an import');
    importLibrary(store, {
      format: EXPORT_FORMAT, version: 1,
      settings: { injectMemories: true, appleEmbedding: false, researchWeb: true, taskEndSkillProposals: true },
      memories: [{ content: '高考物理复习', source: 'user', createdAt: 1, updatedAt: 2 }],
    });
    assert.deepEqual(store.getSettings(), {
      injectMemories: false, appleEmbedding: true, researchWeb: false, taskEndSkillProposals: false,
    });
    assert.equal(dumpLibrary(store).memories[0].content, '高考物理复习');
  } finally { store.close(); }
});

test('a fresh library migrates opt-outs, but an imported true does not write an opt-in', () => {
  const store = new LearningStore(':memory:');
  try {
    importLibrary(store, {
      format: EXPORT_FORMAT, version: 1,
      settings: { injectMemories: false, appleEmbedding: true, researchWeb: false, taskEndSkillProposals: false },
    });
    assert.deepEqual(store.getSettings(), {
      injectMemories: false, appleEmbedding: true, researchWeb: false, taskEndSkillProposals: false,
    });
    assert.equal(store.db.prepare("SELECT value FROM meta WHERE key = 'kb_apple_embedding'").get(), undefined);
  } finally { store.close(); }
});

test('collections without documents still make a learning library nonempty', () => {
  const store = new LearningStore(':memory:');
  try {
    store.createCollection({ name: '春考复习资料' });
    assert.equal(isEmpty(store), false);
    assert.throws(() => importLibrary(store, {
      format: EXPORT_FORMAT, version: 1,
      settings: { injectMemories: false },
      memories: [{ content: 'should not merge', createdAt: 1, updatedAt: 2 }],
    }), { kind: 'conflict' });
    assert.equal(store.listCollections()[0].name, '春考复习资料');
    assert.deepEqual(dumpLibrary(store).memories, []);
  } finally { store.close(); }
});

test('SQLite restore recovers study data without reviving explicitly disabled permissions', async (t) => {
  const home = fakeHome();
  const { post, dispose } = plugin(home);
  t.after(() => { dispose(); fs.rmSync(home, { recursive: true, force: true }); });
  assert.equal((await post('settings.update', {
    injectMemories: true, researchWeb: true, taskEndSkillProposals: true,
  })).status, 200);
  await post('notebooks.create', { title: '复习笔记' });
  const backup = (await post('backup.create')).body.result;
  const source = listBackups(path.join(home, 'learning')).find((b) => b.name === backup.name);
  const original = fs.readFileSync(source.path);
  await post('notebooks.create', { title: '较新的笔记' });
  await post('settings.update', { injectMemories: false, researchWeb: false, taskEndSkillProposals: false });

  const restored = await post('backup.restore', { name: backup.name });
  assert.equal(restored.status, 200);
  assert.deepEqual((await post('notebooks.list')).body.result.map((row) => row.title), ['复习笔记']);
  const settings = (await post('settings.get')).body.result;
  assert.equal(settings.injectMemories, false);
  assert.equal(settings.researchWeb, false);
  assert.equal(settings.taskEndSkillProposals, false);
  assert.deepEqual(fs.readFileSync(source.path), original, 'the selected backup is unchanged');
  const snapshot = listBackups(path.join(home, 'learning')).find((b) => b.name === restored.body.result.previous);
  const safety = new LearningStore(snapshot.path);
  try {
    assert.equal(safety.listNotebooks().length, 2);
    assert.equal(safety.getSettings().researchWeb, false);
  } finally { safety.close(); }
});

test('portable study collections retain empty groups and document membership', () => {
  const source = new LearningStore(':memory:');
  const target = new LearningStore(':memory:');
  try {
    const maths = source.createCollection({ name: '数学复习', description: '导数和函数' });
    source.createCollection({ name: '物理复习', description: '待收集' });
    source.importDocument({ title: '函数讲义', kind: 'txt', text: '函数与导数整理。', collectionId: maths.id });
    source.importDocument({ title: '零散笔记', kind: 'txt', text: '先复习基础。' });
    const exported = JSON.parse(JSON.stringify(dumpLibrary(source)));
    importLibrary(target, exported);
    assert.deepEqual(target.listCollections().map(({ name, description, documentCount }) => [name, description, documentCount]).sort(),
      [['数学复习', '导数和函数', 1], ['物理复习', '待收集', 0]]);
    const newMaths = target.listCollections().find(({ name }) => name === '数学复习');
    assert.deepEqual(target.listDocuments().filter((d) => d.collectionId === newMaths.id).map((d) => d.title), ['函数讲义']);
    assert.equal(dumpLibrary(target).documents.find((d) => d.title === '零散笔记').collection, null);
  } finally { source.close(); target.close(); }
});

test('a broken portable collection reference rolls back the whole import', () => {
  const source = new LearningStore(':memory:');
  const target = new LearningStore(':memory:');
  try {
    const collection = source.createCollection({ name: '练习' });
    source.createNotebook({ title: '不会留下的笔记本' });
    source.updateSettings({ researchWeb: false });
    source.importDocument({ title: '练习题', kind: 'txt', text: '读题并复核。', collectionId: collection.id });
    const exported = JSON.parse(JSON.stringify(dumpLibrary(source)));
    exported.documents[0].collection = 404;
    assert.throws(() => importLibrary(target, exported), { kind: 'invalid' });
    assert.equal(isEmpty(target), true);
    assert.equal(target.hasExplicitSetting('researchWeb'), false);
  } finally { source.close(); target.close(); }
});

test('old portable files with ungrouped study documents still import', () => {
  const store = new LearningStore(':memory:');
  try {
    importLibrary(store, { format: EXPORT_FORMAT, version: 1, documents: [{
      title: '旧版资料', kind: 'txt', text: '保持旧文件可用。', createdAt: 123,
    }] });
    assert.deepEqual(store.listCollections(), []);
    assert.equal(store.listDocuments()[0].title, '旧版资料');
    assert.equal(dumpLibrary(store).documents[0].collection, null);
  } finally { store.close(); }
});

test('only an explicit, validated restore can replace orphaned data; preserve WAL-only rows and opt-outs', async (t) => {
  const home = fakeHome();
  let dispose;
  t.after(() => { dispose?.(); fs.rmSync(home, { recursive: true, force: true }); });
  const dir = path.join(home, 'learning');
  const file = path.join(dir, 'learning.db');
  const source = path.join(home, 'fixture.db');
  const healthy = new LearningStore(source);
  healthy.createNotebook({ title: '可用备份' });
  const flags = { researchWeb: false, injectMemories: false, appleEmbedding: false, taskEndSkillProposals: false };
  healthy.updateSettings(Object.fromEntries(Object.keys(flags).map(key => [key, true])));
  const good = backupLibrary(healthy, dir);
  healthy.close();

  // Stationary synthetic fixture: simulate a previous process leaving a committed WAL.
  const writer = new DatabaseSync(source);
  try {
    writer.exec(`
      PRAGMA foreign_keys = OFF; PRAGMA wal_autocheckpoint = 0;
      INSERT INTO notes VALUES(1,2,'原笔记','尚未写回的内容',1,1);
      UPDATE meta SET value='off' WHERE key IN ('research_web','inject_memories','kb_apple_embedding','task_end_skill_proposals');
    `);
    for (const suffix of ['', '-wal', '-shm']) fs.copyFileSync(source + suffix, file + suffix);
  } finally { writer.close(); }
  const main = fs.readFileSync(file), wal = fs.readFileSync(file + '-wal');
  const quarantines = () => fs.readdirSync(dir).filter(name => name.startsWith('.learning-recovery-'));
  const instance = plugin(home);
  const { post } = instance;
  dispose = instance.dispose;
  assert.equal((await post('notebooks.create', { title: '不能复用 ID' })).status, 409);
  assert.equal((await post('backup.create')).status, 409);
  assert.equal((await post('backup.list')).body.result[0].name, good.name);
  const invalid = path.join(dir, 'backups', 'invalid.db');
  fs.writeFileSync(invalid, 'not a database');
  assert.equal((await post('backup.restore', { name: 'invalid.db' })).status, 400);
  assert.deepEqual(quarantines(), []);
  assert.ok(fs.readFileSync(file).equals(main));
  assert.ok(fs.readFileSync(file + '-wal').equals(wal));

  const copy = fs.copyFileSync;
  const failed = t.mock.method(fs, 'copyFileSync', (from, to, ...rest) => {
    if (from === file + '-wal') throw Object.assign(new Error('full'), { code: 'ENOSPC' });
    return copy(from, to, ...rest);
  });
  const restore = () => post('backup.restore', { name: good.name });
  try { assert.equal((await restore()).status, 503); } finally { failed.mock.restore(); }
  assert.ok(fs.readFileSync(file).equals(main));
  assert.ok(fs.readFileSync(file + '-wal').equals(wal));

  const restored = await restore();
  assert.equal(restored.status, 200, JSON.stringify(restored.body));
  assert.equal(restored.body.result.previous, null, 'do not advertise broken data as a restorable backup');
  assert.deepEqual((await post('settings.get')).body.result, flags);
  assert.deepEqual((await post('notebooks.list')).body.result.map(b => b.title), ['可用备份']);
  assert.equal(quarantines().length, 1);
  const kept = path.join(dir, quarantines()[0]);
  assert.ok(fs.readFileSync(path.join(kept, 'learning.db')).equals(main));
  assert.ok(fs.readFileSync(path.join(kept, 'learning.db-wal')).equals(wal));
  assert.ok(fs.existsSync(path.join(kept, 'learning.db-shm')));
  const preserved = new DatabaseSync(path.join(kept, 'snapshot.db'), { readOnly: true });
  try {
    assert.equal(preserved.prepare('PRAGMA quick_check').get().quick_check, 'ok');
    assert.equal(preserved.prepare('PRAGMA foreign_key_check').get().table, 'notes');
    assert.equal(preserved.prepare('SELECT body FROM notes WHERE id=1').get().body, '尚未写回的内容');
  } finally { preserved.close(); }
});

test('explicit recovery refuses another active SQLite writer rather than replacing an open library', async (t) => {
  const home = fakeHome();
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const dir = path.join(home, 'learning');
  const file = path.join(dir, 'learning.db');
  const store = new LearningStore(file);
  const good = backupLibrary(store, dir);
  store.close();
  const writer = new DatabaseSync(file);
  try {
    writer.exec("PRAGMA foreign_keys=OFF; INSERT INTO notes VALUES(1,99,'','unmatched',1,1); BEGIN IMMEDIATE");
    const { post } = plugin(home);
    assert.equal((await post('backup.restore', { name: good.name })).status, 409);
    assert.equal(writer.prepare('SELECT body FROM notes').get().body, 'unmatched');
    assert.equal(fs.readdirSync(dir).some(name => name.startsWith('.learning-recovery-')), false);
  } finally { writer.close(); }
  assert.throws(() => new LearningStore(file), { kind: 'conflict' });
});

test('every retained file and both directories must sync before switching journal or replacing a blocked library', async (t) => {
  const home = fakeHome();
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const dir = path.join(home, 'learning'), file = path.join(dir, 'learning.db');
  const clean = new LearningStore(file);
  const selected = backupLibrary(clean, dir);
  clean.close();
  const old = new DatabaseSync(file);
  old.exec("PRAGMA journal_mode=DELETE; PRAGMA foreign_keys=OFF; INSERT INTO notes VALUES(1,99,'','do not lose',1,1)");
  old.close();
  const bytes = fs.readFileSync(file);
  const { post } = plugin(home);
  const originalSync = fs.fsyncSync, prepare = DatabaseSync.prototype.prepare;
  let calls = 0, failAt, locked, switched;
  t.mock.method(fs, 'fsyncSync', fd => {
    if (++calls === failAt) throw Object.assign(new Error('synthetic sync failure'), { code: 'EIO' });
    originalSync(fd);
  });
  t.mock.method(DatabaseSync.prototype, 'prepare', function (sql, ...args) {
    if (sql === 'PRAGMA locking_mode = EXCLUSIVE') locked = this;
    if (this === locked && sql === 'PRAGMA journal_mode = DELETE') switched = true;
    return prepare.call(this, sql, ...args);
  });
  // Staged candidate, then raw database + directory + parent, then snapshot + directory + parent.
  for (failAt = 1; failAt <= 7; failAt++) {
    calls = 0;
    switched = false;
    assert.equal((await post('backup.restore', { name: selected.name })).status, 503);
    assert.equal(calls, failAt);
    assert.equal(switched, false);
    assert.ok(fs.readFileSync(file).equals(bytes));
  }
});

test('a failure introduced inside v12 keeps the valid source and accepts an explicitly chosen newer backup', async (t) => {
  const home = fakeHome();
  let dispose;
  t.after(() => { dispose?.(); fs.rmSync(home, { recursive: true, force: true }); });
  const dir = path.join(home, 'learning'), file = path.join(dir, 'learning.db');
  const selected = new LearningStore(path.join(home, 'good.db'));
  selected.createNotebook({ title: '恢复到此处' });
  const good = backupLibrary(selected, dir);
  selected.close();
  const db = new DatabaseSync(file);
  for (const migrate of MIGRATIONS.slice(0, 11)) migrate(db, { fts: false });
  db.exec(`PRAGMA application_id=${APPLICATION_ID}; PRAGMA user_version=11;
    INSERT INTO notebooks VALUES(1,'旧本',1,1);
    INSERT INTO notes VALUES(1,1,'','完好原笔记',1,1);
    INSERT INTO meta VALUES('research_web','off')`);
  const oldBackup = backupLibrary({ db }, dir);
  db.close();
  const original = fs.readFileSync(file);
  const rebuild = MIGRATIONS[11];
  const instance = plugin(home);
  const { post } = instance;
  dispose = instance.dispose;
  try {
    MIGRATIONS[11] = (db, options) => {
      rebuild(db, options);
      db.exec("UPDATE notes SET notebook_id=2; UPDATE meta SET value='on' WHERE key='research_web'");
    };
    assert.equal((await post('status')).status, 409);
    assert.equal((await post('backup.restore', { name: oldBackup.name })).status, 400);
    assert.ok(fs.readFileSync(file).equals(original));
    const reply = await post('backup.restore', { name: good.name });
    assert.equal(reply.status, 200, JSON.stringify(reply.body));
    assert.equal(reply.body.result.previous, null);
    assert.equal((await post('settings.get')).body.result.researchWeb, false);
    const kept = fs.readdirSync(dir).find(name => name.startsWith('.learning-recovery-'));
    const source = new DatabaseSync(path.join(dir, kept, 'snapshot.db'), { readOnly: true });
    try {
      assert.equal(source.prepare('PRAGMA user_version').get().user_version, 11);
      assert.equal(source.prepare('PRAGMA foreign_key_check').get(), undefined);
      assert.equal(source.prepare('SELECT body FROM notes').get().body, '完好原笔记');
    } finally { source.close(); }
  } finally { MIGRATIONS[11] = rebuild; }
});
