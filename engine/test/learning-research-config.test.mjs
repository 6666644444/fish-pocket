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
import { TOOL } from '../plugins/learning/research-tool.mjs';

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
      const reads = [], requests = [];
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
          requests.push([provider, init.body ? JSON.parse(init.body).query : dest.searchParams.get('q')]);
          if (outcome === 'abort') { controller.abort(); init.signal.throwIfAborted(); }
          if (outcome === 'redirect') {
            assert.equal(init.redirect, 'manual');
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
      const allowed = mode === 'app-web' ? [] : mode === 'auto' ? providers : [mode];
      assert.deepEqual(reads.sort(), allowed.map(searchKeyRef).sort());
      if (outcome.includes('abort')) assert.equal(result.error?.name, 'AbortError');
      else if (outcome === 'missing') assert.match(result.error?.message, /bocha/i);
      else if (outcome === 'redirect') assert.match(result.error?.message, /cross-origin/i);
      else if (mode !== 'auto' && outcome.startsWith('503')) assert.match(result.error?.message, /503/);
      else if (mode !== 'auto' && outcome === 'empty') assert.deepEqual(result.results, []);
      else assert.deepEqual(result.results.map((row) => row.url), [hit.url]);
    });
  }
});
