import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import {
  DEPTHS, checkCitations, citationOrder, numberCitations, parseJson, researchResult, runResearch, topicSimilarity,
} from '../plugins/learning/research.mjs';
import { APPLICATION_ID, LearningStore, MIGRATIONS, SCHEMA_VERSION } from '../plugins/learning/store.mjs';

// A deterministic stand-in for the model: it answers each kind of prompt the way a model would,
// from what the prompt contains. `verdict` and `gaps` can be changed per test.
function fakeModel({ verdict = 'corroborated', gapRounds = 1, abortAt, controller, onCall } = {}) {
  let calls = 0;
  let gapsAsked = 0;
  const llm = async ({ system, user }) => {
    calls += 1;
    onCall?.(calls, system);
    if (abortAt && calls === abortAt) {
      controller.abort();
      throw new Error('the engine stopped');
    }
    if (system.startsWith('You plan')) return '```json\n{"subtopics":[{"title":"History of the abacus","overview":"origins"},{"title":"How the abacus works","overview":"mechanics"}]}\n```';
    if (system.startsWith('You research')) {
      const cit = /\[(CIT-[\w-]+)\]/.exec(user)?.[1];
      if (!cit) return `{"action":"search","query":"${/Your sub-topic: ([^—]+)/.exec(system)[1].trim()}"}`;
      return JSON.stringify({ action: 'finish', summary: `The abacus is about 2,500 years old [${cit}]. Made up [CIT-nope].` });
    }
    if (system.startsWith('Summarise one tool result')) return 'A dense note about the result.';
    if (system.startsWith('From the research summaries')) {
      const cit = /\[(CIT-[\w-]+)\]/.exec(user)?.[1];
      return JSON.stringify({ claims: [{ claim: 'The abacus is about 2,500 years old', citations: [cit] }] });
    }
    if (system.startsWith('Judge one claim')) {
      const cits = [...user.matchAll(/\[(CIT-[\w-]+)\]/g)].map((m) => m[1]);
      return JSON.stringify({ status: verdict, note: 'checked', citations: cits.slice(0, 2) });
    }
    if (system.startsWith('Review a research run')) {
      gapsAsked += 1;
      return gapsAsked <= gapRounds ? '{"gaps":[{"title":"Abacus in modern schools","overview":"use today","why":"missing"}]}' : '{"gaps":[]}';
    }
    if (system.startsWith('Plan a research report')) {
      const ids = [...user.matchAll(/^(B\d+) /gm)].map((m) => m[1]);
      return JSON.stringify({ title: 'The abacus', sections: [{ title: 'Origins', intent: 'where it came from', blocks: ids.slice(0, 1) }] });
    }
    if (system.startsWith('Write section')) {
      const n = /section (\d+)/.exec(system)[1];
      const cits = [...user.matchAll(/\[(CIT-[\w-]+)\]/g)].map((m) => m[1]);
      return `## ${n}. Section\nFinding one [${cits[0]}]. Finding two [${cits[1] ?? cits[0]}]. Invented [CIT-ghost].`;
    }
    if (system.startsWith('Write the opening summary')) return '## Summary\nThe abacus is old.';
    if (system.startsWith('Summarise what the evidence')) return '{"summary":"Nothing conclusive."}';
    throw new Error(`unexpected prompt: ${system.slice(0, 60)}`);
  };
  return { llm, calls: () => calls };
}

function fakeTools() {
  const used = [];
  return {
    used,
    tools: {
      search: async (query) => {
        used.push(['search', query]);
        return { results: [1, 2].map((n) => ({ title: `${query} source ${n}`, url: `https://example.com/${encodeURIComponent(query)}/${n}`, snippet: `About ${query} (${n})` })) };
      },
      kb: async (query) => {
        used.push(['kb', query]);
        return { results: [{ label: '《Notes》第 1/1 段', excerpt: `My notes on ${query}`, documentTitle: 'Notes', chunkId: 7 }] };
      },
    },
  };
}

const newJob = (store, extra = {}) => store.createResearchJob({ topic: 'The history and use of the abacus', depth: 'quick', ...extra });

