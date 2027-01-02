import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import { isRemoteJsonValue } from '@deepseek-ai/dsh-typert-protocol';
import Learning, { ROUTE } from '../plugins/learning/index.mjs';
import {
  DAY_MS, MASTERY, REVIEW_DAYS, SHORT_GRADING, choiceIndex, dayStart, grade, keyTerms, nextMistake, normalizeAnswer, normalizeQuestion, scheduleSM2,
} from '../plugins/learning/quiz.mjs';

/** 2026-11-27 01:00 UTC: 09:00 in China, still the 26th in California. */
const T0 = Date.UTC(2026, 10, 27, 1);
import { TOOL, quizTool } from '../plugins/learning/quiz-tool.mjs';
import { APPLICATION_ID, LearningStore, MIGRATIONS, SCHEMA_VERSION } from '../plugins/learning/store.mjs';

const choice = { kind: 'choice', prompt: '2 + 2 = ?', options: ['3', '4', '5', '22'], answer: 'B', explanation: '2 加 2 等于 4', topic: '算术' };
const short = { kind: 'short', prompt: '导数的几何意义是什么？', answer: '函数图像在该点切线的斜率', topic: '微积分' };

// Validation

test('a choice question: letters stripped from options, answer stored as a letter', () => {
  const q = normalizeQuestion({ ...choice, options: ['A. 3', 'B) 4', 'C、5', '22'], answer: 1 });
  assert.deepEqual(q.options, ['3', '4', '5', '22']);
  assert.equal(q.answer, 'B');
  assert.equal(normalizeQuestion({ ...choice, answer: '(b)' }).answer, 'B');
});

test('bad questions are refused with a reason', () => {
  for (const [bad, why] of [
    [{ ...choice, kind: 'essay' }, /kind/],
    [{ ...choice, prompt: ' ' }, /prompt/],
    [{ ...choice, options: ['only'] }, /2 to 6/],
    [{ ...choice, options: ['1', '2', '3', '4', '5', '6', '7'] }, /2 to 6/],
    [{ ...choice, options: ['4', '4'] }, /different/],
    [{ ...choice, answer: 'E' }, /letter/],
    [{ ...choice, answer: 'A or B' }, /letter/],
    [{ ...short, answer: '' }, /answer/],
    [{ ...short, options: ['x'] }, /no options/],
    [null, /object/],
  ]) {
    assert.throws(() => normalizeQuestion(bad), why);
  }
  assert.deepEqual(normalizeQuestion({ ...short, options: [] }).options, []);
});

test('choiceIndex reads one option letter in common shapes', () => {
  assert.equal(choiceIndex('B', 4), 1);
  assert.equal(choiceIndex('b.', 4), 1);
  assert.equal(choiceIndex('我选 C', 4), 2);
  assert.equal(choiceIndex('(d)', 4), 3);
  assert.equal(choiceIndex(0, 4), 0);
  assert.equal(choiceIndex('E', 4), null);
  assert.equal(choiceIndex('A 或 B', 4), null);
  assert.equal(choiceIndex('BAD', 4), null, 'letters inside a word are not choices');
  assert.equal(choiceIndex('', 4), null);
});

// Grading

test('choice grading', () => {
  const q = normalizeQuestion(choice);
  assert.deepEqual(grade(q, 'B'), { verdict: 'correct', score: 1, gradedBy: 'rule', chosen: 'B' });
  assert.deepEqual(grade(q, 'a'), { verdict: 'incorrect', score: 0, gradedBy: 'rule', chosen: 'A' });
  assert.throws(() => grade(q, '4'), /option letter/);
  assert.throws(() => grade(q, 'C', { judged: 'correct' }) && grade(q, 'Z'), /option letter/);
  assert.equal(grade(q, 'C', { judged: 'correct' }).verdict, 'incorrect', 'a model verdict never overrides a choice');
});

test('short grading: normalised match, term overlap thresholds, the model verdict decides when given', () => {
  const q = normalizeQuestion(short);
  assert.equal(grade(q, '函数图像在该点切线的斜率。').verdict, 'correct');
  assert.equal(grade(q, '  函数图像，在该点 切线的斜率 ').verdict, 'correct', 'punctuation and spaces do not count');
  assert.equal(grade(q, '切线的斜率').verdict, 'partial');
  assert.equal(grade(q, '面积').verdict, 'incorrect');
  const english = normalizeQuestion({ kind: 'short', prompt: 'p', answer: 'The slope of the tangent line' });
  assert.equal(grade(english, 'slope of the tangent line').verdict, 'correct');
  assert.equal(grade(english, 'tangent').verdict, 'partial', 'one of three key terms');
  assert.equal(grade(english, 'banana').verdict, 'incorrect');
  assert.equal(grade(english, 'the TANGENT line slope').verdict, 'correct');
  assert.deepEqual(grade(q, '描述变化快慢的切线倾斜程度', { judged: 'correct' }), { verdict: 'correct', score: 1, gradedBy: 'model' });
  assert.equal(grade(q, 'x', { judged: 'partial' }).score, 0.5);
  assert.throws(() => grade(q, 'x', { judged: 'maybe' }), /judged/);
  assert.throws(() => grade(q, '  '), /empty/);
  assert.ok(SHORT_GRADING.correct > SHORT_GRADING.partial);
});

test('numbers count as key terms; normalisation is NFKC', () => {
  assert.ok(keyTerms('答案是 3.14').has('3.14'));
  assert.ok(keyTerms('x = 7').has('7'));
  assert.equal(normalizeAnswer('ＡＢＣ　１２３'), 'abc123');
  const q = normalizeQuestion({ kind: 'short', prompt: 'π 约等于？', answer: '3.14' });
  assert.equal(grade(q, '３．１４').verdict, 'correct');
  assert.equal(grade(q, '3.15').verdict, 'incorrect');
});

test('blank answers use only individual alternatives, and symbolic answers keep their operators', () => {
  const mark = (answer, text, kind = 'blank') => grade(normalizeQuestion({ kind, answer, prompt: 'p' }), text).verdict;
  for (const kind of ['blank', 'short']) {
    for (const [ref, given] of [
      ['x+y', 'x-y'], ['x−y', 'xy'], ['xy', 'x+y'], ['a<b', 'a>b'], ['C++', 'C#'], ['C', 'C++'],
      ['+', '−'], ['H⁺', 'H⁻'], ['sin(x)', 'sin(−x)'], ['A∩B', 'A∪B'], ['Fe²⁺', 'Fe²⁻'],
      ['x²', 'x₂'], ['a/b', 'ab'], ['%', '!'], ['1.0', '1%'], ['1/2', '12'],
    ]) assert.equal(mark(ref, given, kind), 'incorrect', kind + ': ' + ref + ' vs ' + given);
    assert.equal(mark('a+b', 'ａ ＋ ｂ。', kind), 'correct');
    assert.equal(mark('A−B', 'A - B', kind), 'correct');
    assert.equal(mark('H⁺', 'H^+', kind), 'correct');
  }
  for (const [ref, given] of [['巴黎', '不是巴黎'], ['正比', '不成正比'], ['光合作用', '有光合作用吗'],
    ['apple|苹果', 'apple苹果'], ['答案|正确答案', '答案 正确答案'], ['C++|Cpp', 'C#'], ['3|C++', 'C#']]) {
    assert.equal(mark(ref, given), 'incorrect');
  }
  assert.equal(mark('Paris|巴黎', '  ＰＡＲＩＳ。'), 'correct');
  assert.equal(mark('Paris|巴黎', '巴黎。'), 'correct');
  assert.equal(mark('3.00|三', '03'), 'correct');
  assert.equal(mark('3.00|三', '三'), 'correct');
  assert.throws(() => normalizeQuestion({ kind: 'blank', prompt: 'p', answer: ' |  | ' }), /answer/);
});

