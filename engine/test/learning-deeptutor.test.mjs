import assert from 'node:assert/strict';
import test from 'node:test';
import { kbTool, masteryTool, memoryTool, notebookTool, searchArxiv, visualizeTool } from '../plugins/learning/deeptutor-tools.mjs';
import { MODES, modeInstructions } from '../plugins/learning/modes.mjs';
import { grade, normalizeQuestion, scheduleSM2 } from '../plugins/learning/quiz.mjs';
import { quizTool } from '../plugins/learning/quiz-tool.mjs';
import { runResearch } from '../plugins/learning/research.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';

test('DeepTutor 5 question kinds normalize, grade, and schedule with SM-2', () => {
  const store = new LearningStore(':memory:');
  try {
    const saved = store.saveQuestions({
      questions: [
        { kind: 'multi', prompt: '质数有哪些？', options: ['2', '3', '4', '5'], answer: 'A,B,D', topic: '数学', difficulty: 'medium', knowledgePoint: '质数' },
        { kind: 'boolean', prompt: '1 是质数', answer: 'false', topic: '数学' },
        { kind: 'blank', prompt: '牛顿第一定律又称____', answer: '惯性定律|牛顿惯性定律', topic: '物理' },
      ],
    });
    assert.equal(saved.length, 3);
    assert.equal(grade(normalizeQuestion({ kind: 'multi', prompt: 'p', options: ['2', '3', '4'], answer: 'AB' }), 'A B').verdict, 'correct');
    assert.equal(grade(normalizeQuestion({ kind: 'multi', prompt: 'p', options: ['2', '3', '4'], answer: 'AB' }), 'A').verdict, 'partial');
    assert.equal(grade(normalizeQuestion({ kind: 'multi', prompt: 'p', options: ['2', '3', '4'], answer: 'AB' }), 'AC').verdict, 'incorrect');
    assert.equal(grade(normalizeQuestion({ kind: 'boolean', prompt: 'p', answer: '错' }), 'false').verdict, 'correct');
    assert.equal(grade(normalizeQuestion({ kind: 'blank', prompt: 'p', answer: '惯性定律|牛顿惯性定律' }), '惯性定律').verdict, 'correct');

    const now = Date.UTC(2026, 11, 1);
    const s1 = scheduleSM2({}, 'good', now);
    assert.equal(s1.intervalDays, 3);
    assert.equal(s1.streak, 1);
    const s2 = scheduleSM2(s1, 'easy', now + 3 * 86_400_000);
    assert.ok(s2.intervalDays > 9);
    assert.ok(s2.ease > 2.5);
    const s3 = scheduleSM2(s2, 'again', now + 15 * 86_400_000);
    assert.equal(s3.lapses, 1);
    assert.equal(s3.streak, 0);

    const rated = store.rateQuestion({ id: saved[0].id, rating: 'good' });
    assert.equal(rated.intervalDays, 3);
    const fetched = store.getQuestion({ id: saved[0].id });
    assert.equal(fetched.inMistakes, true);
    assert.equal(fetched.intervalDays, 3);
  } finally {
    store.close();
  }
});

