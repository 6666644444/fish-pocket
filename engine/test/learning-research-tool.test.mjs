import assert from 'node:assert/strict';
import { apply as applyJobTools } from '@deepseek-ai/dsh-tool-jobs';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { parse as parseYaml } from 'yaml';
import { isRemoteJsonValue } from '@deepseek-ai/dsh-typert-protocol';
import Learning, { ROUTE, pausedResearchNote } from '../plugins/learning/index.mjs';
import { TOOL, backgroundOnly, callModel, fetchPage, finalLine, jobOutcome, researchTools, sessionTarget } from '../plugins/learning/research-tool.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';
import { canDecodeGbk, decodeGbk, fetchLegacy, htmlTitle, htmlToText, legacyCharset, metaCharset, nativeGbk, refusedCharset } from '../plugins/learning/webtext.mjs';

// A canned model good enough for a full quick run (same shapes as learning-research's fake).
async function cannedModel(_llm, target, { system, user }) {
  assert.deepEqual(target, { provider: 'deepseek', model: 'deepseek-chat' }, 'the session\'s model is used');
  if (system.startsWith('You plan')) return '{"subtopics":[{"title":"Part one","overview":"o"}]}';
  if (system.startsWith('You research')) {
    const cit = /\[(CIT-[\w-]+)\]/.exec(user)?.[1];
    return cit ? JSON.stringify({ action: 'finish', summary: `Fact [${cit}].` }) : '{"action":"search","query":"part one"}';
  }
  if (system.startsWith('Summarise one tool result')) return 'note';
  if (system.startsWith('From the research summaries')) return '{"claims":[]}';
  if (system.startsWith('Review a research run')) return '{"gaps":[]}';
  if (system.startsWith('Plan a research report')) return '{"title":"Report","sections":[{"title":"One","intent":"i","blocks":["B1"]}]}';
  if (system.startsWith('Write section')) return `## 1. One\nFact [${/\[(CIT-[\w-]+)\]/.exec(user)?.[1]}].`;
  if (system.startsWith('Write the opening summary')) return '## Summary\nShort.';
  return '{}';
}

const web = {
  search: async ({ query }) => ({ sources: [{ url: `https://example.com/${encodeURIComponent(query)}`, title: `About ${query}`, snippet: 'snippet' }], truncated: false }),
  fetch: async ({ url }) => ({ url, statusCode: 200, body: { kind: 'html', content: '<p>Hello <b>world</b></p>' }, truncated: false }),
};

function plugin({ withJobs = true, webService = web, teamFile, fetchImpl, callModel = cannedModel, services = {} } = {}) {
  const routes = new Map();
  const tools = [];
  const started = [];
  const disposers = [];
  const jobs = {
    start: (spec) => {
      if (services.agents && !services.agents.has(spec.owner)) throw new Error('JOB_OWNER_NOT_LIVE');
      started.push(spec);
      const hooks = spec.run({ id: `research-${started.length}`, append: (text) => spec.appended = (spec.appended ?? '') + text, updateProgress: (line) => spec.progress = line });
      spec.hooks = hooks;
      return `research-${started.length}`;
    },
  };
  const handlers = new Map();
  const ctx = {
    effect: (run) => { const d = run(); if (typeof d === 'function') disposers.push(d); },
    on: (name, handler) => { handlers.set(name, handler); },
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => routes.delete(route.path); } } },
    tools: { register: (tool, options) => { tools.push({ tool, options }); return () => {}; } },
  };
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-rtool-')), 'learning', 'learning.db');
  const instance = new Learning(ctx, { file, teamFile, fetchImpl, embedder: null, callModel, services: { llm: {}, web: webService, jobs: withJobs ? jobs : undefined, ...services } });
  const post = async (method, body) => {
    const response = await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, { method: 'POST', body: JSON.stringify(body ?? {}) }));
    return { status: response.status, body: await response.json() };
  };
  const research = tools.find((t) => t.tool.name === TOOL);
  // A first step or later steering step. Share the exact agent and AbortSignal
  // between steps, unless the caller is deliberately simulating a different turn.
  const turn = (sessionId, messages, {
    step = 1, turn = 1, signal = new AbortController().signal, admitted = messages,
    subject = sessionId === agent.session.id ? agent : { session: { id: sessionId, header: {} } },
  } = {}) => handlers.get('agent/pre-step')({ agent: subject, messages, step, turn, signal },
    async () => ({ kind: 'enter', messages: admitted }));
  const papers = tools.find(t => t.tool.name === 'learning_paper_search').tool;
  return { file, instance, research, papers, started, post, turn, dispose: () => disposers.reverse().forEach((d) => d()) };
}

const agent = {
  session: { id: 'sess-r', header: {}, requestHeader: () => ({ config: { provider: 'deepseek', model: 'deepseek-chat' } }) },
  options: {},
};

test('the model adapter preserves retry hints and rejects disconnected or empty responses', async () => {
  const call = (...chunks) => callModel({ stream: async function* () { yield* chunks; } },
    { provider: 'p', model: 'm' }, { system: '', user: '', maxTokens: 50 });
  await assert.rejects(call({ type: 'finish', reason: { kind: 'error', failure: {
    code: 'SERVER', status: 503, message: 'system_cpu_overloaded', providerRetryAfterMs: 7_000,
  } } }), { status: 503, providerRetryAfterMs: 7_000 });
  const text = { type: 'block-end', index: 0, block: { type: 'text', text: 'draft' } };
  await assert.rejects(call(text), { code: 'TRANSPORT' });
  await assert.rejects(call({ type: 'finish', reason: { kind: 'stop' } }), { code: 'EMPTY_RESPONSE' });
  assert.equal(await call(text, { type: 'finish', reason: { kind: 'stop' } }), 'draft');
});

test('the deep-research skill ships with valid frontmatter and points at the tool', () => {
  const text = fs.readFileSync(new URL('../skills/deep-research/SKILL.md', import.meta.url), 'utf8');
  const [, head, body] = text.split(/^---\r?$/m);
  const meta = parseYaml(head);
  assert.equal(meta.name, 'deep-research');
  assert.ok(meta.description.length > 40 && meta.description.length <= 500);
  assert.match(body, /deep_research/);
});

test('sessionTarget: the routed model first, the agent options second', () => {
  assert.deepEqual(sessionTarget(agent), { provider: 'deepseek', model: 'deepseek-chat' });
  assert.deepEqual(sessionTarget({ session: { requestHeader: () => undefined }, options: { provider: 'p', model: 'm' } }), { provider: 'p', model: 'm' });
  assert.equal(sessionTarget({ session: {}, options: {} }), undefined);
});

test('research recovers complementary sources without relaxing normal search or document scope', async () => {
  for (const fts of [true, false]) {
    const store = new LearningStore(':memory:', { fts });
    try {
      const add = (title, text) => store.importDocument({ title, kind: 'txt', text });
      const a = add('R0', 'Atlas 库存 原始记录 R0：绿色件五件。');
      add('R1', 'Atlas 库存 更正单 R1：绿色件单价改为十一。');
      add('Other', 'Atlas unrelated contents');
      const query = 'Atlas 库存 原始记录 R0 审核更正单 R1';
      assert.equal(store.searchKnowledge({ query }).results.length, 0);
      const { kb } = researchTools({ store, sources: ['kb'] });
      assert.deepEqual((await kb(query)).results.map(r => r.documentTitle), ['R0', 'R1']);
      assert.deepEqual((await kb('Atlas 原始记录 更正单')).results.map(r => r.documentTitle).sort(), ['R0', 'R1']);
      assert.deepEqual((await kb('Atlas 库存 R1')).results.map(r => r.documentTitle), ['R1']);
      assert.deepEqual((await kb('Atlas Atlas % _')).results, []);
      assert.deepEqual(store.searchKnowledge({ query, documentIds: [a.id] }, { researchFallback: true }).results.map(r => r.documentTitle), ['R0']);
    } finally { store.close(); }
  }
});

