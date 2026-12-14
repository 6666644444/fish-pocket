import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { LearningStore, SCHEMA_VERSION } from '../plugins/learning/store.mjs';

const T0 = Date.UTC(2026, 11, 14);
const question = { kind: 'choice', prompt: '2 + 2 = ?', options: ['3', '4'], answer: 'B' };
const opts = { now: () => T0 };
const add = (db, q = question) => db.saveQuestions({ questions: [q] })[0];
const stale = { kind: 'conflict' };

test('practice writes reject a deleted and recreated question, even with identical content and time', () => {
  const db = new LearningStore(':memory:', opts);
  try {
    const original = add(db);
    const target = db.practiceQuestion({ id: original.id, withAnswer: false });
    assert.equal(target.answer, undefined);
    assert.equal(db.getQuestion({ id: original.id }).writeTarget, undefined);
    db.deleteQuestion({ id: original.id });
    const replacement = add(db);
    assert.deepEqual(replacement, original);
    const answer = { id: replacement.id, answer: 'A', writeTarget: target.writeTarget };
    assert.throws(() => db.answerQuestion(answer), stale);
    assert.throws(() => db.answerQuestion({ ...answer, judged: 'correct', gradedBy: 'user' }), stale);
    assert.throws(() => db.rateQuestion({ id: replacement.id, rating: 'good', writeTarget: target.writeTarget }), stale);
    assert.equal(db.listAttempts({ questionId: replacement.id }).length, 0);
    assert.equal(db.getQuestion({ id: replacement.id }).inMistakes, false);
    assert.equal(db.db.prepare('SELECT count(*) AS n FROM quiz_review_events').get().n, 0);
    const fresh = db.practiceQuestion({ id: replacement.id });
    assert.notEqual(fresh.writeTarget, target.writeTarget);
    const written = db.answerQuestion({ ...answer, writeTarget: fresh.writeTarget });
    assert.equal(written.verdict, 'incorrect');
    assert.notEqual(written.writeTarget, fresh.writeTarget);
    assert.equal(db.rateQuestion({ id: replacement.id, rating: 'good', writeTarget: written.writeTarget }).rating, 'good');
    assert.equal(db.answerQuestion({ id: replacement.id, answer: 'B' }).verdict, 'correct'); // old app/tool
  } finally { db.close(); }
});

test('practice target rolls back with the row, but is invalidated by another connection or reopen', () => {
  const dir = mkdtempSync(join(tmpdir(), 'firefly-quiz-target-'));
  const file = join(dir, 'learning.db');
  let db = new LearningStore(file, opts);
  try {
    const { id } = add(db);
    const target = db.practiceQuestion({ id }).writeTarget;
    assert.throws(() => db.transaction(() => {
      db.deleteQuestion({ id });
      throw new Error('abort transaction');
    }), /abort transaction/);
    assert.equal(db.practiceQuestion({ id }).writeTarget, target);
    assert.throws(() => db.answerQuestion({ id, writeTarget: null, answer: 'A' }), stale);
    const writer = new LearningStore(file, opts);
    try {
      writer.transaction(() => { writer.deleteQuestion({ id }); assert.equal(add(writer).id, id); });
    } finally { writer.close(); }
    assert.throws(() => db.answerQuestion({ id, writeTarget: target, answer: 'A' }), stale);
    const beforeReopen = db.practiceQuestion({ id }).writeTarget;
    db.close();
    db = new LearningStore(file, opts);
    assert.equal(db.version, SCHEMA_VERSION);
    assert.throws(() => db.answerQuestion({ id, writeTarget: beforeReopen, answer: 'A' }), stale);
    assert.equal(db.listAttempts({ questionId: id }).length, 0);
    assert.equal(db.answerQuestion({ id, writeTarget: db.practiceQuestion({ id }).writeTarget, answer: 'B' }).verdict, 'correct');
  } finally {
    db.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the same checked operation cannot be written twice, and rollback does not consume the target', () => {
  const db = new LearningStore(':memory:', opts);
  try {
    const { id } = add(db, { kind: 'short', prompt: '导数的几何意义？', answer: '切线斜率' });
    const target = db.practiceQuestion({ id }).writeTarget;
    const first = { id, answer: '不清楚', writeTarget: target };
    assert.throws(() => db.transaction(() => {
      db.answerQuestion(first);
      throw new Error('abort after write, before commit');
    }), /abort after write/);
    assert.equal(db.listAttempts({ questionId: id }).length, 0);
    assert.equal(db.practiceQuestion({ id }).writeTarget, target);
    const submitted = db.answerQuestion(first);
    assert.throws(() => db.answerQuestion(first), stale);
    assert.equal(db.listAttempts({ questionId: id }).length, 1);
    const correction = { ...first, writeTarget: submitted.writeTarget, gradedBy: 'user', judged: 'correct' };
    const corrected = db.answerQuestion(correction);
    assert.throws(() => db.answerQuestion(correction), stale);
    assert.equal(db.getQuestion({ id }).mistakeStreak, 1);
    const review = { id, rating: 'good', writeTarget: corrected.writeTarget };
    const rated = db.rateQuestion(review);
    assert.throws(() => db.rateQuestion(review), stale);
    assert.equal(db.db.prepare('SELECT count(*) AS n FROM quiz_review_events').get().n, 1);
    assert.equal(db.answerQuestion({ ...first, writeTarget: rated.writeTarget }).verdict, 'incorrect');
    assert.equal(db.listAttempts({ questionId: id }).length, 3);
  } finally { db.close(); }
});

test('a legacy answer changes the underlying practice and leaves old clients compatible', () => {
  const db = new LearningStore(':memory:', opts);
  try {
    const { id } = add(db);
    const shown = db.practiceQuestion({ id });
    const legacy = db.answerQuestion({ id, answer: 'A' });
    assert.equal(legacy.writeTarget, undefined);
    assert.throws(() => db.rateQuestion({ id, rating: 'good', writeTarget: shown.writeTarget }), stale);
    const fresh = db.practiceQuestion({ id });
    assert.notEqual(fresh.writeTarget, shown.writeTarget);
    assert.equal(db.rateQuestion({ id, rating: 'good', writeTarget: fresh.writeTarget }).rating, 'good');
  } finally { db.close(); }
});