// Helpers

test('parseJson finds the first JSON value, fenced or not, with braces inside strings', () => {
  assert.deepEqual(parseJson('```json\n{"a":1}\n```'), { a: 1 });
  assert.deepEqual(parseJson('Sure! {"a":"x}y","b":[1,2]} trailing'), { a: 'x}y', b: [1, 2] });
  assert.deepEqual(parseJson('[1,{"x":2}]'), [1, { x: 2 }]);
  assert.equal(parseJson('no json here'), undefined);
  assert.equal(parseJson('{"broken":'), undefined);
  assert.equal(parseJson(undefined), undefined);
});

test('topic similarity catches near-duplicates in English and Chinese', () => {
  assert.ok(topicSimilarity('History of the abacus', 'The abacus: its history') >= 0.8);
  assert.ok(topicSimilarity('算盘的历史', '算盘历史') >= 0.8);
  assert.ok(topicSimilarity('History of the abacus', 'Modern calculators') < 0.5);
});

test('citations: unknown ids removed, numbered by first appearance, references listed', () => {
  const known = new Map([['CIT-a', { title: 'A', url: 'https://a' }], ['CIT-b', { title: 'B', label: '《B》第 1/2 段' }]]);
  const { text, unknown } = checkCitations('x [CIT-b] y [CIT-z] z [CIT-a]', new Set(known.keys()));
  assert.deepEqual(unknown, ['CIT-z']);
  assert.equal(text, 'x [CIT-b] y z [CIT-a]');
  assert.deepEqual(citationOrder(text), ['CIT-b', 'CIT-a']);
  const { body, references } = numberCitations('p [CIT-b] q [CIT-a] r [CIT-b]', known);
  assert.equal(body, 'p [1] q [2] r [1]');
  assert.deepEqual(references, ['1. B — 《B》第 1/2 段', '2. A — https://a']);
});

// A full run