test('researchTools: web through ctx.web (HTML stripped), kb only when there are documents', async () => {
  const store = new LearningStore(':memory:');
  const none = researchTools({ web: undefined, store, sources: ['web', 'kb'] });
  assert.deepEqual(Object.keys(none), []);
  const withWeb = researchTools({ web, store, sources: ['web', 'kb'] });
  assert.deepEqual(Object.keys(withWeb).sort(), ['fetch', 'paper_search', 'python', 'search']);
  assert.equal((await withWeb.search('x')).results[0].url, 'https://example.com/x');
  assert.equal((await withWeb.fetch('https://a.example')).text, 'Hello world');
  await assert.rejects(withWeb.fetch('file:///etc/passwd'), /http/);
  store.importDocument({ title: 'Notes', kind: 'txt', text: '算盘是一种古老的计算工具。'.repeat(20) });
  const withKb = researchTools({ web, store, sources: ['kb'] });
  assert.deepEqual(Object.keys(withKb).sort(), ['kb', 'python']);
  assert.equal((await withKb.kb('算盘')).results[0].documentTitle, 'Notes');
  store.close();
});

test('the tool starts a job owned by the session, the run finishes, the report reads back', async () => {
  const p = plugin();
  assert.ok(p.research, 'deep_research is registered');
  assert.equal(p.research.options.when({ agent }), true);
  assert.equal(p.research.options.when({ agent: { session: { header: { origin: 'subagent' } } } }), false);
  const start = await p.research.tool.execute({ action: 'start', topic: 'Abacus history', depth: 'quick' }, { agent });
  assert.equal(start.started, true);
  assert.equal(p.started.length, 1);
  assert.equal(p.started[0].owner, 'sess-r');
  assert.equal(p.started[0].kind, 'research');
  const outcome = await p.started[0].hooks.done;
  assert.deepEqual(outcome, { status: 'completed', detail: 'report ready' }, 'dsh-jobs reads `status`');
  assert.match(p.started[0].appended, /finished/);
  const report = await p.research.tool.execute({ action: 'report', id: start.job.id }, { agent });
  assert.equal(report.job.status, 'done');
  assert.match(report.job.report, /^# Report/);
  assert.match(report.job.report, /\[1\]/);
  assert.equal(p.research.tool.output.render({ action: 'report' }, report)[0].text, report.job.report);
  const listed = (await p.post('research.list')).body.result;
  assert.equal(listed[0].status, 'done');
  assert.deepEqual(listed[0].target, { provider: 'deepseek', model: 'deepseek-chat' });
  p.dispose();
});

test('web turned off in settings leaves only the knowledge base, or refuses with no source', async () => {
  const p = plugin();
  await p.post('settings.update', { researchWeb: false });
  await assert.rejects(p.research.tool.execute({ action: 'start', topic: 'x', sources: ['web'] }, { agent }), /turned off/);
  const start = await p.research.tool.execute({ action: 'start', topic: 'x' }, { agent });
  assert.deepEqual(start.job.sources, ['kb']);
  const final = (await p.post('research.get', { id: start.job.id })).body.result;
  await p.started.at(-1)?.hooks.done;
  const after = (await p.post('research.get', { id: start.job.id })).body.result;
  assert.equal(after.status, 'failed', JSON.stringify(final));
  assert.match(after.error, /no research source/);
  p.dispose();
});

test('an engine restart pauses a running job; the app resumes it with the model it started with', async () => {
  const first = plugin();
  const store = new LearningStore(first.file);
  const job = store.createResearchJob({ topic: 'Resume me', depth: 'quick', sessionId: 'gone' });
  store.setResearchTarget({ id: job.id, target: { provider: 'deepseek', model: 'deepseek-chat' } });
  store.setResearchStatus({ id: job.id, status: 'running' });
  store.close();
  first.dispose();
  // A new plugin instance on the same library is a restarted engine.
  const routes = new Map();
  const ctx = {
    effect: (run) => run(), on: () => {},
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => {}; } } },
    tools: { register: () => () => {} },
  };
  const restarted = new Learning(ctx, { file: first.file, embedder: null, callModel: cannedModel, services: { llm: {}, web, jobs: undefined } });
  const post = async (method, body) => (await (await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, { method: 'POST', body: JSON.stringify(body ?? {}) }))).json());
  assert.equal((await post('research.get', { id: job.id })).result.status, 'paused');
  const resumed = await post('research.resume', { id: job.id });
  assert.equal(resumed.result.started, true);
  await restarted.research.running.get(job.id)?.settled;
  assert.equal((await post('research.get', { id: job.id })).result.status, 'done');
  assert.equal((await post('research.resume', { id: job.id })).result.started, false, 'a finished job does not start again');
  assert.equal((await post('research.delete', { id: job.id })).result.deleted, true);
});

test('cold app research resume registers exactly one completion in the saved session', async (t) => {
  const live = new Map();
  const sessions = [];
  const restored = { session: { ...agent.session, requestHeader: () => ({ config: { provider: 'other', model: 'other' } }) } };
  const p = plugin({ services: { agents: live, sessionController: {
    async resolveAgent(id) {
      sessions.push(id);
      await new Promise(resolve => setImmediate(resolve));
      live.set(id, restored);
      return { agent: restored };
    },
  } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: 'Resume after termination', sessionId: agent.session.id, depth: 'quick', sources: ['web'] });
  store.setResearchTarget({ id, target: sessionTarget(agent) });
  store.setResearchStatus({ id, status: 'running', phase: 'researching' });
  assert.equal((await p.post('research.get', { id })).body.result.status, 'paused');
  const responses = await Promise.all([p.post('research.resume', { id, sessionId: 'wrong' }), p.post('research.resume', { id })]);
  await p.instance.research.running.get(id)?.settled;
  assert.equal(responses.filter(res => res.body.result?.started).length, 1);
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0], agent.session.id);
  assert.equal(p.started.length, 1);
  const [job] = p.started;
  assert.equal(job.owner, agent.session.id);
  assert.equal((await job.hooks.done).status, 'completed');
  assert.match(job.appended, new RegExp('Research #' + id + ' finished'));
  assert.equal(store.getResearchJob({ id }).status, 'done');
  assert.equal((await p.post('research.resume', { id })).body.result.started, false);
  assert.equal(p.started.length, 1);
});