test('a negated short answer is never promoted to correct by keyword coverage alone', () => {
  for (const [answer, other] of [['加速度保持不变', '加速度不保持不变'], ['不满足连续条件', '满足连续条件'],
    ['The object is moving', 'The object is not moving'], ['Motion is not uniform', 'Motion is uniform']]) {
    const q = normalizeQuestion({ kind: 'short', prompt: 'p', answer });
    assert.notEqual(grade(q, other).verdict, 'correct');
    assert.equal(grade(q, answer).verdict, 'correct');
    assert.equal(grade(q, other, { judged: 'correct' }).gradedBy, 'model');
  }
});

test('wording can vary in short prose without losing numeric or operator disagreements', () => {
  const verdict = (answer, text) => grade(normalizeQuestion({ kind: 'short', prompt: 'p', answer }), text).verdict;
  assert.equal(verdict('A well-known law of motion', 'the well known law of motion'), 'correct');
  assert.equal(verdict('The force is F = ma', 'Force is F=ma.'), 'correct');
  assert.equal(verdict('当 x > 0 时，函数单调递增', '当x>0时函数单调递增。'), 'correct');
  assert.notEqual(verdict('当 x > 0 时，函数单调递增', '当x<0时函数单调递增。'), 'correct');
  assert.notEqual(verdict('The force is F = ma', 'The force is F = ba'), 'correct');
  assert.notEqual(verdict('能量换算的公式为 E=mc²', '能量换算的公式为 E=mc2'), 'correct');
  assert.notEqual(verdict('原式为 x₂+3y', '原式为 x2+3y'), 'correct');
  assert.equal(verdict('能量换算的公式为 E=mc²', '能量换算的公式为 E=mc^2'), 'correct');
  assert.equal(verdict('原式为 x₂+3y', '原式为 x_2+3y'), 'correct');
  assert.notEqual(verdict('地球自转一周约为 24 小时', '地球自转一周约为 25 小时'), 'correct');
  assert.notEqual(verdict('The rate is 50 percent annually', 'The rate is 5 percent annually'), 'correct');
  assert.equal(verdict('The rate is 50.0 percent annually', 'the rate is 50 percent annually'), 'correct');
  assert.notEqual(verdict('A reference to page 130', 'a reference to page 13'), 'correct');
  const paths = ['C:\\notes', 'D:\\notes', 'a.b', 'c.d'];
  assert.deepEqual(normalizeQuestion({ ...choice, options: paths }).options, paths);
});

test('single choice validates the whole answer and never saves an empty labelled option', t => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const [q] = store.saveQuestions({ questions: [choice] });
  const { id, writeTarget } = store.practiceQuestion({ id: q.id });
  for (const answer of ['B + Z', 'B 或 G', '排除 B', '不是B', 'B1', 'not B', 'B 与 B', 'A-B']) {
    assert.throws(() => store.answerQuestion({ id, writeTarget, answer }), { kind: 'invalid' }, answer);
    assert.throws(() => normalizeQuestion({ ...choice, answer }), /letter/);
  }
  for (const answer of ['Ｂ。', '答案：B', '选择B', '我选 B', '（b）', '选项 B', 'B、', 'Answer: B']) {
    assert.equal(grade(q, answer).verdict, 'correct', answer);
  }
  for (const kind of ['choice', 'multi']) {
    assert.throws(() => normalizeQuestion({ ...choice, kind, options: ['A. ', 'B. 4'] }), /empty/);
    assert.deepEqual(normalizeQuestion({ ...choice, kind, options: ['Ａ） 1', 'Ｂ． 2'] }).options, ['1', '2']);
  }
  assert.equal(store.listAttempts({ questionId: id }).length, 0);
  assert.equal(store.answerQuestion({ id, writeTarget, answer: 'Ｂ' }).verdict, 'correct');
});

test('again uses the upstream rounded day interval consistently for storage and the due time', () => {
  const next = scheduleSM2({}, 'again', T0);
  assert.equal(next.dueAt - T0, 604_800); // 0.007 days in DeepTutor's scheduler
  assert.equal(next.dueAt, T0 + next.intervalDays * DAY_MS);
  assert.equal(next.intervalDays, 0.007, 'keep the existing rounded interval for wire compatibility');
});

// The mistake-book rule

test('wrong answers go in due tomorrow, a wrong answer resets the streak, MASTERY right in a row on their review days take it out', () => {
  assert.deepEqual(REVIEW_DAYS, [1, 3, 7]);
  assert.equal(MASTERY, 3);
  const day = dayStart(T0, 0);
  const at = { now: T0, tzOffset: 0 };
  assert.deepEqual(nextMistake(null, 'correct', at), { action: 'none', streak: 0 });
  assert.deepEqual(nextMistake(null, 'incorrect', at), { action: 'add', streak: 0, dueAt: day + DAY_MS });
  assert.deepEqual(nextMistake(null, 'partial', at), { action: 'add', streak: 0, dueAt: day + DAY_MS }, 'partly right is not right');
  assert.deepEqual(nextMistake({ streak: 0, dueAt: T0 }, 'correct', at), { action: 'progress', streak: 1, dueAt: day + 3 * DAY_MS });
  assert.deepEqual(nextMistake({ streak: 1, dueAt: T0 - 5 }, 'correct', at), { action: 'progress', streak: 2, dueAt: day + 7 * DAY_MS });
  assert.deepEqual(nextMistake({ streak: 2, dueAt: T0 }, 'correct', at), { action: 'remove', streak: 3 });
  assert.deepEqual(nextMistake({ streak: 2, dueAt: T0 + 1 }, 'incorrect', at), { action: 'reset', streak: 0, dueAt: day + DAY_MS }, 'wrong counts any time');
  assert.deepEqual(nextMistake({ streak: 1, dueAt: T0 + 1 }, 'correct', at), { action: 'early', streak: 1, dueAt: T0 + 1 }, 'right too soon does not count');
  assert.deepEqual(nextMistake({ streak: 1, dueAt: T0 + 1 }, 'correct', { ...at, counts: true }).action, 'progress', 'an overruled grade counts');
  assert.deepEqual(nextMistake({ streak: 0, dueAt: null }, 'correct', at).action, 'progress', 'no review date: due');
  assert.deepEqual(nextMistake({ streak: 2, dueAt: T0 }, 'correct', { ...at, mastery: 4 }).streak, 3);
});

