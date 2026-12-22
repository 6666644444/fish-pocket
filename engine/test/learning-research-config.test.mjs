import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import { createServer } from 'node:http';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import Learning, { ROUTE } from '../plugins/learning/index.mjs';
import {
  readResearchConfig, describeResearchConfig, updateResearchConfig, resolveResearchRuntime,
  listProfileModels, testCustomProfile,
  callCustomModel,
  fetchApiModels,
  filterRelevantSources,
  profileKeyRef,
  searchKeyRef,
} from '../plugins/learning/research-config.mjs';
import { ResearchRunner, researchTool, TOOL } from '../plugins/learning/research-tool.mjs';
import { runResearch } from '../plugins/learning/research.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';

function fakeCredentials() {
  const map = new Map();
  return {
    map,
    resolve: async (ref) => (map.has(ref) ? { value: map.get(ref), source: 'test' } : undefined),
    describe: async (ref) => ({ configured: map.has(ref), writable: true }),
    set: async (ref, value) => { map.set(ref, value); },
    unset: async (ref) => { map.delete(ref); },
  };
}

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
}

function setupPlugin({ fetchImpl, credentials = fakeCredentials(), web } = {}) {
  const routes = new Map();
  const tools = [];
  const started = [];
  const disposers = [];
  const jobs = {
    start: (spec) => {
      started.push(spec);
      const hooks = spec.run({
        id: `research-${started.length}`,
        append: (text) => { spec.appended = (spec.appended ?? '') + text; },
        updateProgress: (line) => { spec.progress = line; },
      });
      spec.hooks = hooks;
      return `research-${started.length}`;
    },
  };
  const ctx = {
    effect: (run) => { const d = run(); if (typeof d === 'function') disposers.push(d); },
    on: () => {},
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => routes.delete(route.path); } } },
    tools: { register: (tool, options) => { tools.push({ tool, options }); return () => {}; } },
  };
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-rcfg-')), 'learning', 'learning.db');
  const instance = new Learning(ctx, {
    file,
    embedder: null,
    fetchImpl,
    services: { llm: {}, web, jobs, credentials },
  });
  const post = async (method, body) => {
    const response = await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, {
      method: 'POST',
      body: JSON.stringify(body ?? {}),
    }));
    return { status: response.status, body: await response.json() };
  };
  const research = tools.find((t) => t.tool.name === TOOL);
  return { file, instance, research, started, post, credentials, dispose: () => disposers.reverse().forEach((d) => d()) };
}

test('research settings save presets and custom report token limits through the API', async (t) => {
  const plugin = setupPlugin();
  t.after(plugin.dispose);
  const readLimit = async () => (await plugin.post('research.config.get')).body.result.reportTokenLimit;
  assert.equal(await readLimit(), 32_768);
  for (const reportTokenLimit of [70_000, 100_000, 123_456]) {
    const saved = await plugin.post('research.config.set', { reportTokenLimit });
    assert.equal(saved.status, 200);
    assert.equal(await readLimit(), reportTokenLimit);
  }
  const invalid = await plugin.post('research.config.set', { reportTokenLimit: 384_001 });
  assert.equal(invalid.status, 400);
  assert.equal(await readLimit(), 123_456);
});

test('fetchApiModels reads OpenAI, Anthropic, and Gemini model lists with /v1 fallback', async () => {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push({ url, headers: init.headers });
    if (url === 'https://relay.example/v1/models') {
      return jsonResponse({ data: [{ id: 'deepseek-v4.1-flash-1017' }, { id: 'deepseek-v4-pro' }] });
    }
    if (url === 'https://custom.example/models') return jsonResponse({ error: 'not found' }, 404);
    if (url === 'https://custom.example/v1/models') return jsonResponse({ data: [{ id: 'gpt-5' }] });
    if (url === 'https://anth.example/v1/models') return jsonResponse({ data: [{ id: 'claude-sonnet-4-5' }] });
    if (url.startsWith('https://gem.example/v1beta/models')) {
      return jsonResponse({
        models: [
          { name: 'models/gemini-2.5-pro', supportedGenerationMethods: ['generateContent'] },
          { name: 'models/text-embedding-004', supportedGenerationMethods: ['embedContent'] },
        ],
      });
    }
    return jsonResponse({ error: 'unexpected' }, 500);
  };

  const openai = await fetchApiModels({ api: 'openai-completions', baseURL: 'https://relay.example/v1', apiKey: 'sk-1', fetchImpl });
  assert.deepEqual(openai.models, ['deepseek-v4-pro', 'deepseek-v4.1-flash-1017']);

  const fallback = await fetchApiModels({ api: 'openai-completions', baseURL: 'https://custom.example', apiKey: 'sk-2', fetchImpl });
  assert.deepEqual(fallback.models, ['gpt-5']);

  const anth = await fetchApiModels({ api: 'anthropic-messages', baseURL: 'https://anth.example', apiKey: 'sk-ant', fetchImpl });
  assert.deepEqual(anth.models, ['claude-sonnet-4-5']);

  const gem = await fetchApiModels({ api: 'google-generative-ai', baseURL: 'https://gem.example', apiKey: 'gm-key', fetchImpl });
  assert.deepEqual(gem.models, ['gemini-2.5-pro']);
});

test('callCustomModel handles OpenAI completions, Responses, Anthropic, and Gemini payloads', async () => {
  const fetchImpl = async (url) => {
    if (url.endsWith('/chat/completions')) return jsonResponse({ choices: [{ message: { content: 'ok-chat' } }] });
    if (url.endsWith('/responses')) return jsonResponse({ output_text: 'ok-resp' });
    if (url.endsWith('/messages')) return jsonResponse({ content: [{ type: 'text', text: 'ok-anth' }] });
    if (url.includes(':generateContent')) {
      return jsonResponse({ candidates: [{ content: { parts: [{ thought: true, text: 'hmm' }, { text: 'ok-gem' }] } }] });
    }
    return jsonResponse({ error: 'unknown' }, 404);
  };

  assert.equal(await callCustomModel({ api: 'openai-completions', baseURL: 'https://api.example/v1', model: 'm1' }, 'k', { system: 's', user: 'u' }, undefined, fetchImpl), 'ok-chat');
  assert.equal(await callCustomModel({ api: 'openai-responses', baseURL: 'https://api.example/v1', model: 'm2' }, 'k', { system: 's', user: 'u' }, undefined, fetchImpl), 'ok-resp');
  assert.equal(await callCustomModel({ api: 'anthropic-messages', baseURL: 'https://api.example', model: 'm3' }, 'k', { system: 's', user: 'u' }, undefined, fetchImpl), 'ok-anth');
  assert.equal(await callCustomModel({ api: 'google-generative-ai', baseURL: 'https://api.example', model: 'm4' }, 'k', { system: 's', user: 'u' }, undefined, fetchImpl), 'ok-gem');
});

const responsesProfile = { id: 'native', api: 'openai-responses', baseURL: 'https://relay.invalid/v1', model: 'fixture' };
const responseMessage = (phase, ...parts) => ({
  type: 'message', role: 'assistant', status: 'completed', phase,
  content: parts.map(text => ({ type: 'output_text', text })),
});

test('custom research Responses selects final content without changing legacy replies', async (t) => {
  const progress = responseMessage('commentary', 'Checking…');
  const final = responseMessage('final_answer', '结论', '。');
  for (const [name, body, expected] of [
    ['structured phases', { output: [progress, final] }, '结论。'],
    ['SDK aggregate includes commentary', { output_text: 'Checking…结论。', output: [progress, final] }, '结论。'],
    ['explicit finals in order', { output: [progress, final, responseMessage('final_answer', '依据')] }, '结论。依据'],
    ['aggregate only', { output_text: 'legacy' }, 'legacy'],
    ['missing phase', { output: [responseMessage(undefined, 'old'), responseMessage(null, ' reply')] }, 'old reply'],
    ['legacy aggregate priority', { output_text: 'legacy', output: [responseMessage(null, 'other')] }, 'legacy'],
    ['unrecognized phase alone', { output: [responseMessage('vendor_phase', 'unchanged')] }, 'unchanged'],
  ]) {
    await t.test(name, async () => {
      const urls = [];
      const answer = await callCustomModel(responsesProfile, '', { user: 'fixture' }, undefined, async (url) => {
        urls.push(url);
        return jsonResponse(body);
      });
      assert.equal(answer, expected);
      assert.deepEqual(urls, ['https://relay.invalid/v1/responses']);
    });
  }
});