test('a full run: plan, research with citations, claim check, gap round, cited report', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const model = fakeModel();
  const { tools, used } = fakeTools();
  const progress = [];
  const done = await runResearch(store, job.id, { llm: model.llm, tools, onProgress: (line) => progress.push(line) });
  assert.equal(done.status, 'done', done.error ?? '');
  const blocks = store.listResearchBlocks({ jobId: job.id });
  assert.deepEqual(blocks.map((b) => [b.origin, b.status]), [['plan', 'done'], ['plan', 'done'], ['gap', 'done']]);
  assert.ok(blocks.every((b) => !b.summary.includes('CIT-nope')), 'invented ids are removed from block summaries');
  assert.ok(used.some(([name]) => name === 'search'));
  assert.ok(used.some(([, q]) => q === 'The abacus is about 2,500 years old'), 'the claim was searched for independently');
  const claims = store.listClaims({ jobId: job.id });
  assert.equal(claims[0].status, 'corroborated');
  assert.ok(claims[0].citations.length >= 1);
  const report = done.report;
  assert.match(report, /^# The abacus/);
  assert.match(report, /## Summary/);
  assert.match(report, /## 1\. Section\nFinding one \[1\]\./);
  assert.doesNotMatch(report, /CIT-/, 'every marker became a number or was removed');
  assert.match(report, /## Claim checks\n\n- \*\*corroborated\*\*/);
  assert.match(report, /## References\n\n1\. .+ — https:\/\/example\.com\//);
  assert.ok(progress.includes('done'));
  assert.ok(done.callsUsed <= DEPTHS.quick.calls);
  assert.equal(store.listResearchSteps({ jobId: job.id }).filter((s) => s.kind === 'llm').length, done.callsUsed);
  // A finished job is not run again.
  const again = fakeModel();
  assert.equal((await runResearch(store, job.id, { llm: again.llm, tools })).status, 'done');
  assert.equal(again.calls(), 0);
  store.close();
});

test('stopped at any step, the run resumes from there: same report, nothing written twice', async () => {
  const reference = new LearningStore(':memory:');
  const refJob = newJob(reference);
  const refModel = fakeModel();
  const expected = (await runResearch(reference, refJob.id, { llm: refModel.llm, tools: fakeTools().tools })).report;
  const total = refModel.calls();
  const refCitations = reference.listCitations({ jobId: refJob.id }).length;
  reference.close();
  assert.ok(total > 10);
  for (let stopAt = 1; stopAt <= total; stopAt += 1) {
    const store = new LearningStore(':memory:');
    const job = newJob(store);
    const controller = new AbortController();
    const first = fakeModel({ abortAt: stopAt, controller });
    const paused = await runResearch(store, job.id, { llm: first.llm, tools: fakeTools().tools, signal: controller.signal });
    assert.equal(paused.status, 'paused', `stop at ${stopAt}`);
    // Resume twice: the first finishes, the second finds nothing to do.
    const second = fakeModel();
    const done = await runResearch(store, job.id, { llm: second.llm, tools: fakeTools().tools });
    assert.equal(done.status, 'done', `stop at ${stopAt}: ${done.error ?? ''}`);
    assert.equal(done.report, expected, `stop at ${stopAt}: the same report`);
    assert.equal(first.calls() - 1 + second.calls(), total, `stop at ${stopAt}: no model call repeated`);
    assert.equal(store.listCitations({ jobId: job.id }).length, refCitations, `stop at ${stopAt}: no duplicate citations`);
    const third = fakeModel();
    await runResearch(store, job.id, { llm: third.llm, tools: fakeTools().tools });
    assert.equal(third.calls(), 0);
    store.close();
  }
});

test('cancel: the job ends cancelled after the current step and keeps what it finished', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const model = fakeModel({ onCall: (n) => { if (n === 4) store.cancelResearch({ id: job.id }); } });
  const result = await runResearch(store, job.id, { llm: model.llm, tools: fakeTools().tools });
  assert.equal(result.status, 'cancelled');
  assert.equal(result.report, null);
  assert.ok(store.listResearchSteps({ jobId: job.id }).length >= 4);
  assert.equal(model.calls(), 4, 'no model call after the cancel');
  assert.equal((await runResearch(store, job.id, { llm: fakeModel().llm, tools: fakeTools().tools })).status, 'cancelled');
  // A job that is not running is cancelled at once.
  const idle = newJob(store);
  assert.equal(store.cancelResearch({ id: idle.id }).status, 'cancelled');
  store.close();
});

test('cancelling during the final model reply does not publish a completed report', async () => {
  const store = new LearningStore(':memory:');
  try {
    const job = newJob(store);
    const model = fakeModel({ onCall: (_n, system) => {
      if (system.startsWith('Write the opening summary')) store.cancelResearch({ id: job.id });
    } });
    const result = await runResearch(store, job.id, { llm: model.llm, tools: fakeTools().tools });
    assert.equal(result.status, 'cancelled');
    assert.equal(Boolean(result.report), false);
    assert.ok(store.getResearchStep({ jobId: job.id, key: 'report:section:1' }));
  } finally {
    store.close();
  }
});

test('restart honors a persisted cancellation while pausing other interrupted jobs', () => {
  const store = new LearningStore(':memory:');
  try {
    const cancelled = newJob(store);
    const interrupted = newJob(store);
    for (const job of [cancelled, interrupted]) store.setResearchStatus({ id: job.id, status: 'running' });
    store.cancelResearch({ id: cancelled.id });
    assert.deepEqual(store.pauseInterruptedResearch(), { paused: 1 });
    assert.equal(store.getResearchJob({ id: cancelled.id }).status, 'cancelled');
    assert.equal(store.getResearchJob({ id: interrupted.id }).status, 'paused');
  } finally {
    store.close();
  }
});

test('a search interrupted by engine shutdown is retried on resume', async () => {
  const store = new LearningStore(':memory:');
  try {
    const job = newJob(store);
    const controller = new AbortController();
    const model = fakeModel();
    const interrupted = await runResearch(store, job.id, {
      llm: model.llm, signal: controller.signal, tools: { search: async () => {
        controller.abort();
        throw new Error('search interrupted');
      } },
    });
    assert.equal(interrupted.status, 'paused');
    assert.equal(store.getResearchStep({ jobId: job.id, key: 'block:1:turn:1:search' }), null);
    const recovery = fakeTools();
    const done = await runResearch(store, job.id, { llm: model.llm, tools: recovery.tools });
    assert.equal(done.status, 'done', done.error ?? '');
    assert.ok(recovery.used.some(([, query]) => query === 'History of the abacus'));
  } finally {
    store.close();
  }
});

test('a conflicting claim opens a new sub-topic to resolve it', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const done = await runResearch(store, job.id, { llm: fakeModel({ verdict: 'conflicting', gapRounds: 0 }).llm, tools: fakeTools().tools });
  assert.equal(done.status, 'done');
  const verify = store.listResearchBlocks({ jobId: job.id }).filter((b) => b.origin === 'verify');
  assert.equal(verify.length, 1);
  assert.match(verify[0].title, /^Conflicting evidence: /);
  assert.equal(verify[0].status, 'done');
  assert.match(done.report, /\*\*conflicting\*\*/);
});

test('search results are their own notes: no model call per result', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  let noteCalls = 0;
  const model = fakeModel({ onCall: (_n, system) => { if (system.startsWith('Summarise one tool result')) noteCalls += 1; } });
  const done = await runResearch(store, job.id, { llm: model.llm, tools: fakeTools().tools });
  assert.equal(done.status, 'done', done.error ?? '');
  assert.equal(noteCalls, 0);
  const cits = store.listCitations({ jobId: job.id });
  assert.ok(cits.some((c) => c.note) && cits.every((c) => !c.note?.startsWith('A dense note')), 'the excerpt is the note');
  store.close();
});

test('a page that cannot be read costs no model call, is not cited, and the report says how many', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const base = fakeModel();
  let asked = 0;
  let noteCalls = 0;
  const llm = async (prompt) => {
    if (prompt.system.startsWith('Summarise one tool result')) noteCalls += 1;
    if (prompt.system.startsWith('You research') && asked < 2) {
      asked += 1;
      return JSON.stringify({ action: 'fetch', url: `https://blocked.example/${asked}` });
    }
    return base.llm(prompt);
  };
  const { tools } = fakeTools();
  tools.fetch = async (url) => (url.endsWith('/1') ? { url, title: url, text: '请登录' } : { error: 'unsupported charset "gbk"' });
  const done = await runResearch(store, job.id, { llm, tools });
  assert.equal(done.status, 'done', done.error ?? '');
  assert.equal(noteCalls, 0);
  assert.ok(store.listCitations({ jobId: job.id }).every((c) => !c.url?.startsWith('https://blocked.example/')));
  assert.match(done.report, /2 web pages could not be read/);
  store.close();
});