test('review days start at local midnight', () => {
  // 09:00 in China on the 27th: due at midnight starting the 28th, China time.
  assert.equal(nextMistake(null, 'incorrect', { now: T0, tzOffset: 480 }).dueAt, Date.UTC(2026, 10, 27, 16));
  // 17:00 on the 26th in California (UTC-8): due at midnight starting the 27th there.
  assert.equal(nextMistake(null, 'incorrect', { now: T0, tzOffset: -480 }).dueAt, Date.UTC(2026, 10, 27, 8));
  assert.equal(dayStart(Date.UTC(2026, 10, 27, 15, 59), 480), Date.UTC(2026, 10, 26, 16));
  assert.equal(dayStart(Date.UTC(2026, 10, 27, 16), 480), Date.UTC(2026, 10, 27, 16));
});

// The library

test('save, answer, the mistake book in and out on review days, attempts and topics', () => {
  let now = T0;
  const store = new LearningStore(':memory:', { now: () => now });
  const [c, s] = store.saveQuestions({ questions: [choice, short], sessionId: 'sess-1' });
  assert.equal(c.answer, 'B');
  assert.equal(c.sessionId, 'sess-1');
  assert.equal(s.kind, 'short');
  assert.equal(store.listQuestions()[0].answer, undefined, 'lists leave the answer out by default');
  assert.equal(store.listQuestions()[0].reviewAt, null);
  const day = dayStart(T0, 0);

  const wrong = store.answerQuestion({ id: c.id, answer: 'C', tzOffset: 0 });
  assert.deepEqual({ v: wrong.verdict, book: wrong.mistakeBook, streak: wrong.streak, due: wrong.dueAt }, { v: 'incorrect', book: 'added', streak: 0, due: day + DAY_MS });
  assert.equal(wrong.correctAnswer, 'B');
  assert.equal('early' in wrong, false);
  assert.deepEqual(store.listQuestions({ mistakes: true }).map((q) => [q.id, q.reviewAt]), [[c.id, day + DAY_MS]]);

  now += 60_000;
  const soon = store.answerQuestion({ id: c.id, answer: 'B' });
  assert.deepEqual({ book: soon.mistakeBook, streak: soon.streak, early: soon.early, due: soon.dueAt }, { book: 'in', streak: 0, early: true, due: day + DAY_MS }, 'the same day: does not count');

  now = day + DAY_MS + 3_600_000; // the review day
  const first = store.answerQuestion({ id: c.id, answer: 'B' });
  assert.deepEqual({ book: first.mistakeBook, streak: first.streak, due: first.dueAt, early: 'early' in first }, { book: 'in', streak: 1, due: day + 4 * DAY_MS, early: false });
  now += DAY_MS;
  const reset = store.answerQuestion({ id: c.id, answer: 'D' });
  assert.deepEqual({ streak: reset.streak, due: reset.dueAt }, { streak: 0, due: day + 3 * DAY_MS }, 'a wrong answer resets the run, due the next day');
  now = day + 3 * DAY_MS;
  assert.equal(store.answerQuestion({ id: c.id, answer: 'B' }).streak, 1);
  now += 3 * DAY_MS;
  assert.equal(store.answerQuestion({ id: c.id, answer: 'B' }).streak, 2);
  now += 6 * DAY_MS;
  assert.equal(store.answerQuestion({ id: c.id, answer: 'b' }).early, true, 'the 7-day review is not reached yet');
  now += DAY_MS;
  const out = store.answerQuestion({ id: c.id, answer: 'b' });
  assert.equal(out.mistakeBook, 'removed');
  assert.equal('dueAt' in out, false);
  assert.deepEqual(store.listQuestions({ mistakes: true }), []);
  assert.equal(store.answerQuestion({ id: c.id, answer: 'B' }).mistakeBook, 'not-in');

  assert.equal(store.listAttempts({ questionId: c.id }).length, 9);
  assert.deepEqual(store.listAttempts({ questionId: c.id })[0], { id: 9, answer: 'B', verdict: 'correct', score: 1, gradedBy: 'rule', createdAt: now });
  assert.deepEqual(store.getQuestion({ id: c.id }), { ...store.getQuestion({ id: c.id }), attempts: 9, lastVerdict: 'correct', inMistakes: false, reviewAt: null });

  store.answerQuestion({ id: s.id, answer: '面积' });
  assert.deepEqual(store.quizTopics(), [{ topic: '微积分', questions: 1, mistakes: 1 }, { topic: '算术', questions: 1, mistakes: 0 }]);
  assert.deepEqual(store.listQuestions({ topic: '微积分' }).map((q) => q.id), [s.id]);
  store.close();
});

test('review uses one clock sample and the widget sees all 520 dates while answers stay paged', () => {
  let now = T0;
  let tick = false;
  const store = new LearningStore(':memory:', { now: () => tick ? now++ : now });
  try {
    for (let i = 0; i < 26; i++) {
      const questions = Array.from({ length: 20 }, (_, j) => ({ ...choice, prompt: String(20 * i + j) }));
      for (const q of store.saveQuestions({ questions })) store.answerQuestion({ id: q.id, answer: 'A', tzOffset: 0 });
    }
    const at = store.reviewPlan().dueTimes[0];
    now = at - 1;
    tick = true;
    const before = store.reviewPlan({ limit: 100 });
    assert.equal(before.due, 0);
    assert.equal(before.questions.length, 0);
    tick = false;
    now = at;
    const plan = store.reviewPlan({ limit: 100 });
    assert.equal(plan.total, 520);
    assert.equal(plan.due, 520);
    assert.equal(plan.dueTimes.length, 520);
    assert.ok(plan.dueTimes.every(t => t === at));
    assert.equal(plan.questions.length, 100);
    assert.deepEqual(store.listQuestions({ mistakes: true, offset: 499, limit: 102 }).map(q => q.prompt),
      Array.from({ length: 21 }, (_, j) => String(20 - j)));
    for (const q of plan.questions) store.answerQuestion({ id: q.id, answer: 'B' });
    const more = store.reviewPlan({ limit: 100 });
    assert.equal(more.due, 420);
    assert.equal(more.questions[0].prompt, '100');
    assert.equal(more.dueTimes.filter(t => t <= at).length, 420);
  } finally { store.close(); }
});

