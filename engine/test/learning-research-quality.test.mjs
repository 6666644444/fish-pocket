import assert from 'node:assert/strict';
import test from 'node:test';
import { LearningStore } from '../plugins/learning/store.mjs';
import { runResearch, researchResult } from '../plugins/learning/research.mjs';
import { updateResearchConfig, resolveResearchRuntime, filterRelevantSources } from '../plugins/learning/research-config.mjs';

test('rank a larger single response before truncation; year, URL and substring alone are insufficient', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const credentials = { resolve: async () => undefined };
  const query = '某省学考 2026 题型分值';
  const hits = ['2026 电影奖', '2026 论坛年会', '机箱维修', '电脑桌面', '书店开张', '某省学考 2026 题型分值参考']
    .map((title, i) => ({ title, url: 'https://example.org/' + i, snippet: title }));
  hits.push({ ...hits[5], url: hits[5].url + '?utm_source=demo#top' });
  const calls = [];
  const web = { search: async ({ maxResults }) => { calls.push(maxResults); return { sources: hits.slice(0, maxResults) }; } };
  for (const searchMode of ['app-web', 'auto']) {
    await updateResearchConfig(store, credentials, { searchMode });
    const rt = await resolveResearchRuntime({ store, credentials, signal: new AbortController().signal,
      job: { target: { provider: 'test', model: 'test' } }, get: key => ({ llm: {}, web })[key],
      fetchImpl: async () => { throw Error('no network'); } });
    assert.deepEqual((await rt.search(query)).results.map(r => r.title), [hits[5].title]);
  }
  assert.deepEqual(calls, [10, 10]);
  assert.deepEqual(filterRelevantSources('AI 2026', [{ title: 'Paid 2026', url: 'https://example.org/AI' }]), []);
  assert.equal(filterRelevantSources('2026', [hits[0]]).length, 1);
  assert.equal(filterRelevantSources('维生素 B12', [{ title: 'Vitamin B12' }]).length, 1);
});

async function fixture(t, { duplicate = false, invalid = false, mode = 'report', stop = false } = {}) {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: '某省统考分值与报名', depth: 'quick', sources: ['web'], mode });
  const prompts = [];
  const controller = new AbortController();
  let b2;
  const llm = async ({ system, user }) => {
    if (system.startsWith('You plan')) return '{"subtopics":[{"title":"统考分值"},{"title":"报名安排"}]}';
    if (system.startsWith('You research')) {
      const first = system.includes('Your sub-topic: 统考分值');
      const cid = user.match(/\[(CIT-[\w-]+)\]/)?.[1];
      if (!cid) return JSON.stringify({ action: 'search', query: first ? '某省统考分值' : '报名安排' });
      if (!first) b2 = cid;
      return JSON.stringify({ action: 'finish', summary: (first ? '分值' : '报名安排') + ' [' + cid + ']' });
    }
    if (system.startsWith('From the research summaries')) return JSON.stringify({ claims: [{ claim: '报名日期核查', citations: [b2] }] });
    if (system.startsWith('Judge one claim')) return JSON.stringify({ status: 'corroborated', citations:
      [...user.matchAll(/\[(CIT-[\w-]+)\]/g)].map(m => m[1]).concat('CIT-block-1-turn-1-search-1') });
    if (system.startsWith('Review a research run')) return '{"gaps":[]}';
    if (system.startsWith('Plan a research report')) return JSON.stringify({ title: '测试', sections: [
      { title: '统考分值', blocks: ['B1'] }, { title: '报名安排', blocks: [invalid ? 'B99' : 'B2'] },
      ...(invalid ? Array.from({ length: 12 }, () => ({ title: 'empty', blocks: [] })) : []),
    ] });
    if (system.startsWith('Write section')) {
      prompts.push(user);
      if (stop && prompts.length === 2) { controller.abort(); throw Error('stopped'); }
      return '## 内容\n保留原文 ' + user.match(/\[CIT-[\w-]+\]/)?.[0] + (stop ? 'foreign[' + b2 + ']' : '');
    }
    if (system.startsWith('Write the opening summary')) return '摘要';
    if (system.startsWith('Revise the draft')) return 'unrelated'.repeat(100);
    throw Error(system.slice(0, 30));
  };
  const tools = { search: async query => ({ results: (query === '某省统考分值'
    ? ['编辑器扩展', '主板维修', '拍摄技巧', '电影节', '图书馆', '某省统考分值官方说明'] : [query]).map((title, i) => ({
      title, url: 'https://example.org/' + i + '/' + (duplicate ? 'same?utm_source=' : '') + encodeURIComponent(title),
      snippet: title,
    })) }) };
  const result = await runResearch(store, id, { llm, tools, signal: controller.signal });
  assert.equal(result.status, stop ? 'paused' : 'done', result.error);
  return { prompts, result, store, id, llm, tools };
}

test('claim verification follows its own subtopic and rejects foreign citations', async (t) => {
  const { prompts, store, id, result } = await fixture(t);
  assert.equal(prompts.length, 2);
  assert.match(prompts[0], /某省统考分值官方说明/);
  assert.doesNotMatch(prompts[0], /主板维修|报名日期核查/);
  assert.match(prompts[1], /报名日期核查/);
  assert.match(prompts[1], /example\.org/);
  assert.ok(store.listClaims({ jobId: id })[0].citations.every(c => !c.startsWith('CIT-block-1')));
  assert.match(result.report, /报名日期核查.*\[\d+\]/);
});

