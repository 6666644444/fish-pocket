import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';

const cases = JSON.parse(fs.readFileSync(new URL('./fixtures/intelligent-layout-questions.json', import.meta.url), 'utf8'));
const categories = ['simple-text', 'comparison', 'trend', 'interactive', 'learning'];

test('representative intelligent-layout corpus contains 50 decision cases without forcing cards', () => {
  assert.equal(cases.length, 50);
  assert.equal(new Set(cases.map((item) => item.id)).size, 50);
  for (const category of categories) assert.equal(cases.filter((item) => item.category === category).length, 10, category);
  assert.ok(cases.every((item) => item.question.length >= 6 && item.expected));
  assert.ok(cases.filter((item) => item.expected === 'text').length > 0, 'simple questions retain a text-only outcome');
  assert.ok(cases.some((item) => item.expected === 'mixed'), 'learning cases can combine prose and a visual');
  assert.ok(cases.every((item) => item.requiresSecondCall === false), 'layout is a single-response decision');
});

test('the corpus is stable and safe to replay offline', () => {
  for (const item of cases) {
    assert.doesNotMatch(item.question, /<script|javascript:|data:text\/html/i, item.id);
    assert.ok(['text', 'table', 'chart', 'calculator', 'mixed'].includes(item.expected), item.id);
  }
});