test('custom research Responses does not return progress, refusal or incomplete output as a reply', async (t) => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const store = { db }, credentials = fakeCredentials();
  await updateResearchConfig(store, credentials, {
    upsertProfile: responsesProfile, searchMode: 'app-web',
    fallbackModels: [{ provider: 'app', model: 'other' }],
  });
  const progress = responseMessage('commentary', 'Checking…');
  const partial = responseMessage('final_answer', 'partial');
  const refused = { ...responseMessage('final_answer'), content: [{ type: 'refusal', refusal: 'declined' }] };
  const calls = [], usage = [];
  let next;
  const runtime = await resolveResearchRuntime({ store, credentials, get: () => ({}),
    fetchImpl: async (url) => { calls.push(url); return next; },
    defaultCall: async () => { calls.push('fallback'); return 'other'; },
    onUsage: row => usage.push(row),
  });
  for (const [name, body, code] of [
    ['commentary alone', { output: [progress] }, 'EMPTY_RESPONSE'],
    ['commentary aggregate', { output_text: 'Checking…', output: [progress] }, 'EMPTY_RESPONSE'],
    ['empty final', { output: [progress, responseMessage('final_answer', ' ')] }, 'EMPTY_RESPONSE'],
    ['unconfirmed final', { output: [progress, responseMessage(undefined, 'ambiguous')] }, 'EMPTY_RESPONSE'],
    ['explicit refusal', { output_text: 'Checking…', output: [progress, refused] }, 'MODEL_REFUSAL'],
    ['unphased refusal', { output_text: 'not a result', output: [{ ...refused, phase: null }] }, 'MODEL_REFUSAL'],
    ['uncompleted message', { output: [{ ...partial, status: 'in_progress' }] }, 'INCOMPLETE_RESPONSE'],
    ['uncompleted response', { status: 'incomplete', output: [partial] }, 'INCOMPLETE_RESPONSE'],
    ['filter', { incomplete_details: { reason: 'content_filter' }, output: [partial] }, 'INCOMPLETE_RESPONSE'],
    ['output limit', { status: 'incomplete', incomplete_details: { reason: 'max_output_tokens' }, output: [partial] }, 'OUTPUT_LIMIT'],
  ]) {
    await t.test(name, async () => {
      calls.length = usage.length = 0;
      next = jsonResponse({ ...body, usage: { input_tokens: 12, output_tokens: 7 } });
      await assert.rejects(runtime.llmCall({ user: 'fixture' }), { code });
      assert.deepEqual(calls, ['https://relay.invalid/v1/responses']);
      assert.equal(usage.length, 1);
      assert.equal(usage[0].outputTokens, 7);
      assert.equal(usage[0].estimated, false);
    });
  }
  // Prove the configured fallback was actually reachable, but only on a transient failure.
  calls.length = 0;
  next = jsonResponse({ error: { message: 'busy' } }, 503);
  assert.equal(await runtime.llmCall({ user: 'fixture' }), 'other');
  assert.deepEqual(calls, ['https://relay.invalid/v1/responses', 'fallback']);
});

test('custom research Responses only retries eligible output limits on the same route', async (t) => {
  const store = new LearningStore(':memory:'), credentials = fakeCredentials();
  t.after(() => store.close());
  await updateResearchConfig(store, credentials, {
    upsertProfile: responsesProfile, searchMode: 'app-web',
    fallbackModels: [{ provider: 'app', model: 'other' }],
  });
  const reason = value => ({ incomplete_details: { reason: value } });
  const refusal = { ...responseMessage('final_answer'), content: [{ type: 'refusal', refusal: 'declined' }] };
  for (const [name, extra, outcome] of [
    ['completed commentary must not incur a retry', { status: 'completed', usage: { output_tokens: 7 },
      output: [responseMessage('commentary', 'checking…')] }, 'empty'],
    ['missing reason', {}, 'limit'],
    ['missing reason on details', { incomplete_details: {} }, 'limit'],
    ['progress is not an answer', { output: [responseMessage('commentary', 'checking…')] }, 'limit'],
    ['refusal beats explicit limit', { ...reason('max_output_tokens'), output: [refusal] }, 'refused'],
    ['filtered', reason('content_filter'), 'failed'],
    ['steered', reason('steered'), 'failed'],
    ['provider error', { error: { message: 'bad request' } }, 'failed'],
    ['partial answer without reason', { output: [responseMessage('final_answer', 'partial')] }, 'failed'],
    ['below token bound', { usage: { output_tokens: 1499 } }, 'failed'],
    ['cancelled by caller', {}, 'aborted'],
  ]) {
    await t.test(name, async () => {
      const controller = new AbortController(), calls = [];
      const job = store.createResearchJob({ topic: name, depth: 'quick', sources: ['kb'] });
      const runtime = await resolveResearchRuntime({ store, credentials, signal: controller.signal,
        get: () => ({}), defaultCall: async () => { calls.push('fallback'); return 'other'; },
        fetchImpl: async (url, init) => {
          const limit = JSON.parse(init.body).max_output_tokens;
          calls.push([url, limit]);
          if (outcome === 'aborted') controller.abort();
          init.signal.throwIfAborted();
          return jsonResponse({ status: 'incomplete', incomplete_details: null, output: [],
            usage: { output_tokens: limit }, ...extra });
        },
      });
      const result = await runResearch(store, job.id, { llm: runtime.llmCall, signal: controller.signal,
        tools: { kb: async () => ({ results: [] }) }, confirmOutline: true,
        sleep: async () => { if (outcome !== 'empty') assert.fail('unexpected retry'); } });
      const limits = outcome === 'limit' ? [1500, 4096] : [1500];
      assert.deepEqual(calls, limits.map(limit => ['https://relay.invalid/v1/responses', limit]));
      assert.equal(store.getResearchStep({ jobId: job.id, key: 'plan' }), null);
      assert.equal(result.status, ['limit', 'empty', 'aborted'].includes(outcome) ? 'paused' : 'failed');
      if (['limit', 'empty'].includes(outcome)) assert.equal(result.phase, 'model-incomplete');
      if (outcome === 'refused') assert.match(result.error, /declined/);
    });
  }
});

test('filterRelevantSources rejects unrelated anti-bot decoy pages', () => {
  const decoy = [
    { title: '同志社大学 フォーミュラプロジェクト', url: 'https://doshisha.example', snippet: '赛车活动介绍' },
    { title: '高速バスネット', url: 'https://kousokubus.example', snippet: '日本高速巴士订票' },
  ];
  assert.deepEqual(filterRelevantSources('上海春考 2026 报名时间', decoy), []);

  const real = [
    ...decoy,
    { title: '2026年上海市普通高校春季考试招生实施办法', url: 'https://www.shmeea.edu.cn/1', snippet: '上海春考报名时间与院校名单' },
  ];
  const kept = filterRelevantSources('上海春考 2026 报名时间', real);
  assert.equal(kept.length, 1);
  assert.equal(kept[0].url, 'https://www.shmeea.edu.cn/1');
});