test('research resume never redirects the completion to another agent or runs after cancellation', async (t) => {
  let cancel = false;
  const live = new Map();
  const p = plugin({ services: { agents: live, sessionController: {
    async resolveAgent(id) {
      if (!cancel) return { agent: { session: { id: 'another-session' } } };
      await p.post('research.cancel', { id: job.id });
      live.set(id, agent);
      return { agent };
    },
  } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const job = store.createResearchJob({ topic: 'No redirection', sessionId: agent.session.id, depth: 'quick' });
  store.setResearchTarget({ id: job.id, target: sessionTarget(agent) });
  store.setResearchStatus({ id: job.id, status: 'paused' });
  for (cancel of [false, true]) {
    const res = await p.post('research.resume', { id: job.id });
    assert.equal(res.body.result?.started, false);
    assert.equal(store.getResearchJob({ id: job.id }).status, cancel ? 'cancelled' : 'paused');
    assert.equal(p.started.length, 0);
  }
});

// Use the pinned job plugin to test its real delivery decision. Only the host
// registry and model are synthetic, so this never sends a model request.
for (const [step, status] of [['Outline', 'idle'], ['Clarification', 'running']]) {
  test('cold research confirmation delivers the report notice once to its ' + status + ' owner: ' + step, async (t) => {
    const live = new Map();
    const received = [];
    const owner = { ...agent, status,
      followup: message => received.push(['followup', message]),
      inject: message => received.push(['inject', message]),
    };
    const p = plugin({ services: { agents: live, sessionController: {
      async resolveAgent(id) {
        assert.equal(id, agent.session.id);
        live.set(id, owner);
        return { agent: owner };
      },
    } } });
    t.after(p.dispose);
    const store = new LearningStore(p.file);
    t.after(() => store.close());
    const { id } = store.createResearchJob({ topic: 'Resume a waiting step', sessionId: agent.session.id, depth: 'quick', sources: ['web'] });
    store.setResearchTarget({ id, target: sessionTarget(agent) });
    store.setResearchStatus({ id, status: 'paused' });
    if (step === 'Outline') store.setResearchOutline({ id, outline: [{ title: 'Part one' }] });
    else store.setResearchClarification({ id, questions: ['Which part?'] });
    const response = await p.post('research.confirm' + step, { id, answers: 'Part one' });
    assert.equal(response.body.result?.started, true);
    assert.equal(p.started.length, 1);
    const [spec] = p.started;
    const outcome = await spec.hooks.done;
    assert.equal(outcome.status, 'completed');
    const job = { ...spec, ...outcome, id: 'research-1', output: { total: spec.appended.length } };
    let settle;
    applyJobTools({
      on() {}, get: name => name === 'agents' ? live : undefined,
      tools: { register() {} }, systemPrompt: { section() {}, getSectionOrder() { return 0; } },
      jobs: {
        attachController() {},
        events: { subscribe(_scope, handler) { settle = handler; } },
        read: () => ({ job, chunks: [{ text: spec.appended }] }),
      },
    }, {});
    settle({ type: 'settled', job, cause: 'natural', awaited: false });
    assert.equal(received.length, 1);
    const [[method, message]] = received;
    assert.equal(method, status === 'idle' ? 'followup' : 'inject');
    assert.equal(message.source.kind, 'tool-jobs');
    assert.match(message.content[0].text, new RegExp('action "report", id ' + id));
    assert.equal(backgroundOnly([message]), true);
  });
}

test('cancelling a failed job or toggling web off during resolution invalidates the app resume', async (t) => {
  const live = new Map();
  let invalidate;
  const p = plugin({ services: { agents: live, sessionController: {
    async resolveAgent(id) {
      await invalidate();
      live.set(id, agent);
      return { agent };
    },
  } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const job = store.createResearchJob({ topic: 'Failed job', sessionId: agent.session.id, sources: ['web'] });
  const id = job.id;
  store.setResearchTarget({ id, target: sessionTarget(agent) });
  store.finishResearch({ id, status: 'failed', error: 'timeout' });
  const before = store.getResearchJob({ id });
  for (invalidate of [() => p.post('research.cancel', { id }), async () => {
    await p.post('settings.update', { researchWeb: false });
    await p.post('settings.update', { researchWeb: true });
  }]) {
    live.clear();
    const res = await p.post('research.resume', { id });
    assert.equal(res.body.result?.started, false);
    assert.equal(p.started.length, 0);
    assert.deepEqual(store.getResearchJob({ id }), before);
  }
});

test('app never runs detached when the conversation host loses its jobs service or declines registration', async (t) => {
  for (const jobs of [undefined, { start() {} }]) {
    const p = plugin({ services: { agents: new Map([[agent.session.id, agent]]), jobs } });
    t.after(p.dispose);
    const store = new LearningStore(p.file);
    t.after(() => store.close());
    const { id } = store.createResearchJob({ topic: 'Missing registry', sessionId: agent.session.id });
    store.setResearchTarget({ id, target: sessionTarget(agent) });
    store.setResearchStatus({ id, status: 'paused' });
    const res = await p.post('research.resume', { id });
    await p.instance.research.running.get(id)?.settled;
    assert.equal(res.body.result?.started, false);
    assert.equal(store.getResearchJob({ id }).status, 'paused');
  }
});

test('the original conversation cannot launch a second run during a pending app restore', async (t) => {
  const live = new Map();
  const p = plugin({ services: { agents: live, sessionController: {
    async resolveAgent(sessionId) {
      live.set(sessionId, agent);
      const other = await p.research.tool.execute({ action: 'resume', id }, { agent });
      assert.equal(other.started, false);
      return { agent };
    },
  } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: 'Shared restore', sessionId: agent.session.id, depth: 'quick' });
  store.setResearchTarget({ id, target: sessionTarget(agent) });
  store.setResearchStatus({ id, status: 'paused' });
  const res = await p.post('research.resume', { id });
  await p.instance.research.running.get(id)?.settled;
  assert.equal(res.body.result?.started, true);
  assert.equal(p.started.length, 1);
  assert.equal(store.getResearchJob({ id }).status, 'done');
});

test('registry refusal leaves failed work and confirmations untouched and does not run detached', async (t) => {
  const live = new Map([[agent.session.id, agent]]);
  let requests = 0;
  const p = plugin({ services: { agents: live, jobs: {
    start() { requests++; throw new Error('JOB_LIMIT_REACHED'); },
  } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  for (const method of ['resume', 'confirmOutline', 'confirmClarification']) {
    const { id } = store.createResearchJob({ topic: 'Registry ' + method, sessionId: agent.session.id, sources: ['web'] });
    store.setResearchTarget({ id, target: sessionTarget(agent) });
    store.setResearchStatus({ id, status: 'paused' });
    if (method === 'resume') store.finishResearch({ id, status: 'failed', error: 'timeout' });
    if (method === 'confirmOutline') store.setResearchOutline({ id, outline: [{ title: 'Part one' }] });
    if (method === 'confirmClarification') store.setResearchClarification({ id, questions: ['What?'] });
    const before = store.getResearchJob({ id });
    const res = await p.post('research.' + method, { id, answers: 'Part one' });
    assert.equal(res.body.result?.started, false);
    assert.deepEqual(store.getResearchJob({ id }), before);
    assert.equal(p.instance.research.running.size, 0);
  }
  assert.equal(requests, 3);
});

test('app resumes a legacy failed 4-of-7 job with all 140 original citations intact', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: 'Compare admission rules', depth: 'standard' });
  store.setResearchTarget({ id, target: { provider: 'deepseek', model: 'deepseek-chat' } });
  const blocks = store.addResearchBlocks({ jobId: id, origin: 'plan',
    blocks: Array.from({ length: 7 }, (_, i) => ({ title: 'Part ' + (i + 1) })) });
  for (const blockId of blocks.slice(0, 4)) {
    const cites = store.addCitations({ jobId: id, blockId, stepKey: 'original-' + blockId, tool: 'search', query: 'original',
      items: Array.from({ length: 35 }, (_, n) => ({ title: 'Original source', url: 'https://example.org/' + blockId + '/' + n, raw: 'Evidence' })) });
    store.setResearchBlock({ id: blockId, status: 'done', summary: 'Original finding [' + cites[0].citId + '].' });
  }
  const originals = store.listCitations({ jobId: id });
  const completed = store.listResearchBlocks({ jobId: id }).slice(0, 4);
  store.finishResearch({ id, status: 'failed', error: '503: {"code":"system_cpu_overloaded"}' });
  const old = (await p.post('research.get', { id })).body.result;
  assert.deepEqual([old.status, old.blocksDone, old.blocks, old.citations], ['failed', 4, 7, 140]);
  assert.match(old.partialReport, /Original finding \[1\]/);
  assert.match(old.partialReport, /https:\/\/example.org/);
  assert.doesNotMatch(old.partialReport, /Part 5/);
  assert.equal((await p.post('research.resume', { id })).body.result.started, true);
  await p.instance.research.running.get(id)?.settled;
  const final = (await p.post('research.get', { id })).body.result;
  assert.equal(final.status, 'done', final.error);
  assert.equal(final.blocksDone, 7);
  assert.match(final.report, /# Report/);
  assert.deepEqual(store.listCitations({ jobId: id }).slice(0, 140), originals);
  assert.deepEqual(store.listResearchBlocks({ jobId: id }).slice(0, 4), completed);
  assert.equal((await p.post('research.resume', { id })).body.result.started, false);
});

test('cancel through the app; delete refuses a running job', async () => {
  const p = plugin({ withJobs: false });
  const start = await p.research.tool.execute({ action: 'start', topic: 'Cancel me' }, { agent });
  assert.equal((await p.post('research.delete', { id: start.job.id })).status, 409);
  const cancelled = (await p.post('research.cancel', { id: start.job.id })).body.result;
  assert.ok(['running', 'cancelled'].includes(cancelled.status));
  await p.instance.research.running.get(start.job.id)?.settled;
  const final = (await p.post('research.get', { id: start.job.id })).body.result.status;
  assert.ok(['cancelled', 'paused'].includes(final), final);
  p.dispose();
});

// Pages (webtext.mjs)

test('page text: scripts, styles, navigation and forms dropped; entities decoded; the title kept', () => {
  const html = '<html><head><title>2026 &amp; 高考</title><style>p{}</style><script>var x="<p>no</p>";</script></head>'
    + '<body><nav>首页 | 新闻</nav><div>第一段&nbsp;内容&#x4E2D;&#25991;</div><p>第二段</p><!-- c --><footer>版权所有</footer>'
    + '<form><input></form><aside>广告</aside></body></html>';
  assert.equal(htmlTitle(html), '2026 & 高考');
  assert.equal(htmlToText(html), '第一段 内容中文\n第二段');
  assert.equal(htmlToText('<header>Kept header</header><p>a</p>'), 'Kept header a');
});

test('charset labels: what DSH refused, what a page names in <meta>', () => {
  assert.equal(refusedCharset(new Error('unsupported charset "GBK"')), 'gbk');
  assert.equal(refusedCharset(new Error('unsupported charset "koi8-r"')), undefined, 'only the Chinese legacy ones are tried');
  assert.equal(refusedCharset(new Error('timed out')), undefined);
  assert.equal(metaCharset('<meta http-equiv="Content-Type" content="text/html; charset=gb2312">'), 'gb2312');
  assert.equal(metaCharset('<meta charset="GB18030" />'), 'gb18030');
  assert.equal(legacyCharset('utf-8'), undefined);
});

test('the bundled GBK table decodes every two-byte code as Node with full ICU does', { skip: !nativeGbk() && 'no native decoder to compare with' }, () => {
  const native = new TextDecoder('gbk');
  let checked = 0;
  for (let lead = 0x81; lead <= 0xfe; lead += 1) {
    for (let trail = 0x40; trail <= 0xfe; trail += 1) {
      if (trail === 0x7f) continue;
      const pair = Uint8Array.of(lead, trail);
      assert.equal(decodeGbk(pair), native.decode(pair), `${lead.toString(16)} ${trail.toString(16)}`);
      checked += 1;
    }
  }
  assert.equal(checked, 23_940);
});

test('the bundled GBK table: ASCII, euro, mixed text, broken and four-byte sequences', () => {
  const page = gbkPage();
  assert.equal(decodeGbk(page), '<html><head><meta charset="gbk"><title>T</title></head><body><p>中文页面</p></body></html>');
  assert.equal(decodeGbk(Uint8Array.of(0x80, 0x41)), '\u20ACA');
  assert.equal(decodeGbk(Uint8Array.of(0xd6)), '\uFFFD', 'a lead byte at the end');
  assert.equal(decodeGbk(Uint8Array.of(0xd6, 0x20, 0x41)), '\uFFFD A', 'a bad trail byte is not eaten');
  assert.equal(decodeGbk(Uint8Array.of(0x81, 0x30, 0x81, 0x30, 0x41)), '\uFFFDA', 'a four-byte GB18030 code');
  assert.equal(decodeGbk(Uint8Array.of(0xff, 0x41)), '\uFFFDA');
  const long = new Uint8Array(20_000).fill(0x41);
  assert.equal(decodeGbk(long).length, 20_000);
});

// "中文页面" in GBK, inside a small page.
const gbkPage = () => {
  const head = new TextEncoder().encode('<html><head><meta charset="gbk"><title>T</title></head><body><p>');
  const text = Uint8Array.from([0xd6, 0xd0, 0xce, 0xc4, 0xd2, 0xb3, 0xc3, 0xe6]);
  const tail = new TextEncoder().encode('</p></body></html>');
  return Uint8Array.from([...head, ...text, ...tail]);
};
const respond = (bytes, { status = 200, headers = { 'content-type': 'text/html; charset=gbk' } } = {}) => new Response(bytes, { status, headers });

test('a partial legacy page cannot be presented as a complete source', async () => {
  let cancelled = false;
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(new Uint8Array([65, 66, 67]));
      controller.enqueue(new Uint8Array([68, 69]));
    },
    cancel() { cancelled = true; },
  });
  await assert.rejects(fetchLegacy('https://example.test/citation', 'gbk', {
    maxBytes: 4, fetchImpl: async () => respond(body),
  }), /page exceeds.*byte limit/i);
  assert.equal(cancelled, true);
});

test('the garbled-page retry preserves cancellation and size errors at the research boundary', { timeout: 1500 }, async () => {
  const web = { fetch: async ({ url }) => ({ url, body: { kind: 'html', content: `<meta charset="gbk">${'\uFFFD'.repeat(40)}` } }) };
  const url = 'https://example.test/citation';
  await assert.rejects(fetchPage(web, url, undefined, {
    fetchImpl: async () => respond(new Uint8Array(3_000_001)),
  }), /page exceeds.*byte limit/i);
  const abort = new AbortController();
  const body = new ReadableStream({ pull() { abort.abort(new Error('legacy page cancelled')); } }, { highWaterMark: 0 });
  await assert.rejects(fetchPage(web, url, abort.signal, { fetchImpl: async () => respond(body) }), /legacy page cancelled/);
});

test('a GBK page DSH refuses is read again and decoded', { skip: !canDecodeGbk() && 'this Node has no GBK decoder' }, async () => {
  const asked = [];
  const refusing = { fetch: async () => { throw new Error('unsupported charset "gbk"'); } };
  const page = await fetchPage(refusing, 'https://exam.example/a.html', undefined, { fetchImpl: async (url, init) => { asked.push([url, init.redirect]); return respond(gbkPage()); } });
  assert.equal(page.text, '中文页面');
  assert.deepEqual(asked, [['https://exam.example/a.html', 'manual']]);
});

test('a page naming GBK only in <meta> (garbled as UTF-8 by DSH) is read again', { skip: !canDecodeGbk() && 'this Node has no GBK decoder' }, async () => {
  const garbled = { fetch: async ({ url }) => ({ url, statusCode: 200, body: { kind: 'html', content: `<meta charset="gbk"><p>${'\uFFFD'.repeat(40)}</p>` } }) };
  const page = await fetchPage(garbled, 'https://exam.example/b.html', undefined, { fetchImpl: async () => respond(gbkPage()) });
  assert.equal(page.text, '中文页面');
  const fine = { fetch: async ({ url }) => ({ url, statusCode: 200, body: { kind: 'html', content: '<meta charset="gbk"><p>已是中文</p>' } }) };
  let refetched = false;
  assert.equal((await fetchPage(fine, 'https://exam.example/c.html', undefined, { fetchImpl: async () => { refetched = true; return respond(gbkPage()); } })).text, '已是中文');
  assert.equal(refetched, false, 'a page DSH decoded well is not read twice');
});

test('the second read keeps to DSH\'s rules: same-origin redirects only, then gives up with DSH\'s error', { skip: !canDecodeGbk() && 'this Node has no GBK decoder' }, async () => {
  const refusing = { fetch: async () => { throw new Error('unsupported charset "gbk"'); } };
  const away = async () => respond(null, { status: 302, headers: { location: 'http://127.0.0.1/private' } });
  await assert.rejects(fetchPage(refusing, 'https://exam.example/a.html', undefined, { fetchImpl: away }), /unsupported charset/);
  let hops = 0;
  const near = async (url) => (hops++ === 0 ? respond(null, { status: 301, headers: { location: '/moved.html' } }) : respond(gbkPage()));
  assert.equal((await fetchPage(refusing, 'https://exam.example/a.html', undefined, { fetchImpl: near })).url, 'https://exam.example/moved.html');
  const binary = async () => respond(new Uint8Array([1, 2]), { headers: { 'content-type': 'application/pdf' } });
  await assert.rejects(fetchPage(refusing, 'https://exam.example/a.pdf', undefined, { fetchImpl: binary }), /unsupported charset/);
});

// Running research in a conversation

test('one research at a time in a conversation: a second start reports the running one', async () => {
  const p = plugin({ withJobs: false });
  // A model that never answers keeps the first run going.
  p.instance.research.call = () => new Promise(() => {});
  const first = await p.research.tool.execute({ action: 'start', topic: 'First question' }, { agent });
  assert.equal(first.started, true);
  const second = await p.research.tool.execute({ action: 'start', topic: 'Another question' }, { agent });
  assert.equal(second.started, false);
  assert.equal(second.job.id, first.job.id);
  assert.match(p.research.tool.output.render({ action: 'start' }, second)[0].text, /already running/);
  assert.equal((await p.post('research.list')).body.result.length, 1, 'no second job was created');
  const other = { session: { ...agent.session, id: 'sess-other' }, options: {} };
  assert.equal((await p.research.tool.execute({ action: 'start', topic: 'Elsewhere' }, { agent: other })).started, true, 'another conversation may run its own');
  p.instance.research.stopped.abort();
  p.dispose();
});

test('start on the question of a paused job in the same conversation resumes it', async () => {
  const p = plugin();
  const store = new LearningStore(p.file);
  const paused = store.createResearchJob({ topic: '2026 新高考数学命题趋势', depth: 'quick', sessionId: 'sess-r' });
  store.setResearchStatus({ id: paused.id, status: 'paused' });
  const elsewhere = store.createResearchJob({ topic: '2026 新高考数学命题趋势', depth: 'quick', sessionId: 'sess-other' });
  store.setResearchStatus({ id: elsewhere.id, status: 'paused' });
  store.close();
  const start = await p.research.tool.execute({ action: 'start', topic: '2026新高考数学的命题趋势', depth: 'quick' }, { agent });
  assert.equal(start.resumed, true);
  assert.equal(start.job.id, paused.id);
  assert.match(p.research.tool.output.render({ action: 'start' }, start)[0].text, /continues paused research/);
  await p.instance.research.running.get(paused.id)?.settled;
  const fresh = await p.research.tool.execute({ action: 'start', topic: '算盘的历史', depth: 'quick' }, { agent });
  assert.notEqual(fresh.job.id, paused.id, 'a different question is a new job');
  assert.equal(fresh.resumed, undefined);
  p.dispose();
});

test('a paused research is mentioned to the model once, only in its own conversation', () => {
  const store = new LearningStore(':memory:');
  const job = store.createResearchJob({ topic: 'Paused one', depth: 'quick', sessionId: 's1' });
  store.setResearchStatus({ id: job.id, status: 'paused' });
  const state = { running: new Map(), told: new Set() };
  assert.equal(pausedResearchNote(store, 'other', state), undefined);
  const note = pausedResearchNote(store, 's1', state);
  assert.match(note.content[0].text, new RegExp(`research #${job.id} "Paused one"`));
  assert.match(note.content[0].text, /action "resume"/);
  assert.match(note.content[0].text, /设置 → 学习 → 深度研究/);
  assert.equal(pausedResearchNote(store, 's1', state), undefined, 'once');
  const busy = store.createResearchJob({ topic: 'Running again', depth: 'quick', sessionId: 's2' });
  store.setResearchStatus({ id: busy.id, status: 'paused' });
  assert.equal(pausedResearchNote(store, 's2', { running: new Map([[busy.id, {}]]), told: new Set() }), undefined, 'not while it runs');
  store.close();
});

test('every deep_research result is lossless JSON', async () => {
  const p = plugin();
  const start = await p.research.tool.execute({ action: 'start', topic: 'Lossless', depth: 'quick' }, { agent });
  await p.started.at(-1)?.hooks.done;
  for (const value of [
    start,
    await p.research.tool.execute({ action: 'status', id: start.job.id }, { agent }),
    await p.research.tool.execute({ action: 'report', id: start.job.id }, { agent }),
    await p.research.tool.execute({ action: 'list' }, { agent }),
    await p.research.tool.execute({ action: 'resume', id: start.job.id }, { agent }),
  ]) {
    assert.ok(isRemoteJsonValue(value), JSON.stringify(value).slice(0, 300));
  }
  p.dispose();
});

// The job's ending, as dsh-jobs reads it. dsh-jobs-local settle() does `job.status =
// outcome.status` and treats only completed / killed / failed as finished: anything else left
// the job "running" for ever on the phone (10 hours and more), unstoppable, and woke the
// conversation with "[status: undefined]".
const TERMINAL_JOB = ['completed', 'killed', 'failed'];

test('every way a research run ends is a finished dsh-jobs outcome', () => {
  for (const final of [{ status: 'done' }, { status: 'cancelled' }, { status: 'paused' }, { status: 'failed', error: 'x' }, {}]) {
    const outcome = jobOutcome(final);
    assert.ok(TERMINAL_JOB.includes(outcome.status), JSON.stringify(final));
    assert.equal('kind' in outcome, false);
    assert.ok(isRemoteJsonValue(outcome));
  }
  assert.equal(jobOutcome({ status: 'paused' }).status, 'killed');
  assert.match(finalLine(3, { status: 'paused' }), /Do not resume it on your own/);
});

test('a run stopped through its job settles killed and says it is paused', async () => {
  const p = plugin();
  p.instance.research.call = (_llm, _target, _prompt, signal) => new Promise((_, reject) => signal.addEventListener('abort', () => reject(new Error('aborted'))));
  const start = await p.research.tool.execute({ action: 'start', topic: 'Stop me' }, { agent });
  assert.equal(start.started, true);
  const spec = p.started.at(-1);
  spec.hooks.cancel('cancelled by the user');
  const outcome = await spec.hooks.done;
  assert.equal(outcome.status, 'killed');
  assert.match(spec.appended, /paused\. Do not resume it on your own/);
  assert.equal((await p.post('research.get', { id: start.job.id })).body.result.status, 'paused');
  p.dispose();
});

test('a turn opened only by a background job notice cannot start or resume research', async () => {
  const notice = { role: 'user', source: { kind: 'tool-jobs', form: 'notice', summary: 'research done' }, content: [{ type: 'text', text: '[status: completed]' }] };
  const user = { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '继续研究' }] };
  assert.equal(backgroundOnly([notice]), true);
  assert.equal(backgroundOnly([notice, user]), false);
  assert.equal(backgroundOnly([]), false);
  const p = plugin();
  const store = new LearningStore(p.file);
  const paused = store.createResearchJob({ topic: 'Paused before', depth: 'quick', sessionId: 'sess-r' });
  store.setResearchStatus({ id: paused.id, status: 'paused' });
  store.close();
  await p.turn('sess-r', [notice]);
  const resumed = await p.research.tool.execute({ action: 'resume', id: paused.id }, { agent });
  assert.equal(resumed.started, false);
  assert.match(resumed.reason, /background job ending/);
  const fresh = await p.research.tool.execute({ action: 'start', topic: 'Anything new' }, { agent });
  assert.equal(fresh.started, false);
  assert.match(p.research.tool.output.render({ action: 'start' }, fresh)[0].text, /^Not started/);
  assert.equal(p.started.length, 0, 'no job was started');
  assert.equal((await p.post('research.list')).body.result.length, 1, 'no research was created');
  assert.ok(isRemoteJsonValue(resumed) && isRemoteJsonValue(fresh));
  for (const action of ['cancel', 'save_to_notebook']) {
    const args = { action, id: paused.id };
    const refused = await p.research.tool.execute(args, { agent });
    assert.equal(refused.refused, true);
    assert.match(p.research.tool.output.render(args, refused)[0].text, /background job/);
  }
  await p.turn('sess-r', [user]);
  assert.equal((await p.research.tool.execute({ action: 'resume', id: paused.id }, { agent })).started, true, 'the user asking is enough');
  p.dispose();
});

test('the app can still resume a paused research from its page', async () => {
  const p = plugin();
  const store = new LearningStore(p.file);
  const paused = store.createResearchJob({ topic: 'From the app', depth: 'quick', sessionId: 'sess-r' });
  store.setResearchTarget({ id: paused.id, target: { provider: 'deepseek', model: 'deepseek-chat' } });
  store.setResearchStatus({ id: paused.id, status: 'paused' });
  store.close();
  await p.turn(agent.session.id, [{ role: 'user', source: { kind: 'tool-jobs', form: 'notice' } }]);
  assert.equal((await p.post('research.resume', { id: paused.id })).body.result.started, true, 'the research page is the user');
  p.dispose();
});

test('turning off research web also blocks app and tool resume without changing old work', async (t) => {
  const attempts = [];
  const p = plugin({ webService: { ...web, search: (...args) => { attempts.push(args); return web.search(...args); } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const job = store.createResearchJob({ topic: 'Abacus resume', depth: 'quick', sources: ['web'], sessionId: 'sess-r' });
  store.setResearchTarget({ id: job.id, target: sessionTarget(agent) });
  store.setResearchStatus({ id: job.id, status: 'paused', phase: 'researching' });
  const before = store.getResearchJob({ id: job.id });
  assert.equal((await p.post('settings.update', { researchWeb: false })).body.result.researchWeb, false);
  const ui = (await p.post('research.resume', { id: job.id })).body.result;
  assert.equal(ui.started, false);
  assert.match(ui.reason, /关闭/);
  const mdl = await p.research.tool.execute({ action: 'resume', id: job.id }, { agent });
  assert.equal(mdl.started, false);
  assert.deepEqual(store.getResearchJob({ id: job.id }), before);
  assert.equal(attempts.length, 0);
  assert.equal(p.started.length, 0);
});

for (const researchWeb of [true, false]) {
  test(`explicit knowledge-only same-topic research never reuses a web job (web ${researchWeb})`, async (t) => {
    const attempts = [];
    const p = plugin({ webService: { ...web, search: (...args) => { attempts.push(args); return web.search(...args); } } });
    t.after(p.dispose);
    const store = new LearningStore(p.file);
    t.after(() => store.close());
    store.importDocument({ title: 'Part one', kind: 'txt', text: 'Part one is a synthetic example about an abacus.' });
    const old = store.createResearchJob({ topic: 'Abacus history', depth: 'quick', sources: ['web'], sessionId: 'sess-r' });
    store.setResearchStatus({ id: old.id, status: 'paused' });
    await p.post('settings.update', { researchWeb });
    const result = await p.research.tool.execute({ action: 'start', topic: old.topic, depth: 'quick', sources: ['kb'] }, { agent });
    assert.equal(result.started, true);
    assert.notEqual(result.job.id, old.id);
    assert.deepEqual(result.job.sources, ['kb']);
    await p.started.at(-1).hooks.done;
    assert.equal(store.getResearchJob({ id: old.id }).status, 'paused');
    assert.equal(store.getResearchJob({ id: result.job.id }).status, 'done');
    assert.ok(store.listCitations({ jobId: result.job.id }).some((cite) => cite.tool === 'kb'));
    assert.equal(attempts.length, 0);
  });
}

test('cancelled or merely background research cannot confirm an old outline', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const draft = [{ title: 'Part one', overview: 'Original.' }];
  const build = (suffix) => {
    const job = store.createResearchJob({ topic: 'Abacus ' + suffix, depth: 'quick', sources: ['web'], sessionId: 'sess-r' });
    store.setResearchTarget({ id: job.id, target: sessionTarget(agent) });
    store.setResearchStatus({ id: job.id, status: 'paused', phase: 'outline-review' });
    store.setResearchOutline({ id: job.id, outline: draft });
    return job.id;
  };
  const cancelled = build('cancelled');
  store.cancelResearch({ id: cancelled });
  const state = store.getResearchJob({ id: cancelled });
  const stale = await p.post('research.confirmOutline', { id: cancelled, subtopics: [{ title: 'Should not replace' }] });
  assert.equal(stale.status, 409);
  assert.deepEqual(store.getResearchJob({ id: cancelled }), state);
  const waiting = build('waiting');
  await p.turn('sess-r', [{ role: 'user', source: { kind: 'tool-jobs' } }]);
  const result = await p.research.tool.execute({ action: 'confirm_outline', id: waiting, subtopics: draft }, { agent });
  assert.equal(result.started, false);
  assert.equal(store.getResearchJob({ id: waiting }).awaitingOutline, true);
  assert.equal(p.started.length, 0);
  await p.post('settings.update', { researchWeb: false });
  const denied = (await p.post('research.confirmOutline', { id: waiting, subtopics: draft })).body.result;
  assert.equal(denied.started, false);
  assert.equal(store.getResearchJob({ id: waiting }).awaitingOutline, true);
  await p.post('settings.update', { researchWeb: true });
  // An actual app confirmation for a still-waiting job remains valid.
  const allowed = (await p.post('research.confirmOutline', { id: waiting, subtopics: draft })).body.result;
  assert.equal(allowed.started, true);
  await p.instance.research.running.get(waiting)?.settled;
  assert.equal(store.getResearchJob({ id: waiting }).status, 'done');
});

test('closing the setting aborts an in-flight search and drops its late results', { timeout: 5000 }, async (t) => {
  const entered = Promise.withResolvers();
  const returnResult = Promise.withResolvers();
  const p = plugin({
    webService: { ...web, selectSearchProvider: () => ({ id: 'synthetic' }), search: async (_query, signal) => {
      entered.resolve(signal);
      return returnResult.promise;
    } },
  });
  t.after(() => { returnResult.resolve({ sources: [] }); p.dispose(); });
  const start = await p.research.tool.execute({ action: 'start', topic: 'Abacus history', depth: 'quick', sources: ['web'] }, { agent });
  const signal = await entered.promise;
  assert.equal(signal.aborted, false);
  await p.post('settings.update', { researchWeb: false });
  const aborted = signal.aborted;
  await p.post('settings.update', { researchWeb: true }); // Re-enabling never revives the withdrawn run.
  returnResult.resolve({ sources: [{ url: 'https://example.invalid/abacus', title: 'Abacus', snippet: 'Late synthetic search result.' }] });
  await p.started[0].hooks.done;
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const after = store.getResearchJob({ id: start.job.id });
  assert.equal(aborted, true);
  assert.equal(after.status, 'paused');
  assert.equal(after.cancelRequested, false);
  assert.deepEqual(store.listCitations({ jobId: start.job.id }), []);
  assert.ok(store.getResearchStep({ jobId: start.job.id, key: 'plan' }), 'completed work is retained');
});

test('research notices steer a busy turn into read-only, and only a newly admitted learner can release it', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const paused = store.createResearchJob({ topic: 'Abacus history', depth: 'quick', sessionId: agent.session.id, sources: ['web'] });
  store.setResearchTarget({ id: paused.id, target: sessionTarget(agent) });
  store.setResearchStatus({ id: paused.id, status: 'paused', phase: 'researching' });
  const note = { role: 'user', source: { kind: 'tool-jobs', form: 'notice' } };
  const learner = { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '继续研究' }] };
  const pretendUser = { ...learner, source: { kind: 'user', form: 'snapshot' } };
  const signal = new AbortController().signal;
  const step = (number, messages, admitted = messages) => p.turn(agent.session.id, messages, { step: number, turn: 7, signal, admitted });
  const resume = () => p.research.tool.execute({ action: 'resume', id: paused.id }, { agent });
  await step(1, [learner]);
  await step(2, [note, pretendUser]);
  assert.equal((await resume()).started, false, 'a late notice is not authority to resume');
  assert.equal((await p.research.tool.execute({ action: 'start', topic: paused.topic, depth: 'quick', sources: ['web'] }, { agent })).started, false);
  await step(3, []);
  await step(4, [learner], []);
  assert.equal((await resume()).started, false, 'empty steps and claims discarded by the loop are not authorization');
  assert.equal(p.started.length, 0);
  await step(5, [note, learner]);
  assert.equal((await resume()).started, true, 'an admitted learner can request later work');
  assert.equal(p.started.length, 1);
  p.started.at(-1)?.hooks.cancel();
  await p.instance.research.running.get(paused.id)?.settled;
});

test('a genuine learner can steer a notice-opened turn without inheriting its stale restriction', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const paused = store.createResearchJob({ topic: 'Resume after a notice', depth: 'quick', sessionId: agent.session.id, sources: ['web'] });
  store.setResearchTarget({ id: paused.id, target: sessionTarget(agent) });
  store.setResearchStatus({ id: paused.id, status: 'paused', phase: 'researching' });
  const signal = new AbortController().signal;
  const note = { role: 'user', source: { kind: 'tool-jobs', form: 'notice' } };
  const learner = { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '继续研究' }] };
  await p.turn(agent.session.id, [note], { step: 1, turn: 7, signal });
  await p.turn(agent.session.id, [learner], { step: 2, turn: 7, signal });
  const resume = await p.research.tool.execute({ action: 'resume', id: paused.id }, { agent });
  assert.equal(resume.started, true);
  assert.equal(p.started.length, 1);
  p.started.at(-1)?.hooks.cancel();
  await p.instance.research.running.get(paused.id)?.settled;
});