test('the model-call budget stops expansion, and the report is still written and says so', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const saved = DEPTHS.quick.calls;
  DEPTHS.quick.calls = 6;
  try {
    const done = await runResearch(store, job.id, { llm: fakeModel().llm, tools: fakeTools().tools });
    assert.equal(done.status, 'done', done.error ?? '');
    assert.match(done.report, /model-call budget/);
    const researchCalls = store.listResearchSteps({ jobId: job.id }).filter((s) => s.kind === 'llm' && !s.key.startsWith('report:')).length;
    assert.ok(researchCalls <= 6, `${researchCalls} research calls`);
  } finally {
    DEPTHS.quick.calls = saved;
  }
});

test('parallel research blocks cannot both consume the last model-call slot', async () => {
  const store = new LearningStore(':memory:');
  const saved = DEPTHS.quick.calls;
  DEPTHS.quick.calls = 2; // One for planning, one left for the parallel blocks.
  try {
    const job = newJob(store);
    const model = fakeModel();
    let blockCalls = 0;
    const done = await runResearch(store, job.id, {
      llm: async (prompt) => {
        if (prompt.system.startsWith('You research')) {
          blockCalls++;
          await new Promise(setImmediate);
        }
        return model.llm(prompt);
      },
      tools: fakeTools().tools,
      concurrency: 2,
    });
    assert.equal(blockCalls, 1);
    assert.equal(done.status, 'done', done.error ?? '');
    assert.match(done.report, /model-call budget/);

    const failing = newJob(store);
    let failedCalls = 0;
    const paused = await runResearch(store, failing.id, {
      llm: async (prompt) => {
        if (prompt.system.startsWith('You research')) {
          failedCalls++;
          await new Promise(setImmediate);
          throw Object.assign(new Error('provider at capacity'), { status: 503 });
        }
        return model.llm(prompt);
      },
      tools: fakeTools().tools,
      concurrency: 2,
      maxRetries: 0,
    });
    assert.equal(failedCalls, 1);
    assert.equal(paused.status, 'paused');
    assert.match(paused.error, /provider at capacity/);
  } finally {
    DEPTHS.quick.calls = saved;
    store.close();
  }
});