test("today's review: what is due, how many, when the rest come due; the phone's zone is kept", () => {
  let now = T0;
  const store = new LearningStore(':memory:', { now: () => now });
  const [a, b, c] = store.saveQuestions({ questions: [choice, short, { ...choice, prompt: '1 + 1 = ?' }] });
  store.answerQuestion({ id: a.id, answer: 'A', tzOffset: 480 });
  assert.equal(store.tzOffset, 480, 'kept for the model, which sends no zone');
  store.answerQuestion({ id: b.id, answer: '面积' });
  const tomorrow = Date.UTC(2026, 10, 27, 16); // midnight starting the 28th, China time
  assert.deepEqual(store.reviewPlan(), { now, tzOffset: 480, due: 0, total: 2, dueTimes: [tomorrow, tomorrow], questions: [] });
  now = tomorrow + 1;
  store.answerQuestion({ id: c.id, answer: 'C' });
  const plan = store.reviewPlan({ tzOffset: 480 });
  assert.deepEqual({ due: plan.due, total: plan.total, ids: plan.questions.map((q) => q.id) }, { due: 2, total: 3, ids: [a.id, b.id] });
  assert.equal(plan.questions[0].answer, undefined, 'no answers before answering');
  assert.deepEqual(plan.dueTimes, [tomorrow, tomorrow, tomorrow + DAY_MS]);
  assert.deepEqual(store.listQuestions({ due: true }).map((q) => q.id), [a.id, b.id]);
  assert.throws(() => store.reviewPlan({ tzOffset: 1000 }), { kind: 'invalid' });
  assert.throws(() => store.reviewPlan({ tzOffset: 1.5 }), { kind: 'invalid' });
  store.close();
});

test('学习统计: answers per local day, days in a row, totals and topics', () => {
  let now = T0;
  const store = new LearningStore(':memory:', { now: () => now });
  const [a, b] = store.saveQuestions({ questions: [choice, short] });
  // Three days running, China time: the 25th, the 26th and the 27th.
  now = T0 - 2 * DAY_MS;
  store.answerQuestion({ id: a.id, answer: 'A', tzOffset: 480 });
  now = T0 - DAY_MS;
  store.answerQuestion({ id: a.id, answer: 'B' });
  now = T0;
  store.answerQuestion({ id: b.id, answer: '函数图像在该点切线的斜率' });
  store.answerQuestion({ id: a.id, answer: 'C' });
  const stats = store.learningStats({ tzOffset: 480, days: 7 });
  assert.equal(stats.days.length, 7);
  assert.deepEqual(stats.days.slice(-3).map((d) => [d.attempts, d.correct]), [[1, 0], [1, 1], [2, 1]]);
  assert.equal(stats.days.at(-1).day, Date.UTC(2026, 10, 26, 16), 'today starts at midnight China time');
  assert.equal(stats.streakDays, 3);
  assert.equal(stats.studiedToday, true);
  assert.deepEqual(
    { q: stats.totals.questions, n: stats.totals.attempts, ok: stats.totals.correct, book: stats.totals.mistakes, mastered: stats.totals.mastered },
    { q: 2, n: 4, ok: 2, book: 1, mastered: 0 },
  );
  assert.deepEqual(stats.topics, [
    { topic: '算术', questions: 1, attempts: 3, correct: 1, mistakes: 1 },
    { topic: '微积分', questions: 1, attempts: 1, correct: 1, mistakes: 0 },
  ]);
  // Nothing yet today does not break the run.
  now = T0 + DAY_MS;
  assert.deepEqual([store.learningStats().streakDays, store.learningStats().studiedToday], [3, false]);
  now = T0 + 2 * DAY_MS;
  assert.equal(store.learningStats().streakDays, 0);
  store.close();
});

test('the learner can overrule a grade; a batch with one bad question saves nothing', () => {
  const store = new LearningStore(':memory:');
  const [s] = store.saveQuestions({ questions: [short] });
  assert.equal(store.answerQuestion({ id: s.id, answer: '倾斜程度' }).mistakeBook, 'added');
  const overruled = store.answerQuestion({ id: s.id, answer: '倾斜程度', judged: 'correct', gradedBy: 'user' });
  assert.deepEqual({ v: overruled.verdict, by: overruled.gradedBy, book: overruled.mistakeBook }, { v: 'correct', by: 'user', book: 'in' });
  assert.throws(() => store.answerQuestion({ id: s.id, answer: 'x', gradedBy: 'model' }), { kind: 'invalid' });
  assert.throws(() => store.saveQuestions({ questions: [choice, { ...choice, answer: 'Z' }] }), /question 2/);
  assert.equal(store.listQuestions().length, 1);
  assert.throws(() => store.saveQuestions({ questions: [] }), { kind: 'invalid' });
  assert.throws(() => store.answerQuestion({ id: 999, answer: 'A' }), { kind: 'not-found' });
  assert.throws(() => store.answerQuestion({ id: s.id, answer: '' }), { kind: 'invalid' });
  assert.equal(store.listAttempts({ questionId: s.id }).length, 2, 'refused answers are not recorded');
  store.close();
});

test('deleting a question removes its attempts and its mistake-book row', () => {
  const store = new LearningStore(':memory:');
  const [c] = store.saveQuestions({ questions: [choice] });
  store.answerQuestion({ id: c.id, answer: 'A' });
  store.deleteQuestion({ id: c.id });
  assert.equal(store.db.prepare('SELECT count(*) n FROM quiz_attempts').get().n, 0);
  assert.equal(store.db.prepare('SELECT count(*) n FROM quiz_mistakes').get().n, 0);
  assert.throws(() => store.deleteQuestion({ id: c.id }), { kind: 'not-found' });
  store.close();
});

test('a schema 4 library opens at the latest schema with its data intact', () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-quiz-')), 'learning.db');
  const db = new DatabaseSync(file);
  for (const step of MIGRATIONS.slice(0, 4)) step(db, {});
  db.exec(`PRAGMA application_id = ${APPLICATION_ID}; PRAGMA user_version = 4`);
  db.prepare("INSERT INTO kb_documents(title, kind, chars, chunk_count, created_at, updated_at) VALUES ('kept', 'txt', 1, 0, 1, 1)").run();
  db.close();
  const store = new LearningStore(file);
  assert.ok(SCHEMA_VERSION >= 5);
  assert.equal(store.version, SCHEMA_VERSION);
  assert.equal(store.listDocuments()[0].title, 'kept');
  assert.deepEqual(store.listQuestions(), []);
  store.close();
});

test('schema 9: questions already in the mistake book are due at once, and exports carry review dates', () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-quiz-')), 'learning.db');
  const db = new DatabaseSync(file);
  for (const step of MIGRATIONS.slice(0, 8)) step(db, {});
  db.exec(`PRAGMA application_id = ${APPLICATION_ID}; PRAGMA user_version = 8`);
  db.prepare("INSERT INTO quiz_questions(id, kind, prompt, answer, created_at) VALUES (1, 'short', 'p', 'a', 5)").run();
  db.prepare('INSERT INTO quiz_mistakes(question_id, streak, added_at, updated_at) VALUES (1, 1, 5, 7)').run();
  db.close();
  const store = new LearningStore(file, { now: () => T0 });
  assert.ok(SCHEMA_VERSION >= 9);
  assert.deepEqual(store.listQuestions({ due: true }).map((q) => [q.id, q.mistakeStreak, q.reviewAt]), [[1, 1, 7]]);
  store.close();
});

// The plugin: routes and the tool