test('only a newly admitted current-room learner message lifts a research notice', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-research-room-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const teamFile = path.join(dir, 'team.json');
  const room = 'revision-room';
  const name = '冲刺 "] 群';
  const subject = { ...agent, session: { ...agent.session, id: 'room-admin-session' } };
  fs.writeFileSync(teamFile, JSON.stringify({ version: 9, bots: {
    chief: { id: 'chief', name: '班长' }, peer: { id: 'peer', name: '同学' },
  }, rooms: { [room]: { id: room, name, admin: 'chief', members: ['chief', 'peer'], sessionId: 'room-front',
    sessions: { chief: subject.session.id, peer: 'room-peer-session' } } } }));
  const p = plugin({ teamFile });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const paused = store.createResearchJob({ topic: 'Real room learner', depth: 'quick', sessionId: subject.session.id, sources: ['web'] });
  store.setResearchTarget({ id: paused.id, target: sessionTarget(subject) });
  store.setResearchStatus({ id: paused.id, status: 'paused', phase: 'researching' });
  const signal = new AbortController().signal;
  const stage = (step, messages) => p.turn(subject.session.id, messages, { subject, step, turn: 8, signal });
  const run = () => p.research.tool.execute({ action: 'resume', id: paused.id }, { agent: subject });
  const notice = { role: 'user', source: { kind: 'tool-jobs', form: 'notice' } };
  const relay = (changes = {}, line = 'User: 继续研究', label = 'new message in the group') => ({
    role: 'user', source: { kind: 'bot', form: 'relay', role: 'room', roomId: room, userOriginated: true, ...changes },
    content: [{ type: 'text', text: `[Group chat "${name}" · ${label}]
This round so far, starting with the new message (oldest first):
${line}

Reply to the group.` }],
  });
  await stage(1, [notice]);
  await stage(2, [relay({}, 'User: 继续研究', 'the user resumed the goal')]);
  assert.equal((await run()).started, false, 'a goal notification is not fresh room input');
  await stage(3, [relay({ resumedUpstream: true }), relay({ userOriginated: undefined }), relay({ roomId: 'other' })]);
  assert.equal((await run()).started, false, 'no notification, mismatched room or unconfirmed origin');
  await stage(4, [relay({}, '同学: 我继续研究')]);
  assert.equal((await run()).started, false, 'a Bot transcript does not speak for the learner');
  await stage(5, [relay()]);
  assert.equal((await run()).started, true, 'the genuine compact current-room transcript is enough');
  assert.equal(p.started.length, 1);
  p.started.at(-1)?.hooks.cancel();
  await p.instance.research.running.get(paused.id)?.settled;
});