test('research config routes manage multiple profiles securely, fetch models, test connectivity, and run research with hot-switched API + Bocha search', async (t) => {
  const seenModels = [];
  const seenSearch = [];
  const fetchImpl = async (url, init) => {
    if (url === 'https://relay.example/v1/models') {
      return jsonResponse({ data: [{ id: 'deepseek-v4.1-flash-1017' }, { id: 'deepseek-v4-pro' }] });
    }
    if (url === 'https://api.bochaai.com/v1/web-search') {
      const body = JSON.parse(init.body);
      seenSearch.push({ auth: init.headers.authorization, query: body.query });
      return jsonResponse({
        data: {
          webPages: {
            value: [{ name: `上海春考官方公告：${body.query}`, url: 'https://www.shmeea.edu.cn/spring', summary: '2026上海春考政策说明' }],
          },
        },
      });
    }
    if (url === 'https://relay.example/v1/chat/completions') {
      const body = JSON.parse(init.body);
      seenModels.push({ model: body.model, auth: init.headers.authorization });
      const system = body.messages[0]?.content ?? '';
      const user = body.messages[1]?.content ?? '';
      let content = 'OK';
      if (system.startsWith('You plan')) content = '{"subtopics":[{"title":"上海春考政策","overview":"概览"}]}';
      else if (system.startsWith('You research')) {
        const cit = /\[(CIT-[\w-]+)\]/.exec(user)?.[1];
        content = cit ? JSON.stringify({ action: 'finish', summary: `政策已核实 [${cit}]。` }) : '{"action":"search","query":"2026 上海春考"}';
      } else if (system.startsWith('Summarise one tool result')) content = '要点';
      else if (system.startsWith('From the research summaries')) content = '{"claims":[]}';
      else if (system.startsWith('Review a research run')) content = '{"gaps":[]}';
      else if (system.startsWith('Plan a research report')) content = '{"title":"上海春考报告","sections":[{"title":"政策","intent":"说明","blocks":["B1"]}]}';
      else if (system.startsWith('Write section')) content = `## 1. 政策\n结论 [${/\[(CIT-[\w-]+)\]/.exec(user)?.[1]}]。`;
      else if (system.startsWith('Write the opening summary')) content = '## 摘要\n简述。';
      return jsonResponse({ choices: [{ message: { content } }] });
    }
    return jsonResponse({ error: 'unexpected url: ' + url }, 500);
  };

  const p = setupPlugin({ fetchImpl });
  t.after(() => p.dispose());

  // 1. Add custom profile with API key stored only in credentials
  const saved = await p.post('research.config.set', {
    upsertProfile: {
      id: 'eazy',
      name: '中转站',
      api: 'openai-completions',
      baseURL: 'https://relay.example/v1',
      model: 'deepseek-v4.1-flash-1017',
      apiKey: 'sk-secret-relay',
    },
    modelMode: 'custom',
  });
  assert.equal(saved.status, 200);
  assert.equal(saved.body.result.modelMode, 'custom');
  assert.equal(saved.body.result.activeProfileId, 'eazy');
  assert.equal(saved.body.result.profiles[0].hasKey, true);
  assert.equal(JSON.stringify(saved.body.result).includes('sk-secret-relay'), false, 'raw key never returned');
  assert.equal(p.credentials.map.get(profileKeyRef('eazy')), 'sk-secret-relay');

  // 2. Fetch models using stored credential
  const listed = await p.post('research.models', { profileId: 'eazy' });
  assert.equal(listed.status, 200);
  assert.deepEqual(listed.body.result.models, ['deepseek-v4-pro', 'deepseek-v4.1-flash-1017']);

  // 3. Test connectivity
  const tested = await p.post('research.test', { profileId: 'eazy' });
  assert.equal(tested.status, 200);
  assert.equal(tested.body.result.ok, true);

  // 4. Configure dedicated Bocha search API
  const searchSaved = await p.post('research.config.set', {
    searchMode: 'bocha',
    searchApiKey: { provider: 'bocha', apiKey: 'bocha-secret-key' },
  });
  assert.equal(searchSaved.status, 200);
  assert.equal(searchSaved.body.result.searchMode, 'bocha');
  assert.equal(searchSaved.body.result.searchKeys.bocha, true);
  assert.equal(p.credentials.map.get(searchKeyRef('bocha')), 'bocha-secret-key');

  // 5. Run a full research job even when session has NO model configured — custom API + Bocha drive the entire run!
  const agent = { session: { id: 'sess-custom', header: {}, requestHeader: () => undefined }, options: {} };
  const start = await p.research.tool.execute({ action: 'start', topic: '2026 上海春考', depth: 'quick' }, { agent });
  assert.equal(start.started, true);
  const outcome = await p.started[0].hooks.done;
  assert.deepEqual(outcome, { status: 'completed', detail: 'report ready' });
  assert.ok(seenModels.every((m) => m.model === 'deepseek-v4.1-flash-1017' && m.auth === 'Bearer sk-secret-relay'));
  assert.equal(seenSearch.length, 1);
  assert.equal(seenSearch[0].auth, 'Bearer bocha-secret-key');

  const report = await p.research.tool.execute({ action: 'report', id: start.job.id }, { agent });
  assert.equal(report.job.status, 'done');
  assert.match(report.job.report, /上海春考报告/);
  assert.match(report.job.report, /shmeea\.edu\.cn/);

  // 6. Deleting profile cleans up stored credential and falls back to session mode
  const deleted = await p.post('research.config.set', { deleteProfileId: 'eazy' });
  assert.equal(deleted.status, 200);
  assert.equal(deleted.body.result.profiles.length, 0);
  assert.equal(deleted.body.result.modelMode, 'session');
  assert.equal(p.credentials.map.has(profileKeyRef('eazy')), false);
});

test('an incomplete route blocks research before claiming a job or changing its saved target', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const { id } = store.createResearchJob({ topic: '选课', depth: 'quick', sources: ['kb'], sessionId: 'lesson' });
  store.setResearchTarget({ id, target: { provider: 'app', model: 'saved' } });
  store.setResearchStatus({ id, status: 'paused' });
  const record = store.getResearchJob({ id });
  const runner = new ResearchRunner({ open: () => store, get: () => ({}) });
  const agent = { session: { id: 'lesson' }, options: { provider: 'app', model: 'current' } };
  for (const modelMode of ['app-provider', 'custom']) {
    await updateResearchConfig(store, undefined, { modelMode });
    for (const args of [{ agent }, {}]) {
      assert.throws(() => runner.start(id, args), { kind: 'unavailable' });
      assert.equal(runner.running.size, 0);
      assert.deepEqual(store.getResearchJob({ id }), record);
    }
  }
});

test('missing research selection neither consumes an outline nor creates a phantom job', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const agent = { session: { id: 'lesson' }, options: { provider: 'app', model: 'current' } };
  const open = () => store;
  const runner = new ResearchRunner({ open, get: () => ({}) });
  const tool = researchTool(open, runner);
  const { id } = store.createResearchJob({ topic: '选课', depth: 'quick', sources: ['kb'], sessionId: 'lesson' });
  store.setResearchStatus({ id, status: 'paused', phase: 'outline-review' });
  store.setResearchOutline({ id, outline: [{ title: 'Part one', overview: 'Original' }] });
  const before = store.getResearchJob({ id });
  await updateResearchConfig(store, undefined, { modelMode: 'app-provider' });
  await assert.rejects(tool.execute({ action: 'start', topic: 'Unrelated', sources: ['kb'] }, { agent }),
    { kind: 'unavailable' });
  assert.equal(store.listResearchJobs().length, 1);
  assert.throws(() => runner.confirmStep('outline', { id, subtopics: [{ title: 'Replace' }] }, { agent }),
    { kind: 'unavailable' });
  assert.deepEqual(store.getResearchJob({ id }), before);
});

test('an empty custom model fails before creating a job, accepting the outline or running a saved route', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const agent = { session: { id: 'lesson' }, options: { provider: 'app', model: 'current' } };
  const open = () => store;
  const runner = new ResearchRunner({ open, get: () => ({}) });
  const tool = researchTool(open, runner);
  const { id } = store.createResearchJob({ topic: '历史', depth: 'quick', sources: ['kb'], sessionId: 'lesson' });
  store.setResearchTarget({ id, target: { provider: 'custom:old', model: 'previous' } });
  store.setResearchStatus({ id, status: 'paused', phase: 'outline-review' });
  store.setResearchOutline({ id, outline: [{ title: 'Part one', overview: 'Original' }] });
  const before = store.getResearchJob({ id });
  const profile = { id: 'old', baseURL: 'https://fixture.invalid/v1', model: '  ', api: 'openai-responses' };
  await updateResearchConfig(store, undefined, { upsertProfile: profile });
  await assert.rejects(tool.execute({ action: 'start', topic: 'Unrelated', sources: ['kb'] }, { agent }),
    { kind: 'invalid' });
  assert.equal(store.listResearchJobs().length, 1);
  for (const modelMode of ['custom', 'session']) {
    await updateResearchConfig(store, undefined, { modelMode });
    const caller = modelMode === 'session' ? {} : { agent };
    assert.throws(() => runner.confirmStep('outline', { id, subtopics: [{ title: 'Replace' }] }, caller),
      { kind: 'invalid' });
    assert.deepEqual(store.getResearchJob({ id }), before);
    await assert.rejects(resolveResearchRuntime({ store, job: before, ...caller, get: () => ({}) }),
      { kind: 'invalid' });
  }
  await updateResearchConfig(store, undefined, { modelMode: 'session', upsertProfile: { ...profile, model: 'explicit' } });
  const resumed = await resolveResearchRuntime({ store, job: before, get: () => ({}) });
  assert.deepEqual(resumed.target, { provider: 'custom:old', model: 'explicit' });
  const live = await resolveResearchRuntime({ store, job: before, agent, get: () => ({}) });
  assert.deepEqual(live.target, agent.options);
  await updateResearchConfig(store, undefined, { deleteProfileId: profile.id });
  await assert.rejects(resolveResearchRuntime({ store, job: before, get: () => ({}) }), { kind: 'unavailable' });
});