function plugin(storeOptions) {
  const routes = new Map();
  const tools = [];
  const handlers = new Map();
  const disposers = [];
  const ctx = {
    effect: (run) => { const d = run(); if (typeof d === 'function') disposers.push(d); },
    on: (name, handler) => handlers.set(name, handler),
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => routes.delete(route.path); } } },
    tools: { register: (tool, options) => { const entry = { tool, options }; tools.push(entry); return () => tools.splice(tools.indexOf(entry), 1); } },
  };
  new Learning(ctx, { file: path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-quiz-plugin-')), 'l.db'), embedder: null, storeOptions });
  const post = async (method, body) => {
    const response = await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, { method: 'POST', body: JSON.stringify(body ?? {}) }));
    return { status: response.status, body: await response.json() };
  };
  const preStep = (agent, turn, messages, { step = 1, signal = new AbortController().signal, accepted = messages } = {}) =>
    handlers.get('agent/pre-step')({ agent, turn, step, messages, signal }, async () => ({ kind: 'enter', messages: accepted }));
  const end = (agent, turn) => handlers.get('session/event')(agent.session, { type: 'turn/end', data: { turn } });
  return { tools, post, preStep, end, dispose: () => disposers.reverse().forEach((d) => d()) };
}

const agent = (id) => ({ session: { id, header: {} } });
const learner = (kind = 'user', fields = {}) => ({
  role: 'user', source: { kind, ...fields }, content: [{ type: 'text', text: 'Synthetic practice input' }],
});

test('the learning_quiz tool is offered only in learning sessions, saves and grades', async () => {
  const p = plugin();
  const { tool, options } = p.tools.find((entry) => entry.tool.name === TOOL);
  assert.equal(tool.name, TOOL);
  assert.equal(options.when({ agent: agent('plain') }), false);
  await p.post('sessions.setMode', { sessionId: 'quiz-1', mode: 'quiz' });
  assert.equal(options.when({ agent: agent('quiz-1') }), true);
  assert.equal(options.when({ agent: { session: { id: 'quiz-1', header: { origin: 'subagent' } } } }), false);

  const student = agent('quiz-1');
  await p.preStep(student, 1, [learner()]);
  const saved = await tool.execute({ action: 'save', questions: [choice] }, { agent: student });
  const id = saved.saved[0].id;
  assert.match(tool.output.render({ action: 'save' }, saved)[0].text, /do not reveal the answer/);
  const graded = await tool.execute({ action: 'grade', questionId: id, answer: '我选 A' }, { agent: student });
  assert.equal(graded.verdict, 'incorrect');
  assert.match(tool.output.render({ action: 'grade' }, graded)[0].text, /mistake book/);
  const listed = await tool.execute({ action: 'list', mistakes: true }, {});
  assert.deepEqual(listed.questions.map((q) => q.id), [id]);
  assert.equal('answer' in listed.questions[0], false, 'listing never shows the answer to the model');
  await assert.rejects(tool.execute({ action: 'grade', answer: 'A' }, {}), /questionId/);

  const book = await p.post('quiz.questions.list', { mistakes: true });
  assert.equal(book.body.result[0].sessionId, 'quiz-1');
  const redo = await p.post('quiz.answer', { id, answer: 'B' });
  assert.equal(redo.body.result.mistakeBook, 'in');
  assert.equal((await p.post('quiz.questions.get', { id })).body.result.answer, 'B');
  assert.equal((await p.post('quiz.answer', { id, answer: 'Z' })).status, 400);
  p.dispose();
  assert.equal(p.tools.length, 0, 'the tool goes away with the plugin');
});

// Every case the tool returns must cross DSH's Remote boundary: one undefined field (a short
// answer's `chosen`, the `streak` of a question not in the book) failed the whole call on
// the phone with "value is not lossless JSON" (only a wrong multiple-choice answer passed).
test('every learning_quiz result is lossless JSON', async () => {
  let clock = T0;
  const p = plugin({ now: () => clock });
  const { tool } = p.tools.find((entry) => entry.tool.name === TOOL);
  await p.post('sessions.setMode', { sessionId: 'quiz-json', mode: 'quiz' });
  const ctx = { agent: agent('quiz-json') };
  await p.preStep(ctx.agent, 1, [learner()]);
  const lossless = (value, what) => assert.ok(isRemoteJsonValue(value), `${what}: ${JSON.stringify(value)}`);
  const saved = await tool.execute({ action: 'save', questions: [choice, short, { kind: 'choice', prompt: '3 + 3 = ?', options: ['6', '7'], answer: 'A' }] }, ctx);
  lossless(saved, 'save');
  const [c, s, c2] = saved.saved.map((q) => q.id);
  lossless(await tool.execute({ action: 'grade', questionId: c2, answer: 'A' }, ctx), 'choice right, never in the book');
  lossless(await tool.execute({ action: 'grade', questionId: c, answer: 'A' }, ctx), 'choice wrong, into the book');
  const early = await tool.execute({ action: 'grade', questionId: c, answer: 'B' }, ctx);
  assert.equal(early.early, true);
  assert.match(tool.output.render({ action: 'grade' }, early)[0].text, /does not count/);
  lossless(early, 'choice right too soon, still in the book');
  lossless(await tool.execute({ action: 'list', due: true }, ctx), 'list what is due (nothing)');
  for (const days of [1, 3]) {
    clock += days * DAY_MS;
    lossless(await tool.execute({ action: 'grade', questionId: c, answer: 'B' }, ctx), 'choice right on its review day, still in the book');
  }
  assert.deepEqual((await tool.execute({ action: 'list', due: true }, ctx)).questions, []);
  clock += 7 * DAY_MS;
  assert.deepEqual((await tool.execute({ action: 'list', due: true }, ctx)).questions.map((q) => q.id), [c]);
  const out = await tool.execute({ action: 'grade', questionId: c, answer: 'B' }, ctx);
  assert.equal(out.mistakeBook, 'removed');
  assert.equal('streak' in out, false);
  lossless(out, 'choice right, out of the book');
  const shortRule = await tool.execute({ action: 'grade', questionId: s, answer: '切线的斜率' }, ctx);
  assert.equal('chosen' in shortRule, false);
  lossless(shortRule, 'short, graded by rule');
  lossless(await tool.execute({ action: 'grade', questionId: s, answer: '斜率', judged: 'correct' }, ctx), 'short, judged by the model');
  lossless(await tool.execute({ action: 'list' }, ctx), 'list');
  lossless(await tool.execute({ action: 'list', mistakes: true }, ctx), 'list the book');
  // The app's routes too: review and stats go to the phone as JSON.
  const review = await p.post('quiz.review', { tzOffset: 480 });
  assert.equal(review.status, 200);
  assert.equal(review.body.result.tzOffset, 480);
  const stats = await p.post('stats.get', { days: 3 });
  assert.equal(stats.body.result.days.length, 3);
  assert.equal((await p.post('stats.get', { tzOffset: 'x' })).status, 400);
  p.dispose();
});