test('DeepTutor tools: KB SmartRetriever, Notebook + Anki flashcards, L1-L3 Memory, Mastery DAG, Visuals, and Quiz explore', async () => {
  const store = new LearningStore(':memory:');
  try {
    const col = store.createCollection({ name: '线性代数', description: '教材与笔记' });
    store.importDocument({
      title: '矩阵论讲义',
      kind: 'docx',
      text: '特征值与特征向量是线性代数核心。若 Av = λv 且 v 非零，则 λ 为矩阵 A 的特征值。\n\n奇异值分解把任意矩阵分解为 U Σ V^T。',
      collectionId: col.id,
    });

    const kb = kbTool(() => store);
    const searchRes = await kb.execute({ action: 'search', query: '特征值', queries: ['奇异值分解'], collectionId: col.id });
    assert.ok(searchRes.results.length >= 1);
    const chunkRes = await kb.execute({ action: 'read_chunk', chunkId: searchRes.results[0].chunkId, contextChunks: 1 });
    assert.equal(chunkRes.documentTitle, '矩阵论讲义');

    const nb = notebookTool(() => store);
    const book = (await nb.execute({ action: 'create_notebook', title: '线代笔记' })).notebook;
    const note = (await nb.execute({ action: 'write_note', notebookId: book.id, title: '特征值', body: 'Av = λv' })).note;
    await nb.execute({ action: 'append_note', noteId: note.id, body: '几何意义：只伸缩不旋转。' });
    const fullNote = (await nb.execute({ action: 'read_note', noteId: note.id })).note;
    assert.match(fullNote.body, /只伸缩不旋转/);
    await nb.execute({ action: 'save_flashcard', notebookId: book.id, noteId: note.id, front: '特征值定义', back: 'Av = λv', tags: 'linear-algebra' });
    const anki = await nb.execute({ action: 'export_anki', notebookId: book.id });
    assert.equal(anki.count, 1);
    assert.match(anki.text, /#deck:DeepTutor::线代笔记/);
    assert.match(anki.text, /特征值定义\tAv = λv\tlinear-algebra/);

    const mem = memoryTool(() => store);
    await mem.execute({ action: 'write', content: '对特征值几何意义掌握较快', category: 'mastery', confidence: 0.9, evidence: ['note#1'] });
    await mem.execute({ action: 'synthesize', summary: '线性代数基础扎实，需多练 SVD 应用题', strengths: ['特征值'], gaps: ['SVD'], plan: ['做 3 道 SVD 习题'] });
    const readMem = await mem.execute({ action: 'read' });
    assert.equal(readMem.memories.length, 1);
    assert.match(readMem.synthesis.summary, /SVD/);
    const traces = await mem.execute({ action: 'recent_activity', days: 7 });
    assert.ok(traces.traces.length >= 2);

    const mastery = masteryTool(() => store);
    const pathObj = (await mastery.execute({
      action: 'create_path',
      title: '特征值与 SVD',
      goal: '彻底掌握矩阵分解',
      nodes: [
        { title: '行列式与逆矩阵', prerequisites: [] },
        { title: '特征值与特征向量', prerequisites: [1] },
        { title: '奇异值分解 SVD', prerequisites: [2] },
      ],
    })).path;
    assert.equal(pathObj.nodes[0].status, 'available');
    assert.equal(pathObj.nodes[1].status, 'locked');
    const unlocked = (await mastery.execute({ action: 'update_node', pathId: pathObj.id, ordinal: 1, status: 'mastered', masteryScore: 0.95, evidence: '全对 3 题' })).path;
    assert.equal(unlocked.nodes[1].status, 'available');
    assert.equal(unlocked.nodes[2].status, 'locked');

    const vis = visualizeTool(() => store);
    const v = (await vis.execute({ action: 'create', title: '特征向量伸缩演示', kind: 'svg', code: '<svg viewBox="0 0 100 100"></svg>', summary: '演示变换方向' })).visual;
    assert.equal(v.kind, 'svg');
    assert.equal((await vis.execute({ action: 'list' })).visuals.length, 1);

    const qTool = quizTool(() => store);
    const explored = await qTool.execute({ action: 'explore' });
    assert.equal(explored.kbDocuments.length, 1);
  } finally {
    store.close();
  }
});

test('DeepTutor arXiv search parser, new solve/mastery skills, and confirmable parallel research', async () => {
  assert.ok(MODES.solve && MODES.mastery);
  assert.match(modeInstructions('solve'), /Python/);
  assert.match(modeInstructions('mastery'), /learning_mastery/);

  const xml = `<feed><entry><id>http://arxiv.org/abs/2501.00001v1</id><title>Test Paper</title><published>2025-01-01T00:00:00Z</published><summary>Abstract text.</summary><author><name>Alice</name></author></entry></feed>`;
  const arxiv = await searchArxiv('attention', { fetchImpl: async () => ({ ok: true, text: async () => xml }) });
  assert.equal(arxiv.papers.length, 1);
  assert.equal(arxiv.papers[0].arxivId, '2501.00001v1');
  assert.equal(arxiv.papers[0].pdfUrl, 'https://arxiv.org/pdf/2501.00001v1.pdf');

  const store = new LearningStore(':memory:');
  try {
    const job = store.createResearchJob({ topic: 'Test concurrent research', depth: 'quick', sources: ['web'] });
    const fakeLlm = async ({ system }) => {
      if (system.includes('plan a deep-research')) {
        return JSON.stringify({ subtopics: [{ title: 'Part A', overview: 'A' }, { title: 'Part B', overview: 'B' }] });
      }
      if (system.includes('research one sub-topic')) {
        return JSON.stringify({ action: 'paper_search', query: 'test' });
      }
      if (system.includes('Summarise what the evidence')) return JSON.stringify({ summary: 'Found [CIT-block-1-turn-1-paper-search-1].' });
      if (system.includes('pick up to')) return JSON.stringify({ claims: [] });
      if (system.includes('Review a research run for gaps')) return JSON.stringify({ gaps: [] });
      if (system.includes('Plan a research report')) return JSON.stringify({ title: 'Report', sections: [{ title: 'S1', intent: 'all', blocks: ['B1', 'B2'] }] });
      if (system.includes('Write section')) return '## 1. S1\nFindings.';
      return '## Summary\nDone.';
    };
    const tools = {
      search: async () => ({ results: [{ title: 'Web', url: 'https://example.com', snippet: 'snippet' }] }),
      paper_search: async () => ({ papers: [{ title: 'Paper A', published: '2025-01-01', url: 'https://arxiv.org/abs/1', authors: ['A'], summary: 'great paper' }] }),
    };
    // Phase 2 confirmOutline pauses for review first.
    const paused = await runResearch(store, job.id, { llm: fakeLlm, tools, confirmOutline: true, concurrency: 2 });
    assert.equal(paused.status, 'paused');
    assert.equal(paused.phase, 'outline-review');
    assert.equal(paused.awaitingOutline, true);
    assert.equal(paused.outline.length, 2);

    // Confirm outline and run blocks concurrently.
    store.confirmResearchOutline({ id: job.id, subtopics: paused.outline });
    const finished = await runResearch(store, job.id, { llm: fakeLlm, tools, concurrency: 2 });
    assert.equal(finished.status, 'done');
    assert.ok(finished.report.includes('# Report'));
  } finally {
    store.close();
  }
});

test('learning_kb applies every scope to every query, including an empty whitelist', async (t) => {
  const s = new LearningStore(':memory:');
  t.after(() => s.close());
  const a = s.createCollection({ name: 'A' }), b = s.createCollection({ name: 'B' });
  const put = (title, collectionId) => s.importDocument({ title, collectionId, kind: 'txt', text: 'quartzbird hummingbird' });
  const inside = put('inside', a.id), outside = put('outside', b.id);
  const kb = kbTool(() => s);
  const titles = async filter => (await kb.execute({
    action: 'search', query: 'quartzbird', queries: ['hummingbird', 'qu'], ...filter,
  })).results.map(r => r.documentTitle);
  assert.deepEqual(await titles({ documentIds: [] }), []);
  assert.deepEqual(await titles({ documentIds: [], collectionId: a.id }), []);
  assert.deepEqual(await titles({ documentIds: [outside.id], collectionId: a.id }), []);
  assert.deepEqual(await titles({ documentIds: [inside.id, outside.id], collectionId: a.id }), ['inside']);
  assert.deepEqual(await titles({ documentIds: [outside.id] }), ['outside']);
  assert.deepEqual(await titles({ collectionId: b.id }), ['outside']);
  await assert.rejects(titles({ collectionId: 0.5 }), { kind: 'invalid' });
  await assert.rejects(titles({ documentIds: [0] }), { kind: 'invalid' });
});

test('learning_kb binds cited chunk reads to the searched revision and respects a zero radius', async (t) => {
  const s = new LearningStore(':memory:');
  t.after(() => s.close());
  const put = title => s.importDocument({ title, kind: 'txt', text: 'quartzbird '.repeat(400) });
  const old = put('old');
  const kb = kbTool(() => s);
  const session = { agent: { session: { id: 'ordinary' } } };
  const search = () => kb.execute({ action: 'search', query: 'quartzbird' }, session);
  const result = await search();
  const { chunkId, documentId, sourceRevision } = result.results[0];
  const read = { action: 'read_chunk', chunkId, contextChunks: 0 };
  assert.ok(old.chunkCount > 1);
  assert.equal((await kb.execute(read, session)).chunks.length, 1);
  await assert.rejects(kb.execute(read, { agent: { session: { id: 'other' } } }), { kind: 'conflict' });
  assert.match(kb.output.render({ action: 'search' }, result)[0].text, new RegExp(sourceRevision));
  assert.ok((await kb.execute({ ...read, contextChunks: 1, documentId, sourceRevision }, session)).chunks.length > 1);
  s.deleteDocument({ id: old.id });
  const fresh = put('replacement');
  assert.equal(fresh.id, documentId);
  await assert.rejects(kb.execute(read, session), { kind: 'conflict' });
  await assert.rejects(kb.execute({ ...read, documentId, sourceRevision }, session), { kind: 'conflict' });
  const replacement = (await search()).results[0];
  assert.equal(replacement.chunkId, chunkId);
  assert.notEqual(replacement.sourceRevision, sourceRevision);
  assert.equal((await kb.execute({ ...read, documentId, sourceRevision: replacement.sourceRevision }, session)).documentTitle, 'replacement');
  await assert.rejects(kb.execute({ ...read, documentId, sourceRevision }, session), { kind: 'conflict' });
});

test('mastery paths reject broken DAGs atomically but allow valid forward references', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const tool = masteryTool(() => store);
  const create = edges => tool.execute({
    action: 'create_path', title: 'DAG', nodes: edges.map((prerequisites, i) => ({ title: 'N' + i, prerequisites })),
  });
  for (const edges of [[[1]], [[2], [1]], [[], [3], [4], [2]], [[3], []], [[0]], [[1.5]]]) {
    await assert.rejects(create(edges), { kind: 'invalid' });
  }
  assert.deepEqual(store.listMasteryPaths(), []);
  const { path } = await create([[3, 2], [3], []]);
  assert.deepEqual(path.nodes.map(n => n.status), ['locked', 'locked', 'available']);
  assert.equal((await tool.execute({ action: 'next_node', pathId: path.id })).nextNode.ordinal, 3);
});