test('a library-only research miss never becomes a completed uncited report', async () => {
  const store = new LearningStore(':memory:');
  try {
    const job = newJob(store, { sources: ['kb'] });
    const prompts = [];
    const result = await runResearch(store, job.id, {
      llm: fakeModel({ gapRounds: 0, onCall: (_, system) => prompts.push(system) }).llm,
      tools: { kb: async () => ({ results: [] }), python: async () => ({ output: '42' }) },
    });
    assert.equal(result.status, 'failed');
    assert.match(result.error, /知识库|knowledge base/i);
    assert.ok(!prompts.some(s => s.startsWith('Plan a research report')));
  } finally { store.close(); }
});

test('knowledge-base only: citations carry the document position; no sources at all fails clearly', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store, { sources: ['kb'] });
  const { tools } = fakeTools();
  const done = await runResearch(store, job.id, { llm: fakeModel({ gapRounds: 0 }).llm, tools: { kb: tools.kb } });
  assert.equal(done.status, 'done', done.error ?? '');
  const cit = store.listCitations({ jobId: job.id })[0];
  assert.deepEqual({ tool: cit.tool, label: cit.label, chunkId: cit.chunkId }, { tool: 'kb', label: '《Notes》第 1/1 段', chunkId: 7 });
  assert.match(done.report, /《Notes》第 1\/1 段/);
  const none = newJob(store);
  const failed = await runResearch(store, none.id, { llm: fakeModel().llm, tools: {} });
  assert.equal(failed.status, 'failed');
  assert.match(failed.error, /no research source/);
});

test('retrying a section after a 503 honors the provider delay and never checkpoints the failed attempt', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const model = fakeModel();
  const delays = [];
  let sectionAttempts = 0;
  const done = await runResearch(store, job.id, {
    tools: fakeTools().tools,
    sleep: async (ms) => { delays.push(ms); },
    llm: async (prompt) => {
      if (prompt.system.startsWith('Write section') && ++sectionAttempts === 1) {
        throw Object.assign(new Error('503: {"code":"system_cpu_overloaded"}'), { providerRetryAfterMs: 16_000 });
      }
      return model.llm(prompt);
    },
  });
  assert.deepEqual(delays, [16_000]);
  assert.equal(done.status, 'done', done.error);
  assert.equal(done.callsUsed, model.calls());
  assert.match(done.report, /Finding one \[1\]/);
  store.close();
});

test('the report uses a custom limit and remembers the lower limit accepted by the route', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const base = fakeModel();
  const requests = [];
  const done = await runResearch(store, job.id, {
    reportTokenLimit: 98_765,
    tools: fakeTools().tools,
    llm: async (prompt, { stepKey }) => {
      requests.push([stepKey, prompt.maxTokens]);
      if (prompt.maxTokens > 70_000) {
        throw Object.assign(new Error('HTTP 400: max_tokens exceeds the model limit'), { status: 400 });
      }
      return base.llm(prompt);
    },
  });
  assert.equal(done.status, 'done', done.error);
  assert.deepEqual(requests.filter(([key]) => key === 'report:outline').map(([, limit]) => limit), [98_765, 70_000]);
  assert.ok(requests.filter(([key]) => key.startsWith('report:section:')).every(([, limit]) => limit === 70_000));
  assert.ok(requests.filter(([key]) => key.startsWith('block:')).every(([, limit]) => limit < 16_384));
  store.close();
});

