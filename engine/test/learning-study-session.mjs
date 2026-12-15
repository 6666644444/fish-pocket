// Test-only engine process for learning-research-parity. No model, network or Swift bridge.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { call } from '../plugins/learning/index.mjs';
import { dumpLibrary } from '../plugins/learning/portable.mjs';
import { quizTool } from '../plugins/learning/quiz-tool.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';

const [, , phase, file] = process.argv;
const tzOffset = 480;
if (phase === 'study' || phase === 'review') {
  const input = JSON.parse(fs.readFileSync(0, 'utf8'));
  const day = phase === 'study' ? 13 : 14;
  const store = new LearningStore(file, { now: () => Date.UTC(2026, 11, day, 1) });
  const open = () => store;
  const rpc = async (method, params = {}) => {
    const response = await call(open, method, params);
    const body = await response.json();
    assert.equal(response.status, 200, method + ': ' + JSON.stringify(body.error));
    return body.result;
  };
  try {
    const result = phase === 'study' ? await study(open, rpc, input) : await review(open, rpc, input);
    fs.writeFileSync(1, JSON.stringify(result));
  } finally {
    store.close();
  }
}

async function study(open, rpc, document) {
  const doc = await rpc('kb.documents.import', document);
  const { results: [hit] } = await rpc('kb.search', { query: 'motion' });
  assert.deepEqual([hit.documentId, hit.pageStart, hit.pageEnd], [doc.id, 1, 1]);
  assert.match(hit.sourceRevision, /^[a-f0-9]{32}$/);
  assert.equal(hit.label, '《运动练习》第 1 页');

  // Fixed tool input stands in for the model. Keep the retrieved sentence and citation.
  const question = {
    kind: 'choice', prompt: hit.excerpt + ' 速度是多少？', options: ['3 m/s', '4 m/s'],
    answer: 'B', explanation: '12 ÷ 3 = 4 m/s', sourceRef: hit.label,
  };
  const learner = { session: { id: 'study-smoke' } };
  // This process exercises learning storage without the agent loop. Production
  // derives the admission from pre-step; its separate integration tests do not stub it.
  const { saved: [{ id }] } = await quizTool(open, { canWrite: ({ agent }) => agent === learner }).execute(
    { action: 'save', questions: [question] }, { agent: learner },
  );
  const grade = await rpc('quiz.answer', { id, answer: 'A', tzOffset });
  assert.deepEqual([grade.verdict, grade.gradedBy, grade.mistakeBook], ['incorrect', 'rule', 'added']);
  assert.equal(grade.dueAt, Date.UTC(2026, 11, 13, 16)); // next midnight, UTC+08

  await rpc('notebooks.create', { title: '错题笔记' });
  const [book] = await rpc('notebooks.list');
  assert.ok(book.editIdentity);
  const note = await rpc('notes.createChecked', {
    notebookId: book.id, expectedNotebook: book.editIdentity, title: '匀速运动',
    body: [hit.label, question.prompt, grade.explanation].join('\n'),
  });
  return { documentId: doc.id, chunkId: hit.chunkId, sourceRevision: hit.sourceRevision, questionId: id, noteId: note.id };
}

async function review(open, rpc, { documentId, chunkId, sourceRevision, questionId, noteId }) {
  const doc = await rpc('kb.documents.get', { id: documentId, sourceRevision });
  assert.deepEqual([doc.sourceName, doc.hasPDF, doc.sourceRevision], ['motion.pdf', true, sourceRevision]);
  const chunk = await rpc('kb.chunks.get', { id: chunkId, documentId, sourceRevision });
  assert.deepEqual([chunk.pageStart, chunk.pageEnd, chunk.sourceRevision], [1, 1, sourceRevision]);
  const source = await call(open, 'kb.documents.source', { id: documentId, sourceRevision });
  assert.equal(source.status, 200);
  assert.equal(source.headers.get('content-type'), 'application/pdf');

  const plan = await rpc('quiz.review', { tzOffset });
  assert.deepEqual([plan.total, plan.due, plan.questions.map(q => q.id)], [1, 1, [questionId]]);
  const [q] = plan.questions;
  assert.deepEqual([q.prompt, q.inMistakes, q.lastVerdict], [chunk.text + ' 速度是多少？', true, 'incorrect']);
  assert.equal('answer' in q, false);
  const attempts = await rpc('quiz.attempts', { questionId });
  assert.deepEqual(attempts.map(a => [a.answer, a.verdict]), [['A', 'incorrect']]);
  // sourceRef is portable data, not a tappable citation in QuizQuestion.
  assert.equal(dumpLibrary(open()).questions[0].sourceRef, '《运动练习》第 1 页');

  const [book] = await rpc('notebooks.list');
  assert.equal(book.title, '错题笔记');
  assert.ok(book.editIdentity);
  const notes = await rpc('notes.list', { notebookId: book.id, expectedNotebook: book.editIdentity });
  assert.deepEqual(notes.map(n => [n.id, n.title, n.body]), [
    [noteId, '匀速运动', '《运动练习》第 1 页\n' + q.prompt + '\n12 ÷ 3 = 4 m/s'],
  ]);
  const retry = await rpc('quiz.answer', { id: questionId, answer: 'B', tzOffset });
  assert.deepEqual([retry.verdict, retry.streak], ['correct', 1]);
  assert.equal((await rpc('quiz.review', { tzOffset })).due, 0);
  return { text: chunk.text, pdf: Buffer.from(await source.arrayBuffer()).toString('base64') };
}