test('mastery paths protect prerequisites and scores without converting model guesses into completed nodes', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const tool = masteryTool(() => store);
  const path = store.createMasteryPath({ title: 'DAG', nodes: [
    { title: 'n1' }, { title: 'n2', prerequisites: [1] }, { title: 'n3', prerequisites: [2] },
  ] });
  const pathId = path.id;
  const mark = (ordinal, overrides = {}) => {
    const args = { action: 'update_node', pathId, ordinal, status: 'mastered', masteryScore: 0.9, evidence: 'two worked derivations', ...overrides };
    return tool.execute(JSON.parse(JSON.stringify(args))); // Omit unavailable fields as on the model wire.
  };
  await assert.rejects(mark(2), { kind: 'conflict' });
  for (const change of [{ masteryScore: 0 }, { masteryScore: -1 }, { masteryScore: 2 }, { masteryScore: undefined }, { evidence: ' ' }, { evidence: undefined }]) {
    await assert.rejects(mark(1, change), { kind: 'invalid' });
  }
  assert.deepEqual(store.getMasteryPath({ id: pathId }), path);
  // A learner's manual mark in the app need not invent model evidence.
  const manual = store.updateMasteryNode({ pathId, ordinal: 1, status: 'mastered', masteryScore: 1 });
  assert.equal(manual.nodes[1].status, 'available');
  const { path: progress } = await mark(2);
  assert.equal(progress.nodes[2].status, 'available');
  const reset = store.updateMasteryNode({ pathId, ordinal: 1, status: 'available', masteryScore: 0 });
  assert.equal(reset.nodes[2].status, 'locked', 'a reset closes unstarted descendants');
  assert.deepEqual(reset.nodes[1], progress.nodes[1], 'preserve completed work and its evidence');
  await assert.rejects(mark(3), { kind: 'conflict' });
  await mark(1);
  assert.equal((await mark(3)).path.status, 'completed');
});