test('same document is single-source and an invalid rewrite cannot discard cited findings', async (t) => {
  const { store, id, result } = await fixture(t, { duplicate: true, mode: 'comparison' });
  assert.equal(store.listClaims({ jobId: id })[0].status, 'single-source');
  assert.match(result.report, /保留原文/);
  assert.doesNotMatch(result.report, /unrelated/);
});

test('a broken outline is repaired once, without empty calls or shifted checkpoints', async (t) => {
  const { store, id, prompts, llm, tools } = await fixture(t, { invalid: true, stop: true });
  assert.match(researchResult(store, id).partialReport, /报名安排/);
  assert.doesNotMatch(researchResult(store, id).partialReport, /foreign\[/);
  const result = await runResearch(store, id, { llm: p => {
    if (p.system.startsWith('Write section 2')) return '## 报名安排\n' + p.user.match(/\[CIT-[\w-]+\]/)?.[0];
    return llm(p);
  }, tools });
  assert.equal(result.status, 'done');
  assert.match(prompts[1], /报名日期核查/);
  assert.equal(prompts.length, 2);
  assert.doesNotMatch(result.report, /undefined/);
});

test('an unavailable library action never becomes a web request; no citations cannot corroborate a claim', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: 'Review', depth: 'quick' });
  let sent = 0;
  const tools = { search: async () => { sent++; return { results: [] }; } };
  const llm = async ({ system }) => {
    if (system.startsWith('You research')) return '{"action":"kb","query":"private notebook"}';
    if (system.startsWith('From the research summaries')) return '{"claims":[{"claim":"Unknown","citations":[]}]}';
    if (system.startsWith('Judge one claim')) return '{"status":"corroborated","citations":[]}';
    return '{}';
  };
  const result = await runResearch(store, id, { llm, tools });
  assert.equal(sent, 0);
  assert.equal(store.listClaims({ jobId: id }).length, 0);
  assert.doesNotMatch(result.report, /corroborated/);
});

test('a stale page cannot cancel a different session after deleting the last job', (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const first = store.createResearchJob({ sessionId: 'old', topic: 'Past' });
  store.deleteResearchJob(first);
  const current = store.createResearchJob({ sessionId: 'new', topic: 'Present' });
  assert.notEqual(current.id, first.id);
  assert.throws(() => store.cancelResearch(first), /no research job/);
  assert.equal(store.getResearchJob(current).status, 'planned');
});

test('checking a private document claim in a mixed job stays in the library', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: 'Review', depth: 'quick', sources: ['web', 'kb'] });
  const sent = [];
  const tools = {
    kb: async () => ({ results: [{ documentTitle: 'One book', label: 'p.1', excerpt: 'Library only', chunkId: 1 }] }),
    search: async q => { sent.push(q); return { results: [] }; },
  };
  const llm = async ({ system, user }) => {
    const citation = user.match(/\[(CIT-[\w-]+)\]/)?.[1];
    if (system.startsWith('You research')) return citation
      ? JSON.stringify({ action: 'finish', summary: 'Library [' + citation + ']' }) : '{"action":"kb","query":"notes"}';
    if (system.startsWith('From the research summaries')) return JSON.stringify({ claims: [{ claim: 'Library only', citations: [citation] }] });
    if (system.startsWith('Judge one claim')) return JSON.stringify({ status: 'corroborated', citations: [citation] });
    return '{}';
  };
  const result = await runResearch(store, id, { llm, tools });
  assert.equal(result.status, 'done');
  assert.deepEqual(sent, []);
  assert.equal(store.listClaims({ jobId: id })[0].status, 'single-source');
});

test('an omitted or seventh library citation cannot turn a mixed verification into a remote query', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const { id: jobId } = store.createResearchJob({ topic: 'Scope', depth: 'quick', sources: ['kb', 'web'] });
  const [blockId] = store.addResearchBlocks({ jobId, origin: 'plan', blocks: [{ title: 'Examples' }] });
  const add = (tool, items) => store.addCitations({ jobId, blockId, tool, items, query: 'fixture', stepKey: tool }).map(c => c.citId);
  const webIds = add('search', Array.from({ length: 6 }, (_, i) => ({ title: 'Source ' + i, raw: 'Public' })));
  const localIds = add('kb', [{ title: 'Notebook', raw: 'Local fact' }]);
  const allIds = [...webIds, ...localIds];
  store.setResearchBlock({ id: blockId, status: 'done', summary: 'Local fact ' + allIds.map(id => '[' + id + ']').join(' ') });
  const sent = [];
  const llm = async ({ system }) => system.startsWith('From the research summaries')
    ? JSON.stringify({ claims: [allIds, webIds].map(citations => ({ claim: 'Local fact', citations })) }) : '{}';
  const result = await runResearch(store, jobId, { llm, tools: {
    search: async q => { sent.push(q); return { results: [] }; }, kb: async () => ({ results: [] }),
  } });
  assert.equal(result.status, 'done');
  assert.deepEqual(sent, []);
});