test('the quiz skill tells the model to use the tool', () => {
  const text = fs.readFileSync(new URL('../skills/learning-quiz/SKILL.md', import.meta.url), 'utf8');
  assert.match(text, /learning_quiz/);
  assert.doesNotMatch(text, /not saved to a question bank/);
});

test('quiz practice HTTP routes carry a write target without changing old clients or list results', async () => {
  const p = plugin({ now: () => T0 });
  try {
    const make = async () => {
      const response = await p.post('quiz.questions.create', { questions: [choice] });
      assert.equal(response.status, 200);
      return response.body.result[0].id;
    };
    const id = await make();
    const read = async () => (await p.post('quiz.questions.get', { id, writeTarget: true, withAnswer: false })).body.result;
    const shown = await read();
    assert.equal(shown.answer, undefined);
    assert.match(shown.writeTarget, /^\d+:[a-f0-9]{32}$/);
    assert.equal((await p.post('quiz.questions.get', { id })).body.result.writeTarget, undefined);
    assert.equal((await p.post('quiz.questions.list')).body.result[0].writeTarget, undefined);
    assert.equal((await p.post('quiz.questions.delete', { id })).status, 200);
    assert.equal(await make(), id);
    const request = { id, answer: 'A', writeTarget: shown.writeTarget };
    assert.equal((await p.post('quiz.answer', request)).status, 409);
    assert.equal((await p.post('quiz.answer', { ...request, judged: 'correct', gradedBy: 'user' })).status, 409);
    assert.equal((await p.post('quiz.rate', { id, rating: 'good', writeTarget: shown.writeTarget })).status, 409);
    assert.deepEqual((await p.post('quiz.attempts', { questionId: id })).body.result, []);
    const attempted = { ...request, writeTarget: (await read()).writeTarget };
    const first = await p.post('quiz.answer', attempted);
    assert.equal(first.body.result.verdict, 'incorrect');
    assert.notEqual(first.body.result.writeTarget, attempted.writeTarget);
    assert.equal((await p.post('quiz.answer', attempted)).status, 409, 'lost successful response does not duplicate the write');
    const next = await p.post('quiz.rate', { id, rating: 'good', writeTarget: first.body.result.writeTarget });
    assert.equal(next.status, 200);
    assert.notEqual(next.body.result.writeTarget, first.body.result.writeTarget);
    assert.equal((await p.post('quiz.attempts', { questionId: id })).body.result.length, 1);
    const legacy = (await p.post('quiz.answer', { id, answer: 'B' })).body.result;
    assert.equal(legacy.verdict, 'correct');
    assert.equal(legacy.writeTarget, undefined);
  } finally {
    p.dispose();
  }
});

test('terse math answers keep signs, decimal points and operators when graded by rule', () => {
  for (const kind of ['blank', 'short']) {
    for (const [answer, wrong] of [['-3', '3'], ['3', '−3'], ['3.14', '314'], ['1/2', '12'], ['x²', 'x2'], ['2+3', '2-3'], ['4%', '4'], ['-0.25', '0.25']]) {
      const q = normalizeQuestion({ kind, prompt: 'p', answer });
      assert.equal(grade(q, wrong).verdict, 'incorrect', kind + ': ' + answer + ' vs ' + wrong);
    }
    for (const [answer, equivalent] of [['-3', '−３'], ['3.14', '３．１４'], ['x²', 'x ^ 2'], ['3.0', '03'], ['1/2', '1 ÷ 2']]) {
      const q = normalizeQuestion({ kind, prompt: 'p', answer });
      assert.equal(grade(q, equivalent).verdict, 'correct', kind + ': ' + answer + ' vs ' + equivalent);
    }
    const q = normalizeQuestion({ kind, prompt: 'p', answer: '1/2' });
    assert.equal(grade(q, '0.5', { judged: 'correct' }).gradedBy, 'model');
  }
  const prose = normalizeQuestion({ kind: 'short', prompt: 'p', answer: 'The second law of 1687' });
  assert.equal(grade(prose, '1687 second law').verdict, 'correct', 'preserve prose term scoring');
  const blank = normalizeQuestion({ kind: 'blank', prompt: 'p', answer: '-2|1/2' });
  assert.equal(grade(blank, '2').verdict, 'incorrect');
  assert.equal(grade(blank, '½').verdict, 'correct');
  assert.equal(grade(blank, '−2').verdict, 'correct');
});

test('numeric answers with units preserve the value, sign and case in the mistake book', t => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  for (const kind of ['blank', 'short']) {
    for (const [answer, wrong, equivalent] of [
      ['-1.2 °C', '12 °C', '−１．２０℃'],
      ['-3米', '3米', '-03.00 米'],
      ['1.20 kg', '120 kg', '1.2kg'],
      ['2 mA', '2 MA', '2.00 mA'],
      ['-2.50 m/s²', '2.5 m/s²', '-2.5 m/s^2'],
    ]) {
      const [{ id }] = store.saveQuestions({ questions: [{ kind, prompt: '填写测量值', answer }] });
      const { writeTarget } = store.practiceQuestion({ id });
      const result = store.answerQuestion({ id, answer: wrong, writeTarget });
      assert.equal(result.verdict, 'incorrect', answer + ' vs ' + wrong);
      assert.equal(store.getQuestion({ id }).inMistakes, true);
      assert.equal(store.answerQuestion({ id, answer: equivalent, writeTarget: result.writeTarget }).verdict, 'correct');
    }
  }
  const blank = normalizeQuestion({ kind: 'blank', prompt: 'p', answer: '-2 kg|负二千克' });
  assert.equal(grade(blank, '2 kg').verdict, 'incorrect');
  assert.equal(grade(blank, '负二千克').verdict, 'correct');
});

test('multi-select rejects extra invalid choices without consuming the practice target', t => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const input = { kind: 'multi', prompt: '选奇数', options: ['1', '2', '3'], answer: ['C', 'A'] };
  const [q] = store.saveQuestions({ questions: [input] });
  const { id, writeTarget } = store.practiceQuestion({ id: q.id });
  for (const answer of ['A,C,D', 'ACZ', 'A,C,Z', 'A,C,?', 'AC,1']) {
    assert.throws(() => store.answerQuestion({ id, answer, writeTarget }), { kind: 'invalid' });
    assert.throws(() => normalizeQuestion({ ...input, answer }), { kind: 'invalid' });
  }
  assert.equal(store.listAttempts({ questionId: id }).length, 0);
  for (const answer of ['CA', '选择AC', '选项 A、C', '答案：Ａ、Ｃ', '我选 A 和 C', '(a) + [c]', 'A and C']) {
    assert.equal(grade(q, answer).verdict, 'correct', answer);
  }
  assert.equal(store.answerQuestion({ id, answer: 'A,C', writeTarget }).verdict, 'correct');
});