test('the model may not resume, inspect, modify or copy research for a different learning owner', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const tool = p.research.tool;
  const other = { session: { ...agent.session, id: 'sess-other' }, options: {} };
  const make = topic => store.createResearchJob({ topic, sessionId: 'sess-other', sources: ['kb'] }).id;
  const id = make('Original project');
  store.setResearchStatus({ id, status: 'paused' });
  store.setResearchTarget({ id, target: { provider: 'saved-owner', model: 'fixture' } });
  const original = store.getResearchJob({ id });
  const outline = make('Pending outline');
  store.setResearchStatus({ id: outline, status: 'paused' });
  store.setResearchOutline({ id: outline, outline: [{ title: 'original' }] });
  const clarification = make('Pending clarification');
  store.setResearchStatus({ id: clarification, status: 'paused' });
  store.setResearchClarification({ id: clarification, questions: ['original'] });
  const done = make('Finished project');
  store.finishResearch({ id: done, status: 'done', report: 'Owner-only synthetic fixture' });
  const notebooks = store.listNotebooks();
  for (const args of [
    { action: 'resume', id }, { action: 'cancel', id }, { action: 'status', id },
    { action: 'confirm_outline', id: outline }, { action: 'confirm_clarification', id: clarification, answers: 'other' },
    { action: 'report', id: done }, { action: 'save_to_notebook', id: done },
  ]) {
    await assert.rejects(tool.execute(args, { agent }), { kind: 'not-found' });
  }
  await p.turn('sess-r', [{ role: 'user', source: { kind: 'tool-jobs' } }]);
  await assert.rejects(tool.execute({ action: 'resume', id }, { agent }), { kind: 'not-found' });
  const notice = await tool.execute({ action: 'start', topic: 'another', id }, { agent });
  assert.equal(notice.started, false);
  assert.equal(notice.job, undefined);
  assert.equal(p.started.length, 0);
  assert.deepEqual(store.getResearchJob({ id }), original);
  assert.equal(store.getResearchJob({ id: outline }).awaitingOutline, true);
  assert.equal(store.getResearchJob({ id: clarification }).awaitingClarification, true);
  assert.deepEqual(store.listNotebooks(), notebooks);
  assert.equal((await tool.execute({ action: 'report', id: done }, { agent: other })).job.report, 'Owner-only synthetic fixture');
  assert.equal((await p.post('research.get', { id: done })).body.result.report, 'Owner-only synthetic fixture');
});