test('learning_kb never mixes deleted or replaced sources into a multi-query result across async embedding', async (t) => {
  for (const change of ['delete', 'replace', 'remove-collection', 'replace-on-first-query', 'none']) {
    const s = new LearningStore(':memory:');
    t.after(() => s.close());
    const collectionId = s.createCollection({ name: 'Scope' }).id;
    const put = title => s.importDocument({ title, collectionId, kind: 'txt', text: 'quartzbird hummingbird' });
    const old = put('old');
    const { chunkId, sourceRevision } = s.searchKnowledge({ query: 'quartzbird' }).results[0];
    const model = 'apple-nl-sentence/en/r1';
    s.putVectors({ model, items: [{ chunkId, sourceRevision, vector: [1, 0] }] });
    let calls = 0;
    const embedder = { async embed() {
      if (++calls === (change === 'replace-on-first-query' ? 1 : 2)) {
        if (change === 'delete' || change.startsWith('replace')) s.deleteDocument({ id: old.id });
        if (change.startsWith('replace')) assert.equal(put('new').id, old.id);
        if (change === 'remove-collection') s.deleteCollection({ id: collectionId });
      }
      return { available: true, model, vectors: [[1, 0]] };
    } };
    const kb = kbTool(() => s, { embedder });
    const result = await kb.execute({
      action: 'search', query: 'quartzbird', queries: ['hummingbird'], collectionId, documentIds: [old.id],
    });
    assert.deepEqual(result.results.map(hit => hit.documentTitle), change === 'none' ? ['old'] : [], change);
    if (change !== 'replace-on-first-query') assert.equal(calls, 2);
  }
});