test('Flash retries a reasoning-only report section with more tokens and keeps its completed steps', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  store.setResearchTarget({ id: job.id, target: { provider: 'deepseek', model: 'deepseek-v4.1-flash' } });
  const base = fakeModel();
  const { tools, used } = fakeTools();
  const limits = [];
  const paused = await runResearch(store, job.id, {
    llm: async (prompt, { stepKey }) => {
      if (stepKey === 'report:section:2') {
        limits.push(prompt.maxTokens);
        throw Object.assign(new Error('model reached its output token limit'), { code: 'OUTPUT_LIMIT' });
      }
      return base.llm(prompt);
    },
    tools,
  });
  assert.deepEqual(limits, [16_384, 32_768]);
  assert.equal(paused.status, 'paused');
  assert.equal(paused.phase, 'model-incomplete');
  assert.ok(paused.citations > 0);
  const draft = researchResult(store, job.id).partialReport;
  assert.match(draft, /## 1\. Section/);
  assert.match(draft, /How the abacus works/);
  assert.match(draft, /https:\/\/example\.com\//);
  const searches = used.length;
  const retried = [];
  const done = await runResearch(store, job.id, {
    tools,
    llm: async (prompt, { stepKey }) => { retried.push(stepKey); return base.llm(prompt); },
  });
  assert.equal(done.status, 'done', done.error);
  assert.equal(retried[0], 'report:section:2');
  assert.equal(used.length, searches);
  assert.equal(done.citations, paused.citations);
  store.close();
});

test('completed report sections are delivered if the opening summary cannot be generated', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const base = fakeModel();
  const final = await runResearch(store, job.id, {
    llm: async (prompt, { stepKey }) => {
      if (stepKey === 'report:summary') {
        throw Object.assign(new Error('the model returned no text'), { code: 'EMPTY_RESPONSE' });
      }
      return base.llm(prompt);
    },
    tools: fakeTools().tools,
  });
  assert.equal(final.status, 'done', final.error);
  assert.match(final.report, /The opening summary could not be generated/);
  assert.match(final.report, /## 1\. Section/);
  assert.match(final.report, /## References/);
  store.close();
});

test('a relay with no available account pauses promptly and distinguishes rate limiting', async () => {
  const store = new LearningStore(':memory:');
  for (const [status, message, phase, retryAfter] of [
    [503, "no usable account for realm 'intl'", 'provider-no-account', 0],
    [429, 'gift_api_limited', 'provider-rate-limited', 180_000],
  ]) {
    const job = newJob(store);
    const result = await runResearch(store, job.id, {
      llm: async () => { throw Object.assign(new Error(message), { status, providerRetryAfterMs: retryAfter }); },
      tools: fakeTools().tools,
      sleep: () => { assert.fail('should pause without waiting'); },
    });
    assert.equal(result.status, 'paused');
    assert.equal(result.phase, phase);
  }
  store.close();
});

test('an old zero-cost research entry does not make the report display free usage', () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  store.recordResearchUsage({ jobId: job.id, model: 'unpriced', outputTokens: 300, estimatedCostCny: 0 });
  store.recordResearchUsage({ jobId: job.id, model: 'priced', outputTokens: 100, estimatedCostCny: 0.01 });
  store.finishResearch({ id: job.id, status: 'done',
    report: '# Report\n\n> 本次研究（2 次调用）：输入 0 token / 输出 400 token / 约 ¥0.0100 元（估算）' });
  const result = researchResult(store, job.id);
  assert.equal(result.usage.estimatedCostCny, null);
  assert.equal(result.usage.outputTokens, 400);
  assert.match(result.report, /费用无法估算$/);
  store.close();
});

test('persistent overload pauses with cited findings and resumes from the same step', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const model = fakeModel();
  const { tools, used } = fakeTools();
  const delays = [];
  let attempts = 0;
  const paused = await runResearch(store, job.id, {
    tools, sleep: async (ms) => { delays.push(ms); },
    llm: async (prompt) => {
      if (prompt.system.startsWith('From the research summaries')) {
        attempts++;
        throw Object.assign(new Error('service overloaded'), { status: 503 });
      }
      return model.llm(prompt);
    },
  });
  assert.equal(attempts, 4);
  assert.equal(delays.length, 3);
  assert.equal(paused.status, 'paused');
  assert.equal(paused.phase, 'provider-busy');
  assert.match(researchResult(store, job.id).partialReport, /1\. .+ — https:\/\/example\.com/);
  const previousSearches = used.slice();
  const previousCitations = store.listCitations({ jobId: job.id });
  const done = await runResearch(store, job.id, { llm: model.llm, tools });
  assert.equal(done.status, 'done', done.error);
  assert.equal(done.error, null);
  assert.deepEqual(store.listCitations({ jobId: job.id }).slice(0, previousCitations.length), previousCitations);
  for (const [, query] of previousSearches) assert.ok(!used.slice(previousSearches.length).some(([, q]) => query === q));
  assert.equal(done.callsUsed, model.calls());
  store.close();
});