test('SM-2 ratings schedule reviews but do not grant extra right answers toward graduation', (t) => {
  let now = T0;
  const store = new LearningStore(':memory:', { now: () => now });
  t.after(() => store.close());
  const [{ id }] = store.saveQuestions({ questions: [choice] });
  const answer = value => store.answerQuestion({ id, answer: value, tzOffset: 0 });
  const wrong = answer('C');
  now = wrong.dueAt;
  assert.equal(answer('B').streak, 1);
  const rated = store.rateQuestion({ id, rating: 'good' });
  assert.equal(rated.streak, 1);
  assert.equal(rated.reviewCount, 1);
  assert.equal(store.listQuestions({ mistakes: true })[0].mistakeStreak, 1);
  now = rated.dueAt;
  const second = answer('B');
  assert.equal(second.streak, 2);
  assert.equal(second.mistakeBook, 'in');
  const again = store.rateQuestion({ id, rating: 'easy' });
  assert.equal(again.reviewCount, 2);
  assert.equal(again.streak, 2);
  now = again.dueAt;
  assert.equal(answer('B').mistakeBook, 'removed');
  assert.equal(store.listQuestions({ mistakes: true }).length, 0);
});

test('the bank and due list target exactly the question seen, even after reuse of its ID and timestamp', async t => {
  const p = plugin({ now: () => T0 });
  t.after(p.dispose);
  const ok = async (method, data) => {
    const result = await p.post(method, data);
    assert.equal(result.status, 200, JSON.stringify(result.body));
    return result.body.result;
  };
  const target = q => ({ id: q.id, expectedRevision: q.writeTarget });
  const stale = async (request) => {
    for (const method of ['quiz.questions.getChecked', 'quiz.questions.deleteChecked']) {
      const result = await p.post(method, request);
      assert.deepEqual([result.status, result.body.error?.kind], [409, 'conflict']);
    }
  };
  const create = () => ok('quiz.questions.create', { questions: [{ ...choice, sourceRef: 'chapter 1' }] });
  const [first] = await create();
  const [row] = await ok('quiz.questions.page', { withAnswer: true });
  assert.ok(row.writeTarget);
  assert.equal(row.answer, undefined);
  assert.equal(row.sourceRef, undefined);
  assert.equal((await ok('quiz.questions.list'))[0].writeTarget, undefined);
  const opened = await ok('quiz.questions.getChecked', target(row));
  assert.equal(opened.answer, choice.answer);
  assert.equal(opened.writeTarget, row.writeTarget);
  await stale({ id: row.id });
  await ok('quiz.answer', { id: opened.id, answer: 'A', writeTarget: opened.writeTarget });
  await stale(target(row));
  const [updated] = await ok('quiz.questions.page', { mistakes: true });
  assert.notEqual(updated.writeTarget, row.writeTarget);
  await ok('quiz.questions.delete', { id: first.id });
  const [replacement] = await create();
  assert.equal(first.id, replacement.id);
  assert.equal(replacement.createdAt, first.createdAt);
  await ok('quiz.answer', { id: replacement.id, answer: 'A' });
  await stale(target(updated));
  const [latest] = await ok('quiz.questions.page');
  assert.equal(latest.attempts, 1);
  assert.notEqual(latest.writeTarget, updated.writeTarget);
  assert.equal((await ok('quiz.questions.deleteChecked', target(latest))).deleted, true);
  assert.deepEqual(await ok('quiz.questions.page'), []);
});

test('an unrelated review does not consume the remaining due targets, but a same-question write does', async t => {
  let now = T0;
  const p = plugin({ now: () => now });
  t.after(p.dispose);
  const ok = async (key, params) => {
    const result = await p.post(key, params);
    assert.equal(result.status, 200, key);
    return result.body.result;
  };
  const rows = await ok('quiz.questions.create', { questions: [choice, { ...choice, prompt: '3 + 1 = ?' }] });
  for (const q of rows) await ok('quiz.answer', { id: q.id, answer: 'A' });
  now += 2 * DAY_MS;
  const plan = await ok('quiz.reviewChecked', { limit: 100 });
  assert.equal(plan.due, 2);
  const [a, b] = plan.questions;
  assert.ok(a.writeTarget && b.writeTarget && a.writeTarget !== b.writeTarget);
  assert.equal(a.answer, undefined);
  const wrong = await p.post('quiz.questions.deleteChecked', { id: b.id, expectedRevision: a.writeTarget });
  assert.equal(wrong.status, 409);
  await ok('quiz.answer', { id: a.id, answer: 'B', writeTarget: a.writeTarget });
  assert.equal((await p.post('quiz.questions.getChecked', { id: a.id, expectedRevision: a.writeTarget })).status, 409);
  const remaining = await ok('quiz.questions.getChecked', { id: b.id, expectedRevision: b.writeTarget });
  assert.equal(remaining.writeTarget, b.writeTarget);
  assert.equal((await ok('quiz.review')).questions[0].writeTarget, undefined);
});

test('model practice cannot grade a reused id or a question not presented to this owner', async t => {
  const p = plugin({ now: () => T0 });
  t.after(p.dispose);
  const { tool } = p.tools.find(entry => entry.tool.name === TOOL);
  const students = new Map(['a', 'b', 'c'].map(id => [id, agent(id)]));
  const invoke = (sessionId, args) => tool.execute(args, { agent: students.get(sessionId) });
  for (const [sessionId, student] of students) {
    await p.post('sessions.setMode', { sessionId, mode: 'quiz' });
    await p.preStep(student, 1, [learner()]);
  }
  const save = answer => ({ action: 'save', questions: [{ ...choice, answer }] });
  const original = await invoke('a', save('A'));
  const id = original.saved[0].id;
  await p.post('quiz.questions.delete', { id });
  assert.equal((await invoke('b', save('B'))).saved[0].id, id);
  const grade = { action: 'grade', questionId: id, answer: 'A' };
  const rate = { action: 'rate', questionId: id, rating: 'good' };
  await invoke('a', { action: 'list' }); // A general listing must not silently rebind this pending answer.
  for (const session of ['a', 'c']) {
    await assert.rejects(invoke(session, grade), { kind: 'conflict' });
    await assert.rejects(invoke(session, rate), { kind: 'conflict' });
  }
  assert.equal((await p.post('quiz.questions.get', { id })).body.result.attempts, 0);
  assert.equal((await p.post('quiz.questions.get', { id })).body.result.inMistakes, false);
  // Shared bank re-practice still works after inspecting the exact current item.
  const shown = await invoke('a', { action: 'list', questionId: id });
  assert.equal(shown.questions[0].id, id);
  assert.ok(!('answer' in shown.questions[0]) && !('writeTarget' in shown.questions[0]));
  assert.equal((await invoke('a', { ...grade, answer: 'B' })).verdict, 'correct');
  await assert.rejects(invoke('b', grade), { kind: 'conflict' });
});