test('a missing llm service or session target does not create a job or consume a proposal', async (t) => {
  for (const modelMode of ['app-provider', 'session', 'missing-target']) {
    const store = new LearningStore(':memory:');
    t.after(() => store.close());
    const agent = { session: { id: 'lesson' }, options: modelMode === 'missing-target' ? {} : { provider: 'app', model: 'current' } };
    const open = () => store;
    const runner = new ResearchRunner({ open, get: () => modelMode === 'missing-target' ? {} : undefined });
    const { id } = store.createResearchJob({ topic: '历史', depth: 'quick', sources: ['kb'], sessionId: 'lesson' });
    store.setResearchStatus({ id, status: 'paused', phase: 'outline-review' });
    store.setResearchOutline({ id, outline: [{ title: 'Part one', overview: 'Original' }] });
    const before = store.getResearchJob({ id });
    if (modelMode === 'app-provider') await updateResearchConfig(store, undefined, {
      modelMode, appProvider: { provider: 'app', model: 'configured' }
    });
    await assert.rejects(researchTool(open, runner).execute(
      { action: 'start', topic: 'Another topic', sources: ['kb'] }, { agent }), { kind: 'unavailable' });
    assert.equal(store.listResearchJobs().length, 1, modelMode);
    assert.throws(() => runner.confirmStep('outline', { id, subtopics: [{ title: 'Replace' }] }, { agent }),
      { kind: 'unavailable' });
    assert.deepEqual(store.getResearchJob({ id }), before);
  }
});

test('an agent without a live target still resolves saved custom profiles as custom', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const profile = { id: 'old', baseURL: 'https://fixture.invalid/v1', model: '  ', api: 'openai-responses' };
  const job = { target: { provider: 'custom:old', model: 'previous' } };
  const agent = { session: { id: 'lesson' }, options: {} };
  await updateResearchConfig(store, undefined, { modelMode: 'session', upsertProfile: profile });
  await assert.rejects(resolveResearchRuntime({ store, agent, job, get: () => ({}) }), { kind: 'invalid' });
  await updateResearchConfig(store, undefined, { modelMode: 'session', upsertProfile: { ...profile, model: 'new' } });
  const custom = await resolveResearchRuntime({ store, agent, job, get: () => undefined });
  assert.deepEqual(custom.target, { provider: 'custom:old', model: 'new' });
  agent.session.requestHeader = () => ({ config: { provider: 'app', model: 'live' } });
  const live = await resolveResearchRuntime({ store, agent, job, get: () => ({}) });
  assert.deepEqual(live.target, { provider: 'app', model: 'live' });
});

test('unselected app-provider never substitutes a session, a saved job or fallback route', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const fallbackModels = [{ provider: 'app', model: 'other' }];
  await updateResearchConfig(store, undefined, { modelMode: 'app-provider', fallbackModels });
  const target = { provider: 'session', model: 'default' };
  const selected = { provider: 'app', model: 'explicit' };
  const calls = [];
  for (const caller of [{ agent: { options: target } }, { job: { target } }]) {
    const resolve = () => resolveResearchRuntime({
      store, ...caller, get: () => ({}),
      defaultCall: async (_llm, route) => { calls.push(route); return 'ok'; },
    });
    await assert.rejects(resolve, { kind: 'unavailable' });
    await updateResearchConfig(store, undefined, { appProvider: selected });
    const runtime = await resolve();
    assert.deepEqual(runtime.target, selected);
    assert.equal(await runtime.llmCall({}), 'ok');
    await updateResearchConfig(store, undefined, { appProvider: null });
  }
  assert.deepEqual(calls, [selected, selected]);
});

test('Dot recovery: quarantine corrupt profiles without erasing records, credentials or changing paid routes', async (t) => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const save = (value) => db.prepare("INSERT OR REPLACE INTO meta VALUES ('research_config',?)").run(JSON.stringify(value));
  const stored = () => JSON.parse(db.prepare('SELECT value FROM meta').get().value);
  const good = { id: 'ok', baseURL: 'https://fixture.invalid/v1/', api: 'openai-responses', model: 'test' };
  const credentials = fakeCredentials();
  const calls = [];
  credentials.resolve = async (ref) => { calls.push(ref); return { value: 'secret-fixture' }; };
  for (const broken of [
    { id: 'bad', baseURL: 'broken' }, { id: 'bad', baseURL: 'broken', name: 'Bad' },
    { id: 'bad', baseURL: 'file:///fixture' }, { id: 'bad', baseURL: 'https://user:secret@fixture.invalid' },
    { id: 'bad', baseURL: 'https://fixture.invalid/v1', api: 'unsupported-protocol' },
  ]) {
    const raw = { modelMode: 'custom', activeProfileId: 'bad', profiles: [broken, good],
      fallbackModels: [{ provider: 'custom:bad' }, { provider: 'custom:ok' }] };
    save(raw);
    const result = await describeResearchConfig({ db }, credentials);
    assert.deepEqual(result.profiles.map((p) => p.id), ['ok']);
    assert.equal(result.activeProfileId, null);
    assert.equal(result.suggestedProfileId, 'ok');
    assert.equal(result.requiresProfileSelection, true);
    assert.equal(result.profiles[0].name, 'fixture.invalid');
    assert.equal(result.profiles[0].api, 'openai-responses');
    assert.deepEqual(result.fallbackModels, [{ provider: 'custom:ok', model: '' }]);
    assert.ok(!JSON.stringify(result).includes('secret'));
    assert.deepEqual(stored(), raw);
    await assert.rejects(resolveResearchRuntime({ store: { db }, credentials }), /valid custom/);
    await updateResearchConfig({ db }, credentials, { reportTokenLimit: 70000 });
    assert.equal(stored().activeProfileId, 'bad');
    assert.ok(stored().profiles.some((p) => p.baseURL === broken.baseURL));
    const selected = await updateResearchConfig({ db }, credentials, { activeProfileId: 'ok' });
    assert.equal(stored().activeProfileId, 'ok');
    assert.equal(selected.activeProfileId, 'ok');
    assert.equal(selected.suggestedProfileId, null);
    assert.equal(selected.requiresProfileSelection, false);
    assert.ok(!calls.some((ref) => JSON.stringify(ref).includes('PROFILE_BAD')));
    save({ ...raw, profiles: [broken] });
    assert.deepEqual(readResearchConfig({ db }).profiles, []);
    const none = await describeResearchConfig({ db }, credentials);
    assert.equal(none.activeProfileId, null);
    assert.equal(none.suggestedProfileId, null);
    assert.equal(none.requiresProfileSelection, true);
    await assert.rejects(resolveResearchRuntime({ store: { db }, credentials }), /valid custom/);
  }
});

test('a changed research endpoint cannot reuse the prior host credential', async (t) => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const credentials = fakeCredentials();
  await updateResearchConfig({ db }, credentials, {
    upsertProfile: { id: 'main', baseURL: 'https://saved.invalid', model: 'sample', apiKey: 'fixture-key' },
  });
  let requests = 0;
  for (const invoke of [listProfileModels, testCustomProfile]) {
    await assert.rejects(invoke({ store: { db }, credentials,
      params: { profileId: 'main', baseURL: 'https://other.invalid' },
      fetchImpl: async () => { requests++; return jsonResponse({ data: [] }); },
    }), /credential|key/i);
  }
  assert.equal(requests, 0);
  assert.ok(!JSON.stringify(readResearchConfig({ db })).includes('fixture-key'));
});