test('cancelling during overload backoff stops without a second request', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  let attempts = 0;
  const cancelled = await runResearch(store, job.id, {
    llm: async () => { attempts++; throw Object.assign(new Error('model unavailable'), { code: 'SERVER' }); },
    tools: fakeTools().tools, sleep: async () => { store.cancelResearch({ id: job.id }); },
  });
  assert.equal(attempts, 1);
  assert.equal(cancelled.status, 'cancelled');
  store.close();
});

test('a model that fails outright leaves the job failed with the reason', async () => {
  const store = new LearningStore(':memory:');
  const job = newJob(store);
  const failed = await runResearch(store, job.id, { llm: async () => { throw new Error('401 bad key'); }, tools: fakeTools().tools });
  assert.equal(failed.status, 'failed');
  assert.match(failed.error, /401 bad key/);
});

test('jobs: validation, listing, interrupted jobs pause at start, delete removes everything', () => {
  const store = new LearningStore(':memory:');
  assert.throws(() => store.createResearchJob({ topic: ' ' }), { kind: 'invalid' });
  assert.throws(() => store.createResearchJob({ topic: 'x', depth: 'huge' }), { kind: 'invalid' });
  assert.throws(() => store.createResearchJob({ topic: 'x', sources: ['web', 'tv'] }), { kind: 'invalid' });
  const a = store.createResearchJob({ topic: 'a', sessionId: 's1' });
  store.setResearchStatus({ id: a.id, status: 'running', phase: 'researching', progress: '1/2' });
  assert.deepEqual(store.pauseInterruptedResearch(), { paused: 1 });
  assert.equal(store.getResearchJob({ id: a.id }).status, 'paused');
  assert.equal(store.listResearchJobs()[0].sessionId, 's1');
  store.addResearchBlocks({ jobId: a.id, origin: 'plan', blocks: [{ title: 't' }] });
  store.putResearchStep({ jobId: a.id, key: 'k', kind: 'llm', output: 'x' });
  store.deleteResearchJob({ id: a.id });
  for (const table of ['research_blocks', 'research_steps', 'research_citations', 'research_claims']) {
    assert.equal(store.db.prepare(`SELECT count(*) n FROM ${table}`).get().n, 0, table);
  }
  store.close();
});

test('a schema 5 library opens at schema 6 with its data intact', () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-research-')), 'learning.db');
  const db = new DatabaseSync(file);
  for (const step of MIGRATIONS.slice(0, 5)) step(db, {});
  db.exec(`PRAGMA application_id = ${APPLICATION_ID}; PRAGMA user_version = 5`);
  db.prepare("INSERT INTO quiz_questions(kind, prompt, answer, created_at) VALUES ('short', 'kept?', 'yes', 1)").run();
  db.close();
  const store = new LearningStore(file);
  assert.ok(SCHEMA_VERSION >= 6);
  assert.equal(store.version, SCHEMA_VERSION);
  assert.equal(store.listQuestions()[0].prompt, 'kept?');
  assert.deepEqual(store.listResearchJobs(), []);
  store.close();
});
