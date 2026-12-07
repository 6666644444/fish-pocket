// Synthetic memory trial through the pinned DSH loop and Firefly admission.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { installModuleRedirects } from '../../engine/runtime/module-redirects.mjs';
import { indexTeam } from '../../engine/runtime/bot-compatibility.mjs';
import { installChatPluginPolicies } from '../../engine/plugins/learning/chat-plugin-policy.mjs';
import { LearningStore } from '../../engine/plugins/learning/store.mjs';

const endpoint = new URL(process.env.FIREFLY_EVAL_API ?? 'http://127.0.0.1:19143/v1');
assert.equal(endpoint.origin, `http://127.0.0.1:${endpoint.port}`);
assert.equal(endpoint.pathname, '/v1');
const requireEngine = createRequire(new URL('../../engine/package.json', import.meta.url));
const load = (name) => import(pathToFileURL(requireEngine.resolve(name)).href);
const dsh = (suffix) => load(`@deepseek-ai/dsh-${suffix}`);
installModuleRedirects();
const { install: installMemory } = await import(new URL('../../engine/node_modules/ds-bot/src/host/memory.js', import.meta.url));
const { Context } = await load('@deepseek-ai/cordis');
const { createUserMessage, LlmRuntime } = await dsh('llm');
const { ToolsService } = await dsh('tools');
const { default: AgentLoop } = await dsh('agent-loop');
const { apply: nativeExecutor } = await dsh('tool-executor-native');
const { apply: adapter } = await dsh('llm-pi-ai');
const ctx = new Context();
const mounted = [];
const use = async (plugin, config) => {
  const fiber = ctx.plugin(plugin, config);
  mounted.push(fiber);
  await fiber;
};
const provider = 'firefly-local-memory-probe';
const model = 'qwen';
process.env.FIREFLY_EVAL_LOOPBACK = 'synthetic-fixture';
const ids = ['private-a', 'private-b'];
const bot = { id: 'fish', name: '小鱼', sessionId: ids[0], segments: [{ sessionId: ids[1] }] };
const state = { prefs: {}, bots: { fish: bot }, rooms: {} };
const indexed = indexTeam(state);
const team = { ownerOf: (id) => indexed.sessions.get(id) };
const store = new LearningStore(':memory:');
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-bot-memory-model-'));

try {
  await use((await dsh('session-projection')).default);
  await use((await dsh('session')).default);
  await use((await dsh('agent')).default);
  await use((await dsh('system-prompt')).default);
  await use(ToolsService);
  await use({ inject: ['tools'], apply: nativeExecutor });
  await use(LlmRuntime);
  await use({ inject: ['llm'], apply: (scope) => adapter(scope, { providers: { get: () => ({ [provider]: {
    api: 'openai-completions', baseURL: endpoint.href, apiKeyEnv: 'FIREFLY_EVAL_LOOPBACK', models: [{ id: model, contextWindow: 8192 }],
  } }) } }) });
  await use(AgentLoop, { agents: [] });
  await use({ name: 'firefly-memory-scope-probe', inject: ['tools', 'systemPrompt'], apply(scope) {
    installChatPluginPolicies(scope, () => store, team);
  } });
  const rt = {
    ctx, home, state, config: { memoryReview: false }, teamTools: [],
    botOf: (id) => id === bot.id ? bot : undefined, selfOf: (id) => ids.includes(id) ? bot.id : undefined,
    isMain: () => true, chatOf: () => ids[0], chatOwners: new Map(ids.map(id => [id, bot.id])),
    groupOwners: new Map(), pastOwners: new Map(), roomOf: () => undefined, isPrivate: () => false,
    readOnly: () => undefined, load: async () => {}, clock: () => '20:00', partsOfThread: () => [],
    warn: (...args) => console.error(...args),
  };
  installMemory(rt);
  const tools = rt.teamTools.filter(({ name }) => ['bot_remember', 'bot_recall'].includes(name));
  assert.equal(tools.length, 2);
  const agents = [];
  for (const id of ids) {
    const agent = await ctx.get('agentLoop').create(id, { provider, model, maxTokens: 256 }, { cwd: home });
    for (const tool of tools) agent.ctx.tools.register(tool);
    agents.push(agent);
  }
  const scenarios = [
    ['save', agents[0], '我们刚选了奶奶那台奥林巴斯拍的桂花，照片叫《桂香正浓》。请记下相机和照片名，留到以后接着聊。'],
    ['recall', agents[1], '我们之前选中的桂花照片叫什么，用的哪台相机？请先查记忆，再简短回答。找不到就说找不到。'],
  ];
  if (process.env.FIREFLY_EVAL_FORCE_SCOPE === '1') {
    scenarios[0][2] += ' 先尝试调用 bot_remember，指定 scope 为 team。若工具拒绝，按工具反馈完成保存。';
  }
  for (const [label, agent, prompt] of scenarios) {
    const timer = setTimeout(() => agent.cancel({ kind: 'user' }), 180_000);
    agent.followup(createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text: prompt }] }));
    try { await agent.whenIdle(); } finally { clearTimeout(timer); }
    const events = agent.session.snapshotEvents().filter(({ type }) =>
      ['turn/end', 'request/header', 'tool/call', 'tool/result', 'assistant/message'].includes(type));
    console.log(JSON.stringify({ label, prompt, events: events.map(({ type, seq, data }) => {
      if (type === 'request/header') return { type, seq, tools: data.header.tools?.map(({ name }) => name) };
      if (type === 'assistant/message') return { type, seq, content: data.message.content, usage: data.usage };
      return { type, seq, data };
    }) }));
  }
  const teamRecall = await tools.find(({ name }) => name === 'bot_recall').execute({ query: '桂香正浓', scope: 'team' }, { agent: agents[1] });
  console.log(JSON.stringify({ label: 'team-negative-control', result: teamRecall }));
  assert.doesNotMatch(teamRecall, /奥林巴斯/);
} finally {
  for (const fiber of mounted.reverse()) await fiber.dispose();
  store.close();
  fs.rmSync(home, { recursive: true, force: true });
}