test('unknown ownership never matches another unknown job or starts research', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const runner = p.instance.research;
  runner.keyOf = () => undefined;
  const tool = p.research.tool;
  await assert.rejects(tool.execute({ action: 'start', topic: 'Blocked', sources: ['kb'] }, { agent }), { kind: 'conflict' });
  await assert.rejects(tool.execute({ action: 'list' }, { agent }), { kind: 'conflict' });
  assert.equal((await p.post('research.list')).body.result.length, 0);
});

test('research list scopes before pagination; Bot parts and room members still share their own jobs', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const tool = p.research.tool;
  const runner = p.instance.research;
  runner.keyOf = id => id === agent.session.id || id === 'sibling-part' ? 'bot:one' : 'room:other';
  const first = store.createResearchJob({ topic: 'First part', sessionId: 'sibling-part' });
  const own = store.createResearchJob({ topic: 'Current part', sessionId: agent.session.id });
  for (let i = 0; i < 15; ++i) store.createResearchJob({ topic: 'Other room', sessionId: 'room-member' });
  const orphan = store.createResearchJob({ topic: 'App only' });
  const list = (await tool.execute({ action: 'list' }, { agent })).jobs;
  assert.deepEqual(list.map(j => j.id), [own.id, first.id]);
  assert.equal((await tool.execute({ action: 'status', id: first.id }, { agent })).job.topic, first.topic);
  assert.equal((await tool.execute({ action: 'cancel', id: first.id }, { agent })).job.status, 'cancelled');
  await assert.rejects(tool.execute({ action: 'status', id: orphan.id }, { agent }), { kind: 'not-found' });
  await assert.rejects(tool.execute({ action: 'list' }, {}), { kind: 'invalid' });
  assert.equal((await p.post('research.list')).body.result.length, 18);
});

