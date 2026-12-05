import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { call } from '../plugins/learning/index.mjs';
import { dumpLibrary, importLibrary } from '../plugins/learning/portable.mjs';
import { resolveResearchRuntime, updateResearchConfig } from '../plugins/learning/research-config.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';

test('PDF sections carry page ranges and the original survives staging, with a filtered search and portable citations', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-pdf-source-'));
  const store = new LearningStore(path.join(root, 'learning.db'));
  t.after(() => { store.close(); fs.rmSync(root, { recursive: true, force: true }); });
  const staged = path.join(root, 'pdf-imports');
  fs.mkdirSync(staged);
  const token = '00365b4a-8d44-4cc9-ae01-522d9df18a12';
  const original = Buffer.from('%PDF-1.4\nfixture bytes');
  fs.writeFileSync(path.join(staged, token + '.pdf'), original);
  const col = store.createCollection({ name: 'Exam scans' });
  const response = await call(() => store, 'kb.documents.import', {
    title: 'Scanned exam', kind: 'pdf', sourceName: 'exam.pdf', sourceToken: token, parser: 'docling', markdown: true, collectionId: col.id,
    sections: [{ pageStart: 2, text: '🧮 Arithmetic exercise.' }, { pageStart: 7, pageEnd: 9, text: '# Geometry\nA tangent to a circle.' }],
  });
  assert.equal(response.status, 200);
  const doc = (await response.json()).result;
  assert.equal(doc.hasPDF, true);
  fs.unlinkSync(path.join(staged, token + '.pdf'));
  const raw = await call(() => store, 'kb.documents.source', { id: doc.id });
  assert.deepEqual(Buffer.from(await raw.arrayBuffer()), original);
  const [hit] = store.searchKnowledge({ query: 'tangent', collectionId: col.id }).results;
  assert.deepEqual([hit.pageStart, hit.pageEnd], [7, 9]);
  assert.match(hit.label, /7–9/);
  assert.match(store.getChunk({ id: hit.chunkId }).text, /tangent/);
  assert.deepEqual(store.searchKnowledge({ query: 'tangent', collectionId: col.id + 1 }).results, []);
  const imported = new LearningStore(':memory:');
  t.after(() => imported.close());
  importLibrary(imported, dumpLibrary(store));
  assert.equal(imported.searchKnowledge({ query: 'tangent' }).results[0].pageStart, 7);
  store.deleteDocument({ id: doc.id });
  assert.equal((await call(() => store, 'kb.documents.source', { id: doc.id })).status, 404);
});

test('photo quiz sends image references, matches equivalent scalar answers, and records only gradable mistakes once', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const shared = { label: '1', prompt: '求数值。', given: '−25%', expected: '-1/4', reason: '未约分', verdict: 'incorrect', earned: 0, possible: 3, answerOnly: true };
  const reference = { attachmentId: 'sha256:fixture', mediaType: 'image/jpeg', bytes: 4, width: 20, height: 20 };
  const llm = {
    listProviders: () => [{ id: 'provider' }],
    listModels: async () => [{ id: 'vision', inputModalities: ['image'] }, { id: 'text', inputModalities: ['text'] }],
    resolveModelInfo: async () => ({ inputModalities: ['image'] }),
    async *stream({ messages }) {
      assert.deepEqual(messages[0].content.at(-1), { type: 'image', attachment: reference });
      const items = [shared, { ...shared, label: '2', given: '0.25', reason: '漏了负号', answerOnly: false, earned: 1 },
        { label: '3', verdict: 'unreadable', reason: '字迹不清' }];
      yield { type: 'text-delta', index: 0, text: JSON.stringify({ items }) };
      yield { type: 'finish', reason: { kind: 'stop' } };
    },
  };
  const services = { llm, attachments: { saveImage: async () => reference } };
  const context = { get: (name) => services[name] };
  const models = await call(() => store, 'quiz.photo.models', {}, undefined, context);
  assert.deepEqual((await models.json()).result.map(({ model }) => model), ['vision']);
  for (let i = 0; i < 2; i += 1) {
    const reply = await call(() => store, 'quiz.photo.grade', {
      photos: [Buffer.from([255, 216, 255, 217]).toString('base64')], provider: 'provider', model: 'vision',
    }, undefined, context);
    const payload = await reply.json();
    assert.equal(reply.status, 200, JSON.stringify(payload));
    assert.deepEqual(payload.result.items.map((item) => item.verdict), ['correct', 'partial', 'unreadable']);
    assert.equal(payload.result.items[0].earned, 3);
  }
  const saved = store.listQuestions({ mistakes: true });
  assert.equal(saved.length, 1);
  const attempts = store.listAttempts({ questionId: saved[0].id });
  assert.equal(attempts.length, 1);
  assert.equal(attempts[0].score, 1 / 3);
});

test('research uses ordered fallbacks during overload cooldown, fails back, and reports Retry-After when every route is busy', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  await updateResearchConfig(store, undefined, {
    modelMode: 'app-provider', appProvider: { provider: 'app', model: 'primary' },
    fallbackModels: [{ provider: 'app', model: 'backup' }, { provider: 'app', model: 'backup2' }],
  });
  let now = 500;
  let outage = true;
  let allBusy = false;
  const calls = [];
  const runtime = await resolveResearchRuntime({
    store, get: () => ({}), now: () => now,
    defaultCall: async (_llm, { model }) => {
      calls.push(model);
      if (allBusy || (model === 'primary' && outage)) {
        throw Object.assign(new Error('503: system_cpu_overloaded'), { status: 503, providerRetryAfterMs: 45_000 });
      }
      return model;
    },
  });
  assert.equal(await runtime.llmCall({}), 'backup');
  assert.equal(await runtime.llmCall({}), 'backup');
  assert.deepEqual(calls, ['primary', 'backup', 'backup']);
  outage = false;
  now += 45_001;
  assert.equal(await runtime.llmCall({}), 'primary');
  allBusy = true;
  await assert.rejects(runtime.llmCall({}), { status: 503, providerRetryAfterMs: 45_000 });
  assert.deepEqual(calls.slice(-3), ['primary', 'backup', 'backup2']);
  const count = calls.length;
  now += 1_000;
  await assert.rejects(runtime.llmCall({}), { status: 503, providerRetryAfterMs: 44_000 });
  assert.equal(calls.length, count);
});