test('model lists and custom prompts do not forward API keys or request bodies across redirect origins', async (t) => {
  const listen = async (handle) => {
    const server = createServer(handle);
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    t.after(() => { server.close(); server.closeAllConnections(); });
    return 'http://127.0.0.1:' + server.address().port;
  };
  let otherRequests = 0;
  const other = await listen((_req, res) => { otherRequests++; res.end('{}'); });
  const baseURL = await listen((req, res) => {
    if (req.url.startsWith('/safe/')) {
      res.end(JSON.stringify({ data: [{ id: 'local' }] }));
      return;
    }
    res.writeHead(307, { location: req.url.startsWith('/local/') ? '/safe/models' : other });
    res.end();
  });
  const api = 'anthropic-messages';
  const apiKey = 'fixture';
  await assert.rejects(fetchApiModels({ api, apiKey, baseURL }));
  await assert.rejects(callCustomModel({ api, baseURL, model: 'sample' }, apiKey,
    { system: 'test', user: 'local-only' }));
  assert.equal(otherRequests, 0);
  const same = await fetchApiModels({ api, apiKey, baseURL: baseURL + '/local' });
  assert.deepEqual(same.models, ['local']);
});

test('research search: selected routes restrict both the query and credential reads', async (t) => {
  const hosts = {
    'api.bochaai.com': 'bocha', 'api.tavily.com': 'tavily',
    'api.search.brave.com': 'brave', 'api.exa.ai': 'exa',
  };
  const providers = Object.values(hosts);
  const hit = { title: 'Fixture', name: 'Fixture', url: 'https://fixture.invalid/result' };

  for (const [mode, outcome, expected, query = '合成检索'] of [
    ...providers.map((provider) => [provider, 'success', [provider]]),
    ['bocha', 'empty', ['bocha']],
    ['bocha', '503', ['bocha']],
    ['bocha', '503-no-alternate', ['bocha']],
    ['bocha', 'missing', []],
    ['bocha', 'abort', ['bocha']],
    ['bocha', 'already-aborted', []],
    ['tavily', 'redirect', ['tavily']],
    ['app-web', 'success', ['global']],
    ['auto', 'redirect', ['bocha', 'tavily']],
    ['auto', '503', ['bocha', 'tavily']],
    ['auto', 'empty', ['exa', 'tavily'], 'synthetic query'],
  ]) {
    await t.test(mode + ': ' + outcome, async (t) => {
      const db = new DatabaseSync(':memory:');
      t.after(() => db.close());
      db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
      // Missing keys must stay missing even if the host has a research environment override.
      if (outcome === 'missing' || outcome === '503-no-alternate') t.mock.property(process, 'env', {});
      const credentials = fakeCredentials();
      for (const provider of providers) {
        if (outcome === 'missing' && provider === mode) continue;
        if (outcome === '503-no-alternate' && provider !== mode) continue;
        credentials.map.set(searchKeyRef(provider), 'fixture-' + provider);
      }
      await updateResearchConfig({ db }, credentials, { searchMode: mode });
      const reads = [], requests = [], redirects = [];
      const resolve = credentials.resolve;
      credentials.resolve = (ref) => { reads.push(ref); return resolve(ref); };
      const controller = new AbortController();
      const web = { search: async ({ query }) => {
        requests.push(['global', query]);
        return { sources: [hit] };
      } };
      const runtime = await resolveResearchRuntime({
        store: { db }, credentials, signal: controller.signal,
        job: { target: { provider: 'fixture', model: 'fixture' } },
        get: (service) => ({ llm: {}, web })[service],
        fetchImpl: async (url, init) => {
          const dest = new URL(url);
          const provider = hosts[dest.hostname];
          redirects.push(init.redirect);
          requests.push([provider, init.body ? JSON.parse(init.body).query : dest.searchParams.get('q')]);
          if (outcome === 'abort') { controller.abort(); init.signal.throwIfAborted(); }
          if (outcome === 'redirect' && requests.length === 1) {
            return new Response(null, { status: 307, headers: { location: 'https://other.invalid/' } });
          }
          if (requests.length === 1 && outcome.startsWith('503')) return jsonResponse({ error: 'busy' }, 503);
          const rows = requests.length === 1 && outcome === 'empty' ? [] : [hit];
          return jsonResponse({ webPages: { value: rows }, web: { results: rows }, results: rows });
        },
      });
      if (outcome === 'already-aborted') controller.abort();
      const result = await runtime.search(query).catch((error) => ({ error }));
      assert.deepEqual(requests, expected.map((provider) => [provider, query]));
      // Auto catches provider errors, so assert outside the transport stub.
      assert.deepEqual(redirects, expected.filter(p => p !== 'global').map(() => 'manual'));
      const allowed = mode === 'app-web' ? [] : mode === 'auto' ? providers : [mode];
      assert.deepEqual(reads.sort(), allowed.map(searchKeyRef).sort());
      if (outcome.includes('abort')) assert.equal(result.error?.name, 'AbortError');
      else if (outcome === 'missing') assert.match(result.error?.message, /bocha/i);
      else if (mode !== 'auto' && outcome === 'redirect') assert.match(result.error?.message, /cross-origin/i);
      else if (mode !== 'auto' && outcome.startsWith('503')) assert.match(result.error?.message, /503/);
      else if (mode !== 'auto' && outcome === 'empty') assert.deepEqual(result.results, []);
      else assert.deepEqual(result.results.map((row) => row.url), [hit.url]);
    });
  }
});

test('research binding: restoring a different endpoint cannot authorize it with the current key', async (t) => {
  const b = 'https://b.invalid/v1', a = 'https://a.invalid/v1';
  const requests = [];
  const p = setupPlugin({ fetchImpl: async (url, init) => {
    requests.push({ origin: new URL(url).origin, own: new Headers(init.headers).get('authorization') === 'Bearer synthetic-A' });
    return jsonResponse({ data: [{ id: 'fixture' }] });
  } });
  t.after(p.dispose);
  const save = (baseURL, apiKey, id) => p.post('research.config.set', {
    modelMode: 'custom', upsertProfile: { id, baseURL, apiKey, model: 'fixture' },
  });
  const first = await save(b, 'synthetic-B');
  assert.equal(first.status, 200);
  const profileId = first.body.result.activeProfileId;
  const old = await p.post('backup.create');
  assert.equal(old.status, 200);
  assert.equal((await save(a, 'synthetic-A', profileId)).status, 200);
  const current = await p.post('backup.create');
  assert.equal((await p.post('settings.update', { researchWeb: false })).status, 200);
  assert.equal((await p.post('backup.restore', { name: old.body.result.name })).status, 200);
  assert.equal((await p.post('settings.get')).body.result.researchWeb, false);
  const blocked = await p.post('research.models', { profileId, baseURL: b });
  await p.post('research.test', { profileId, baseURL: b, model: 'fixture' });
  assert.deepEqual(requests, [], 'no request at all, not even an unauthenticated probe');
  assert.equal(blocked.status, 400);
  assert.match(blocked.body.error.message, /API Key/);
  assert.ok(!JSON.stringify(blocked.body).includes('synthetic'));
  const shown = (await p.post('research.config.get')).body.result.profiles[0];
  assert.equal(shown.hasKey, false);
  assert.equal(shown.requiresKeyConfirmation, true);
  assert.equal((await p.post('backup.restore', { name: current.body.result.name })).status, 200);
  assert.equal((await p.post('research.models', { profileId, baseURL: a })).status, 200);
  assert.deepEqual(requests, [{ origin: 'https://a.invalid', own: true }]);
});