test('standalone learning paper search honors revocation, fresh opt-in and notice-only turns', { timeout: 5000 }, async (t) => {
  let requests = 0, blockNext = false;
  const entered = Promise.withResolvers(), finish = Promise.withResolvers();
  const p = plugin({ fetchImpl: async (_url, { signal }) => {
    requests++;
    if (blockNext) {
      blockNext = false;
      entered.resolve(signal);
      await finish.promise; // Simulate a transport that ignores cancellation.
    }
    return new Response('<feed><entry><title>Fixture</title></entry></feed>');
  } });
  t.after(() => { finish.resolve(); p.dispose(); });
  const set = researchWeb => p.post('settings.update', { researchWeb });
  const query = () => p.papers.execute({ query: 'fixture' }, { agent });
  await set(false);
  await assert.rejects(query(), { kind: 'conflict' });
  assert.equal(requests, 0);
  await set(true);
  blockNext = true;
  const pending = query();
  const signal = await entered.promise;
  await set(false);
  await set(true);
  finish.resolve();
  await assert.rejects(pending, { name: 'AbortError' });
  assert.equal(signal.aborted, true);
  await p.turn(agent.session.id, [{ role: 'user', source: { kind: 'tool-jobs' } }]);
  await assert.rejects(query(), { kind: 'conflict' });
  assert.equal(requests, 1);
  await p.turn(agent.session.id, [{ role: 'user', source: { kind: 'user' } }]);
  assert.equal((await query()).papers[0].title, 'Fixture');
  assert.equal(requests, 2);
});