test('one learner input cannot rate the same quiz twice through different model call IDs', async t => {
  const p = plugin();
  t.after(p.dispose);
  const { tool } = p.tools.find(entry => entry.tool.name === TOOL);
  const sessionId = 'rating-retry';
  await p.post('sessions.setMode', { sessionId, mode: 'quiz' });
  const student = agent(sessionId);
  const signal = new AbortController().signal;
  await p.preStep(student, 1, [learner()], { signal });
  const invoke = (callId, args) => tool.execute(args, { agent: student, signal, callId });
  const items = (await invoke('create', { action: 'save', questions: [choice, short] })).saved;
  const rate = { action: 'rate', questionId: items[0].id, rating: 'good' };
  await assert.rejects(invoke('bad', { ...rate, rating: 'bad' }), /rating.*must be one of/);
  assert.equal((await invoke('first', rate)).intervalDays, 3);
  await p.preStep(student, 1, [], { step: 2, signal });
  await assert.rejects(invoke('repeated', { ...rate, rating: 'easy' }), { kind: 'conflict' });
  assert.equal((await invoke('different-question', { ...rate, questionId: items[1].id })).reviewCount, 1);
  await p.preStep(student, 2, [learner()], { signal });
  assert.equal((await invoke('next-review', rate)).reviewCount, 2);
});

test('model practice consumes each admitted call once and checks the live learning mode', async t => {
  const p = plugin();
  t.after(p.dispose);
  const { tool } = p.tools.find(entry => entry.tool.name === TOOL);
  const sessionId = 'practice';
  await p.post('sessions.setMode', { sessionId, mode: 'quiz' });
  const student = agent(sessionId);
  await p.preStep(student, 1, [learner()]);
  const invoke = (callId, args) => tool.execute(args, { agent: student, callId });
  const save = { action: 'save', questions: [choice] };
  const id = (await invoke('save-1', save)).saved[0].id;
  const grade = { action: 'grade', questionId: id, answer: 'A' };
  const rate = { action: 'rate', questionId: id, rating: 'good' };
  const result = await invoke('grade-1', grade);
  assert.equal(result.verdict, 'incorrect');
  assert.ok(!('writeTarget' in result));
  await assert.rejects(invoke('grade-1', grade), { kind: 'conflict' });
  await assert.rejects(invoke('save-1', save), { kind: 'conflict' });
  const recall = await invoke('rate-1', rate);
  assert.equal(recall.reviewCount, 1);
  assert.ok(!('writeTarget' in recall));
  await assert.rejects(invoke('rate-1', rate), { kind: 'conflict' });
  await p.post('sessions.setMode', { sessionId, mode: null });
  await assert.rejects(invoke('grade-2', grade), { kind: 'conflict' });
  await assert.rejects(invoke('rate-2', rate), { kind: 'conflict' });
  assert.equal((await p.post('quiz.questions.list')).body.result.length, 1);
  assert.equal((await p.post('quiz.questions.get', { id })).body.result.attempts, 1);
});

test('model quiz receipts follow the learning owner but cannot cross a library restore or authority change', async t => {
  const first = new LearningStore(':memory:');
  const second = new LearningStore(':memory:');
  t.after(() => { first.close(); second.close(); });
  let current = first, authorized = true, turn = 1;
  const tool = quizTool(() => current, {
    keyOf: id => id.startsWith('part-') ? 'bot:one' : 'room:other',
    allowed: () => authorized, canWrite: () => authorized, turnOf: () => turn,
  });
  const run = (session, args) => tool.execute(args, { agent: agent(session), callId: 'call_0' });
  const id = (await run('part-a', { action: 'save', questions: [choice] })).saved[0].id;
  const answer = { action: 'grade', answer: 'B', questionId: id };
  await assert.rejects(run('other', answer), { kind: 'conflict' });
  assert.equal((await run('part-b', answer)).verdict, 'correct');
  await assert.rejects(run('part-b', answer), { kind: 'conflict' });
  ++turn; // Some providers reuse their correlation ids in later turns.
  assert.equal((await run('part-b', answer)).verdict, 'correct');
  authorized = false;
  await assert.rejects(run('part-a', answer), { kind: 'conflict' });
  authorized = true;
  current = second;
  assert.equal(second.saveQuestions({ questions: [choice] })[0].id, id);
  await assert.rejects(run('part-a', answer), { kind: 'conflict' });
  assert.deepEqual(second.listAttempts({ questionId: id }), []);
});

test('actual quiz ingress blocks notice, schedule and discarded-message writes without blocking reads', async t => {
  const p = plugin({ now: () => T0 });
  t.after(p.dispose);
  const { tool } = p.tools.find(entry => entry.tool.name === TOOL);
  const student = agent('study');
  await p.post('sessions.setMode', { sessionId: 'study', mode: 'quiz' });
  let callId = 0;
  const call = (args, signal) => tool.execute(args, { agent: student, callId: String(++callId), signal });
  const save = { action: 'save', questions: [choice] };
  const signal = new AbortController().signal;
  await p.preStep(student, 1, [learner()], { signal });
  const id = (await call(save)).saved[0].id;
  const grade = { action: 'grade', questionId: id, answer: 'B' };
  const rate = { action: 'rate', questionId: id, rating: 'good' };
  await p.preStep(student, 1, [], { step: 2, signal });
  assert.equal((await call(grade)).verdict, 'correct', 'empty steps retain directly admitted learner input');
  for (const [input, accepted] of [
    [learner('tool-jobs'), true], [learner('schedule'), true],
    [learner(), false], [learner('user', { handoff: true }), true],
  ]) {
    await p.preStep(student, 1, [input], { step: 3, signal, accepted: accepted ? [input] : [] });
    for (const action of [save, grade, rate]) await assert.rejects(call(action), { kind: 'conflict' });
    assert.equal((await call({ action: 'list', questionId: id })).questions[0].id, id);
    assert.equal((await p.post('quiz.questions.get', { id })).body.result.attempts, 1);
    assert.equal((await p.post('quiz.questions.list')).body.result.length, 1);
  }
  await p.preStep(student, 2, [learner('schedule')], { signal });
  await assert.rejects(call(grade), { kind: 'conflict' });
  await p.preStep(student, 2, [learner(), learner('tool-jobs')], { step: 2, signal });
  assert.equal((await call(rate)).reviewCount, 1, 'the admitted learner can request rating after a real answer');
  assert.equal((await call(grade)).verdict, 'correct');
  p.end(student, 2);
  await assert.rejects(call(grade), { kind: 'conflict' });
  const cancelled = new AbortController();
  await p.preStep(student, 3, [learner()], { signal: cancelled.signal });
  cancelled.abort();
  await assert.rejects(call(grade), { kind: 'conflict' });
  await p.post('quiz.questions.delete', { id });
  assert.equal((await p.post('quiz.questions.create', { questions: [choice] })).body.result[0].id, id);
  // Background read access must not reconnect a stale target to a different question.
  await p.preStep(student, 4, [learner('tool-jobs')]);
  assert.equal((await call({ action: 'list', questionId: id })).questions[0].id, id);
  await p.preStep(student, 5, [learner()]);
  await assert.rejects(call(grade), { kind: 'conflict' });
  await call({ action: 'list', questionId: id });
  assert.equal((await call(grade)).verdict, 'correct');
});