test('research binding: tenant paths are distinct, canonical spellings match, and a rekey is explicit', async (t) => {
  const p = setupPlugin({ fetchImpl: async (url, init) => {
    requests.push([new URL(url).pathname, new Headers(init.headers).get('authorization') === 'Bearer synthetic-new']);
    return jsonResponse({ data: [{ id: 'sample' }] });
  } });
  t.after(p.dispose);
  const requests = [];
  const a = 'https://relay.invalid/tenant';
  const b = a + '-other';
  const upsert = (baseURL, apiKey) => p.post('research.config.set', {
    upsertProfile: { id: 'main', baseURL, apiKey, model: 'sample' },
  });
  assert.equal((await upsert(a, 'synthetic-old')).status, 200);
  const list = baseURL => p.post('research.models', { profileId: 'main', baseURL });
  for (const bad of [b, a + '/other', a + '?value=1', a + '#section']) {
    assert.equal((await list(bad)).status, 400);
    assert.equal((await upsert(bad)).status, 400);
  }
  assert.deepEqual(requests, []);
  assert.equal((await list('https://RELAY.invalid:443/tenant/')).status, 200);
  assert.equal((await upsert(b, 'synthetic-new')).status, 200);
  assert.equal((await list(b)).status, 200);
  assert.deepEqual(requests, [['/tenant/models', false], ['/tenant-other/models', true]]);
  assert.equal((await p.post('research.config.set', { deleteProfileId: 'main' })).status, 200);
  assert.equal(p.credentials.map.size, 0);
});

test('research binding: an unbound legacy key or a stale pairing never authorizes the primary, resumed or fallback route', async (t) => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const store = { db }, credentials = fakeCredentials();
  const profile = { id: 'saved', baseURL: 'https://service.invalid/v1', model: 'fixture' };
  const save = extra => updateResearchConfig(store, credentials, { upsertProfile: { ...profile, ...extra } });
  await save({});
  credentials.map.set(profileKeyRef(profile.id), 'synthetic-legacy');
  let requests = 0;
  const fetchImpl = async () => { requests++; return jsonResponse({ choices: [{ message: { content: 'OK' } }] }); };
  const prompt = { user: 'fixture' };
  const runtime = async (extra = {}) => resolveResearchRuntime({ store, credentials, get: () => ({}), fetchImpl, ...extra });
  await assert.rejects(async () => (await runtime()).llmCall(prompt), /API Key/);
  await updateResearchConfig(store, credentials, { modelMode: 'session' });
  await assert.rejects(async () => (await runtime({ job: { target: { provider: 'custom:saved', model: 'fixture' } } })).llmCall(prompt), /API Key/);
  await updateResearchConfig(store, credentials, {
    modelMode: 'app-provider', appProvider: { provider: 'app', model: 'unrelated' },
    fallbackModels: [{ provider: 'custom:saved' }, { provider: 'app', model: 'third' }],
  });
  const appCalls = [];
  const run = await runtime({ defaultCall: async (_llm, target) => {
    appCalls.push(target.model);
    throw Object.assign(new Error('busy'), { status: 503 });
  } });
  await assert.rejects(run.llmCall(prompt), /API Key/);
  assert.deepEqual(appCalls, ['unrelated']);
  assert.equal(requests, 0);
  await save({ apiKey: 'synthetic-confirmed' });
  assert.equal(await (await runtime()).llmCall(prompt), 'OK');
  credentials.map.set(profileKeyRef(profile.id), 'synthetic-replaced-externally');
  await assert.rejects(async () => (await runtime()).llmCall(prompt), /API Key/);
  assert.equal(requests, 1);
  const stored = db.prepare('SELECT value FROM meta').get().value;
  for (const value of credentials.map.values()) assert.ok(!stored.includes(value));
});

test('research binding: saved credentials stay under the selected base path across redirects', async (t) => {
  let location = '/tenant-other/models';
  const paths = [];
  const p = setupPlugin({ fetchImpl: async (url, init) => {
    assert.equal(init.redirect, 'manual');
    const path = new URL(url).pathname;
    paths.push(path);
    return path === '/tenant/models' ? new Response(null, { status: 307, headers: { location } }) : jsonResponse({ data: [{ id: 'local' }] });
  } });
  t.after(p.dispose);
  await p.post('research.config.set', { upsertProfile: { id: 'one', baseURL: 'https://relay.invalid/tenant', apiKey: 'synthetic' } });
  const list = () => p.post('research.models', { profileId: 'one' });
  const blocked = await list();
  assert.deepEqual(paths.splice(0), ['/tenant/models']);
  assert.notEqual(blocked.status, 200);
  location = '/tenant/local/models';
  assert.equal((await list()).status, 200);
  assert.deepEqual(paths, ['/tenant/models', '/tenant/local/models']);
});

test('research binding: a failed pairing write preserves the previous credential and its working route', async (t) => {
  const credentials = fakeCredentials();
  const calls = [];
  const p = setupPlugin({ credentials, fetchImpl: async (url, init) => {
    calls.push([new URL(url).host, new Headers(init.headers).get('authorization') === 'Bearer original-marker']);
    return jsonResponse({ data: [{ id: 'sample' }] });
  } });
  t.after(p.dispose);
  const save = (baseURL, apiKey) => p.post('research.config.set', { upsertProfile: { id: 'slot', baseURL, apiKey, model: 'fixture' } });
  assert.equal((await save('https://first.invalid', 'original-marker')).status, 200);
  const set = credentials.set;
  credentials.set = async (ref, value) => {
    if (ref !== profileKeyRef('slot')) throw new Error('fake-sensitive-diagnostic');
    await set(ref, value);
  };
  const failure = await save('https://second.invalid', 'replacement-marker');
  assert.notEqual(failure.status, 200);
  assert.ok(!JSON.stringify(failure.body).includes('fake-sensitive-diagnostic'));
  assert.equal((await p.post('research.models', { profileId: 'slot' })).status, 200);
  assert.deepEqual(calls, [['first.invalid', true]]);
});

test('research binding: a live runtime rechecks its route before model and native search calls; refusal is not failover', async (t) => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const store = { db }, credentials = fakeCredentials();
  const save = (baseURL, apiKey) => updateResearchConfig(store, credentials, {
    upsertProfile: { id: 'slot', baseURL, apiKey, model: 'fixture' },
    fallbackModels: [{ provider: 'app', model: 'other' }],
  });
  await save('https://relay.invalid/one', 'fixture-one');
  let probes = 0, fallback = 0;
  const make = () => resolveResearchRuntime({ store, credentials, get: () => ({}),
    fetchImpl: async () => { probes++; return new Response(null, { status: 302, headers: { location: '/other' } }); },
    defaultCall: async () => { fallback++; return 'not allowed'; },
  });
  const runtime = await make();
  await save('https://relay.invalid/two', 'fixture-two');
  await assert.rejects(runtime.llmCall({ user: 'fixture' }), /API Key/);
  await assert.rejects(runtime.search('fixture'), /API Key/);
  assert.equal(probes, 0);
  await assert.rejects((await make()).llmCall({ user: 'fixture' }), /redirect/i);
  assert.equal(probes, 1, 'a blocked POST redirect must not be retried on another provider');
  assert.equal(fallback, 0);
});

test('a new key equal to the selected model is rejected before any credential or settings write', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const profile = { id: 'local', baseURL: 'http://localhost:9000/v1', model: 'fixture' };
  const credentials = fakeCredentials();
  await updateResearchConfig(store, credentials, { upsertProfile: profile });
  const before = readResearchConfig(store);
  await assert.rejects(updateResearchConfig(store, credentials, {
    upsertProfile: { ...profile, apiKey: 'fixture' },
  }), { kind: 'invalid' });
  assert.equal(credentials.map.size, 0);
  assert.deepEqual(readResearchConfig(store), before);
});

test('research binding: explicit keyless routes still work, but an absent or unavailable keyed profile is not keyless', async (t) => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const store = { db }, credentials = fakeCredentials();
  const profile = { id: 'local', baseURL: 'http://localhost:9000/v1', model: 'fixture' };
  const save = extra => updateResearchConfig(store, credentials, { upsertProfile: { ...profile, ...extra } });
  const calls = [];
  const list = (profileId = profile.id) => listProfileModels({ store, credentials, params: { profileId, baseURL: profile.baseURL },
    fetchImpl: async (_url, init) => {
      calls.push(new Headers(init.headers).has('authorization'));
      return jsonResponse({ data: [{ id: 'fixture' }] });
    },
  });
  await save({});
  await list();
  // The exact collision with model "fixture" is rejected in the preceding test.
  await save({ apiKey: 'fixture-independent-key' });
  const resolve = credentials.resolve;
  credentials.resolve = async () => { throw new Error('synthetic-provider-error'); };
  await assert.rejects(list(), /API Key/);
  credentials.resolve = resolve;
  credentials.map.clear();
  await assert.rejects(list(), /API Key/);
  await assert.rejects(list('removed'), /API Key/);
  await save({ clearApiKey: true });
  await list();
  assert.deepEqual(calls, [false, false]);
});