test('a supplied research scope is never broadened by a new, resumed or confirmed job', async (t) => {
  let searches = 0;
  const p = plugin({ webService: { ...web, search: (...args) => { searches++; return web.search(...args); } } });
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const invoke = args => p.research.tool.execute(args, { agent });
  await assert.rejects(invoke({ action: 'start', topic: 'No sources', sources: [] }), { kind: 'invalid' });
  assert.equal(store.listResearchJobs().length, 0);
  const job = store.createResearchJob({ sessionId: agent.session.id, topic: 'Abacus', depth: 'quick', sources: ['web'] });
  const { id } = job;
  store.setResearchStatus({ id, status: 'paused' });
  const before = store.getResearchJob({ id });
  assert.equal((await invoke({ action: 'resume', id, sources: ['kb'] })).started, false);
  assert.deepEqual(store.getResearchJob({ id }), before);
  store.setResearchOutline({ id, outline: [{ title: 'Original' }] });
  assert.equal((await invoke({ action: 'confirm_outline', id, sources: ['kb'] })).started, false);
  assert.equal(store.getResearchJob({ id }).awaitingOutline, true);
  assert.equal(p.started.length, 0);
  assert.equal(searches, 0);
  assert.equal((await invoke({ action: 'confirm_outline', id, sources: ['web'] })).started, true);
  await p.instance.research.running.get(id)?.settled;
  assert.equal(store.getResearchJob({ id }).status, 'done');
  assert.ok(searches > 0);
});

test('restoring research web access permits an explicit extension in a separate job only', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const invoke = args => p.research.tool.execute(args, { agent });
  const original = store.createResearchJob({ sessionId: agent.session.id, topic: 'Abacus', depth: 'quick', sources: ['kb'] });
  store.setResearchStatus({ id: original.id, status: 'paused' });
  const before = store.getResearchJob({ id: original.id });
  await p.post('settings.update', { researchWeb: false });
  await assert.rejects(invoke({ action: 'start', topic: original.topic, sources: ['web'] }), /turned off/);
  await p.post('settings.update', { researchWeb: true });
  assert.equal((await invoke({ action: 'resume', id: original.id, sources: ['kb', 'web'] })).started, false);
  const extra = await invoke({ action: 'start', topic: original.topic, depth: 'quick', sources: ['web'] });
  assert.equal(extra.started, true);
  assert.notEqual(extra.job.id, original.id);
  await p.started.at(-1).hooks.done;
  assert.deepEqual(store.getResearchJob({ id: original.id }), before);
  assert.deepEqual(store.getResearchJob({ id: extra.job.id }).sources, ['web']);
  assert.equal(store.getResearchJob({ id: extra.job.id }).status, 'done');
});

test('unrelated research volume cannot hide a paused job or induce duplicate same-source starts', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const sessionId = agent.session.id;
  const original = store.createResearchJob({ sessionId, topic: 'Abacus', depth: 'quick', sources: ['web'] });
  store.setResearchStatus({ id: original.id, status: 'paused' });
  for (let i = 0; i < 55; i++) store.createResearchJob({ sessionId: 'another', topic: 'Other ' + i });
  const note = pausedResearchNote(store, sessionId, { running: new Map(), told: new Set() });
  assert.ok(note?.content[0].text.includes('#' + original.id + ' '));
  const result = await p.research.tool.execute({ action: 'start', topic: original.topic, sources: ['web'] }, { agent });
  assert.equal(result.started, true);
  assert.equal(result.resumed, true);
  assert.equal(result.job.id, original.id);
  await p.started.at(-1).hooks.done;
  assert.equal(store.listResearchJobs({ limit: 100 }).length, 56);
  assert.equal(store.getResearchJob({ id: original.id }).status, 'done');
});

test('automatic continuation preserves year, place, scope, mode, depth and approval', async (t) => {
  const p = plugin();
  t.after(p.dispose);
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const topic = '2026 广东学考语数英分值结构';
  const old = store.createResearchJob({ sessionId: agent.session.id, topic, depth: 'quick', mode: 'report' });
  store.setResearchStatus({ id: old.id, status: 'paused' });
  for (const request of [{ topic: topic.replace('2026', '2027') }, { topic: topic.replace('广东', '广西') },
    { topic: topic + ' 仅数学' }, { depth: 'deep' }, { mode: 'notes' }, { confirmOutline: true }, { clarify: true }]) {
    const start = await p.research.tool.execute({ action: 'start', topic, depth: 'quick', ...request }, { agent });
    assert.notEqual(start.job.id, old.id, JSON.stringify(request));
    await p.instance.research.running.get(start.job.id)?.settled;
  }
  assert.equal(store.getResearchJob({ id: old.id }).status, 'paused');
});

test('clarification retains outline review; approval shows actual subtopics before searching', async (t) => {
  let searches = 0;
  const p = plugin({
    callModel: async (...args) => args[2].system.startsWith('You are Phase 0')
      ? '{"clear":false,"questions":["Which year?"]}' : cannedModel(...args),
    webService: { search(args) { searches++; return web.search(args); } },
  });
  t.after(p.dispose);
  const run = args => p.research.tool.execute(args, { agent });
  const start = await run({ action: 'start', topic: 'Part one', depth: 'quick', clarify: true, confirmOutline: true });
  const id = start.job.id;
  await p.instance.research.running.get(id)?.settled;
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const note = () => pausedResearchNote(store, agent.session.id, { running: new Map(), told: new Set() }).content[0].text;
  assert.equal(store.getResearchJob({ id }).awaitingClarification, true);
  assert.match(note(), /confirm_clarification/);
  await run({ action: 'confirm_clarification', id, answers: '2027' });
  await p.instance.research.running.get(id)?.settled;
  assert.equal(searches, 0);
  assert.equal(store.getResearchJob({ id }).awaitingOutline, true);
  assert.match(note(), /confirm_outline/);
  assert.doesNotMatch(note(), /action "resume"/);
  const status = { action: 'status', id };
  assert.match(p.research.tool.output.render(status, await run(status))[0].text, /Part one/);
  await run({ action: 'confirm_outline', id, subtopics: [{ title: 'Edited' }] });
  await p.instance.research.running.get(id)?.settled;
  assert.equal(store.getResearchJob({ id }).status, 'done');
  assert.equal(store.listResearchJobs()[0].outline[0].overview, '');
  assert.equal(searches, 1);
});

test('cancel removes pending approval, even for a saved outline missing overview', () => {
  const store = new LearningStore(':memory:');
  const old = store.createResearchJob({ topic: 'Review' });
  store.setResearchOutline({ id: old.id, outline: [{ title: 'Test' }] });
  store.setResearchStatus({ id: old.id, status: 'paused' });
  const job = store.cancelResearch({ id: old.id });
  assert.ok(!job.awaitingOutline);
  assert.equal(job.outline[0].overview, '');
  store.close();
});

test('a declined new registration stays resumable with its approval choice, not indefinitely active', async (t) => {
  let declined = true;
  const jobs = { start(spec) {
    if (!declined) spec.run({ append() {}, updateProgress() {} });
  } };
  const p = plugin({ services: { jobs } });
  t.after(p.dispose);
  const first = await p.research.tool.execute({ action: 'start', topic: 'Study', confirmOutline: true }, { agent });
  assert.equal(first.started, false);
  assert.equal(first.job.status, 'paused');
  assert.equal(first.job.target.model, 'deepseek-chat');
  declined = false;
  const id = first.job.id;
  const resumed = await p.research.tool.execute({ action: 'resume', id }, { agent });
  assert.equal(resumed.job.status, 'running');
  await p.instance.research.running.get(id)?.settled;
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  assert.equal(store.getResearchJob({ id }).awaitingOutline, true);
  assert.equal(store.listCitations({ jobId: id }).length, 0);
});