test('research binding: validation, transport and provider diagnostics contain no profile secret or URL echo', async (t) => {
  let response;
  const p = setupPlugin({ fetchImpl: async () => response() });
  t.after(p.dispose);
  const profile = { id: 'slot', baseURL: 'https://clean.invalid/v1', model: 'fixture', apiKey: 'synthetic-value' };
  await p.post('research.config.set', { upsertProfile: profile });
  const echo = 'https://sensitive-user:sensitive-pass@clean.invalid/?creds=private-marker ' + [...p.credentials.map.values()].join(' ');
  const safe = (body) => {
    for (const sample of ['sensitive-user', 'sensitive-pass', 'private-marker', ...p.credentials.map.values()]) {
      assert.ok(!JSON.stringify(body).includes(sample));
    }
  };
  for (const baseURL of ['https://sensitive-user:sensitive-pass@clean.invalid', 'https://clean.invalid/?creds=private-marker']) {
    const bad = await p.post('research.config.set', { upsertProfile: { ...profile, baseURL } });
    assert.equal(bad.status, 400);
    safe(bad.body);
  }
  for (const method of ['research.models', 'research.test']) {
    response = () => jsonResponse({ error: { message: echo } }, 401);
    const refused = await p.post(method, { profileId: profile.id });
    safe(refused.body);
    assert.match(refused.body.error.message, /401/);
    response = () => { throw new Error(echo); };
    safe((await p.post(method, { profileId: profile.id })).body);
  }
  response = () => jsonResponse({ choices: [{ message: { content: echo } }] });
  safe((await p.post('research.test', { profileId: profile.id })).body);
});

test('research binding: a model ID cannot echo this request credential into the picker, SQLite, or its backup', async (t) => {
  const apiKey = 'synthetic-model-echo-47';
  const p = setupPlugin({ fetchImpl: async () => jsonResponse({ data: [
    { id: apiKey }, { name: 'Bearer ' + apiKey }, 'bearer ' + apiKey, 'prefix/' + apiKey, 'fixture',
  ] }) });
  t.after(p.dispose);
  const profile = { id: 'safe', baseURL: 'https://model.invalid/v1', model: 'fixture', apiKey };
  assert.equal((await p.post('research.config.set', { upsertProfile: profile })).status, 200);
  const listed = await p.post('research.models', { profileId: profile.id });
  assert.equal(listed.status, 200);
  const backup = await p.post('backup.create');
  assert.equal(backup.status, 200);
  const containsKey = file => {
    const db = new DatabaseSync(file, { readOnly: true });
    try {
      const { value } = db.prepare("SELECT value FROM meta WHERE key = 'research_config'").get();
      assert.deepEqual(JSON.parse(value).profiles.map(x => x.id), [profile.id]);
      return value.includes(apiKey);
    } finally { db.close(); }
  };
  assert.deepEqual({
    reply: JSON.stringify(listed.body).includes(apiKey),
    live: containsKey(p.file),
    backup: containsKey(path.join(path.dirname(p.file), 'backups', backup.body.result.name)),
  }, { reply: false, live: false, backup: false });
  assert.deepEqual(listed.body.result.models, ['fixture']);
  assert.deepEqual((await p.post('research.config.get')).body.result.profiles[0].models, ['fixture']);
});

test('model catalogs reject embedded header echoes but keep legitimate short-key substrings', async (t) => {
  const apiKey = 'fixture-echo-88194';
  const aliases = ['bearer ' + apiKey, 'BEARER  ' + apiKey, 'BEARER\t' + apiKey, 'prefix/' + apiKey, apiKey + ':suffix'];
  const p = setupPlugin({ fetchImpl: async () => jsonResponse({ data: [...aliases, 'clean'] }) });
  t.after(p.dispose);
  const base = { id: 'safe', baseURL: 'https://catalog.invalid', model: 'clean' };
  assert.equal((await p.post('research.config.set', { upsertProfile: { ...base, apiKey } })).status, 200);
  const list = await p.post('research.models', { profileId: base.id });
  const config = await p.post('research.config.get');
  assert.deepEqual(list.body.result.models, ['clean']);
  assert.deepEqual(config.body.result.profiles[0].models, ['clean']);
  for (const override of [{ model: apiKey }, { model: 'Bearer  ' + apiKey }, { model: apiKey, apiKey }]) {
    const rejected = await p.post('research.config.set', { upsertProfile: { ...base, ...override } });
    assert.equal(rejected.status, 400);
    assert.ok(!JSON.stringify(rejected.body).includes(apiKey));
  }
  const updated = await p.post('research.config.set', { upsertProfile: { ...base, models: [apiKey, ...aliases, 'real'] } });
  assert.deepEqual(updated.body.result.profiles[0].models, ['real']);
  const raw = new DatabaseSync(p.file, { readOnly: true });
  try {
    const { value } = raw.prepare("SELECT value FROM meta WHERE key = 'research_config'").get();
    assert.ok(!value.includes(apiKey));
  } finally { raw.close(); }
  const short = await fetchApiModels({ apiKey: 'local', baseURL: base.baseURL,
    fetchImpl: async () => jsonResponse({ data: ['local', 'bearer local', 'my-local-model'] }) });
  assert.deepEqual(short.models, ['my-local-model']);
});

test('saving a changed route clears its inherited catalog without silently switching protocol', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const credentials = fakeCredentials();
  const profile = { id: 'catalog', baseURL: 'https://one.invalid', model: 'm' };
  const save = async (patch) => (await updateResearchConfig(store, credentials,
    { upsertProfile: { ...profile, ...patch } })).profiles[0];
  await save({ api: 'openai-responses', models: ['one'], apiKey: 'fixture-first' });
  const renamed = await save({ name: 'renamed' });
  assert.equal(renamed.api, 'openai-responses');
  assert.deepEqual(renamed.models, ['one']);
  assert.deepEqual((await save({ apiKey: 'fixture-other' })).models, []);
  await save({ models: ['two'] });
  assert.deepEqual((await save({ api: 'anthropic-messages' })).models, []);
  await save({ models: ['three'] });
  assert.deepEqual((await save({ baseURL: 'https://two.invalid', apiKey: 'fixture-new' })).models, []);
});

test('draft model lookup never writes a different API or temporary credential into the saved catalog', async (t) => {
  const p = setupPlugin({ fetchImpl: async () => jsonResponse({ data: ['preview'] }) });
  t.after(p.dispose);
  const profile = { id: 'catalog', api: 'openai-responses', baseURL: 'https://one.invalid', model: 'm',
    models: ['saved'], apiKey: 'fixture-first' };
  assert.equal((await p.post('research.config.set', { upsertProfile: profile })).status, 200);
  for (const args of [{ api: 'anthropic-messages' }, { apiKey: 'fixture-other' }]) {
    const preview = await p.post('research.models', { profileId: profile.id, ...args });
    assert.deepEqual(preview.body.result.models, ['preview']);
    assert.deepEqual((await p.post('research.config.get')).body.result.profiles[0].models, ['saved']);
  }
});

test('delayed model discovery cannot restore old settings, deleted profiles or previous account models', async (t) => {
  for (const change of ['delete', 'move', 'rekey', 'settings', 'refresh']) await t.test(change, async (t) => {
    const started = Promise.withResolvers(), release = Promise.withResolvers();
    let n = 0;
    const p = setupPlugin({ fetchImpl: async () => {
      if (++n > 1) return jsonResponse({ data: ['newest'] });
      started.resolve();
      await release.promise;
      return jsonResponse({ data: ['stale'] });
    } });
    t.after(p.dispose);
    const profile = { id: 'catalog', baseURL: 'https://one.invalid', model: 'm', apiKey: 'fixture-first' };
    const save = async patch => assert.equal((await p.post('research.config.set', patch)).status, 200);
    const config = async () => (await p.post('research.config.get')).body.result;
    await save({ upsertProfile: profile });
    const list = () => p.post('research.models', { profileId: profile.id });
    const slow = list();
    await started.promise;
    if (change === 'delete') await save({ deleteProfileId: profile.id });
    if (change === 'move') await save({ upsertProfile: { ...profile, baseURL: 'https://two.invalid', apiKey: 'fixture-new' } });
    if (change === 'rekey') await save({ upsertProfile: { ...profile, apiKey: 'fixture-new' } });
    if (change === 'settings') await save({ modelMode: 'session', searchMode: 'app-web' });
    if (change === 'refresh') assert.deepEqual((await list()).body.result.models, ['newest']);
    const now = await config();
    release.resolve();
    const late = await slow;
    assert.deepEqual(await config(), now);
    assert.equal(late.status, 409);
    assert.ok(!JSON.stringify(late.body).includes('stale'));
  });
});

test('invalid model catalogs preserve cached choices; a real empty array clears them', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const profile = { id: 'list', baseURL: 'https://one.invalid', model: 'm', models: ['ok'] };
  await updateResearchConfig(store, undefined, { upsertProfile: profile });
  const list = body => listProfileModels({ store, params: { profileId: profile.id }, fetchImpl: async () => jsonResponse(body) });
  for (const body of [{ error: { message: 'rate limited' } }, {}, { data: 'bad' }, { data: [], error: 'retry' }]) {
    await assert.rejects(list(body), { kind: 'unavailable' });
    assert.deepEqual(readResearchConfig(store).profiles[0].models, ['ok']);
  }
  assert.deepEqual((await list({ data: [] })).models, []);
  assert.deepEqual(readResearchConfig(store).profiles[0].models, []);
});

test('late profile edits do not undo deletion, search settings, model choices or a credential rotation', async (t) => {
  for (const action of ['delete', 'settings', 'catalog', 'rekey']) await t.test(action, async t => {
    const store = new LearningStore(':memory:');
    t.after(() => store.close());
    const credentials = fakeCredentials();
    const save = patch => updateResearchConfig(store, credentials, patch);
    const profile = { id: 'list', baseURL: 'https://one.invalid', model: 'm', models: ['ok'], apiKey: 'original-test-key' };
    await save({ upsertProfile: profile });
    const started = Promise.withResolvers(), release = Promise.withResolvers();
    const resolve = credentials.resolve;
    credentials.resolve = async ref => {
      credentials.resolve = resolve;
      const value = await resolve(ref);
      started.resolve();
      await release.promise;
      return value;
    };
    const rename = save({ upsertProfile: { id: profile.id, baseURL: profile.baseURL, name: 'late' } });
    await started.promise;
    if (action === 'delete') await save({ deleteProfileId: profile.id });
    if (action === 'settings') await save({ searchMode: 'app-web' });
    if (action === 'catalog') await listProfileModels({ store, credentials, params: { profileId: profile.id },
      fetchImpl: async () => jsonResponse({ data: ['new'] }) });
    if (action === 'rekey') await save({ upsertProfile: { ...profile, apiKey: 'updated-test-key' } });
    const latest = readResearchConfig(store);
    release.resolve();
    await assert.rejects(rename, { kind: 'conflict' });
    assert.deepEqual(readResearchConfig(store), latest);
  });
});

test('profile edits validate the complete patch before writing credentials', async t => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const credentials = fakeCredentials();
  const profile = { id: 'list', baseURL: 'https://one.invalid', model: 'm', apiKey: 'original-test-key' };
  await updateResearchConfig(store, credentials, { upsertProfile: profile });
  const before = new Map(credentials.map);
  await assert.rejects(updateResearchConfig(store, credentials, {
    upsertProfile: { ...profile, apiKey: 'updated-test-key' }, activeProfileId: 'missing'
  }), { kind: 'not-found' });
  assert.ok([...before].every(([ref, value]) => credentials.map.get(ref) === value));
});

test('overlapping credential edits commit pairs in order and unblock following settings', async t => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  const credentials = fakeCredentials();
  const save = patch => updateResearchConfig(store, credentials, patch);
  const profile = { id: 'list', baseURL: 'https://one.invalid', model: 'm', apiKey: 'original-test-key' };
  const started = Promise.withResolvers(), release = Promise.withResolvers();
  const set = credentials.set;
  credentials.set = async (ref, value) => {
    credentials.set = set;
    await set(ref, value);
    started.resolve();
    await release.promise;
  };
  const first = save({ upsertProfile: profile });
  await started.promise;
  const second = save({ upsertProfile: { ...profile, apiKey: 'updated-test-key' } });
  const third = save({ searchMode: 'app-web' });
  release.resolve();
  await Promise.all([first, second, third]);
  assert.equal(readResearchConfig(store).searchMode, 'app-web');
  assert.equal((await describeResearchConfig(store, credentials)).profiles[0].hasKey, true);
  const result = await listProfileModels({ store, credentials, params: { profileId: profile.id },
    fetchImpl: async (_url, init) => {
      assert.ok(new Headers(init.headers).get('authorization') === 'Bearer updated-test-key');
      return jsonResponse({ data: ['new'] });
    } });
  assert.deepEqual(result.models, ['new']);
});

test('research binding: Gemini v1 and Anthropic gateway paths allow both listing and generation', async (t) => {
  const host = 'https://relay.invalid/tenant';
  const calls = [];
  const p = setupPlugin({ fetchImpl: async (url, init) => {
    const headers = new Headers(init.headers);
    const gem = headers.has('x-goog-api-key');
    const authorized = headers.get(gem ? 'x-goog-api-key' : 'x-api-key') === 'synthetic-route-check';
    calls.push([url, init.method, authorized]);
    if (init.method === 'GET') return jsonResponse(gem
      ? { models: [{ name: 'models/fixture' }] } : { data: [{ id: 'fixture' }] });
    return jsonResponse(gem ? { candidates: [{ content: { parts: [{ text: 'OK' }] } }] }
      : { content: [{ type: 'text', text: 'OK' }] });
  } });
  t.after(p.dispose);
  for (const [api, path, list, generate] of [
    ['google-generative-ai', '/v1/', '/v1/models?pageSize=200', '/v1/models/fixture:generateContent'],
    ['anthropic-messages', '', '/v1/models', '/v1/messages'],
    ['anthropic-messages', '/v1', '/v1/models', '/v1/messages'],
    ['anthropic-messages', '/v1/messages/', '/v1/models', '/v1/messages'],
  ]) {
    const profile = { id: 'slot', api, baseURL: host + path, model: 'fixture', apiKey: 'synthetic-route-check' };
    assert.equal((await p.post('research.config.set', { upsertProfile: profile })).status, 200);
    const listed = await p.post('research.models', { profileId: profile.id });
    assert.equal(listed.status, 200);
    assert.deepEqual(listed.body.result.models, ['fixture']);
    const tested = await p.post('research.test', { profileId: profile.id });
    assert.equal(tested.status, 200);
    assert.equal(tested.body.result.reply, 'OK');
    assert.deepEqual(calls.splice(0), [[host + list, 'GET', true], [host + generate, 'POST', true]]);
  }
});

test('runtime setup failure closes both the background job and the persisted research row', async (t) => {
  const credentials = fakeCredentials();
  const p = setupPlugin({ credentials, fetchImpl: async () => { throw Error('offline'); } });
  t.after(p.dispose);
  const saved = await p.post('research.config.set', {
    upsertProfile: { id: 'test', name: 'Test', api: 'openai-completions', baseURL: 'https://example.org/v1', model: 'fixture' },
    modelMode: 'custom',
  });
  assert.equal(saved.status, 200);
  credentials.resolve = async () => { throw Error('private diagnostic'); };
  const agent = { session: { id: 'sess-setup', header: {}, requestHeader: () => undefined }, options: {} };
  const result = await p.research.tool.execute({ action: 'start', topic: 'Topic' }, { agent });
  assert.equal((await p.started[0].hooks.done).status, 'failed');
  const store = new LearningStore(p.file);
  t.after(() => store.close());
  const job = store.getResearchJob({ id: result.job.id });
  assert.equal(job.status, 'failed');
  assert.ok(job.error && !job.error.includes('private diagnostic'));
});
