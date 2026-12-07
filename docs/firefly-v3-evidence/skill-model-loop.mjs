// Local, synthetic test only. Run from engine with Node 24.20.0 after npm install.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { installModuleRedirects } from '../../engine/runtime/module-redirects.mjs';
import { SkillCandidates, SkillFiles } from '../../engine/plugins/learning/skills.mjs';
import { installSkillCandidateAuthority } from '../../engine/runtime/skill-candidate-auth.mjs';
import { teamFile } from '../../engine/plugins/learning/dsbot.mjs';
import Learning from '../../engine/plugins/learning/index.mjs';

const requireEngine = createRequire(new URL('../../engine/package.json', import.meta.url));
const load = (name) => import(pathToFileURL(requireEngine.resolve(name)).href);
const dsh = (suffix) => load(`@deepseek-ai/dsh-${suffix}`);
const baseURL = new URL(process.env.FIREFLY_EVAL_API);
assert.equal(baseURL.hostname, '127.0.0.1', 'synthetic evaluation is local only');
assert.equal(baseURL.protocol, 'http:');
assert.equal(baseURL.pathname, '/v1');
const provider = 'firefly-local-probe';
const model = process.env.FIREFLY_EVAL_MODEL ?? 'qwen';
const timeoutMS = Number(process.env.FIREFLY_EVAL_TIMEOUT_MS ?? 90_000);
assert.ok(Number.isSafeInteger(timeoutMS) && timeoutMS >= 1_000 && timeoutMS <= 300_000);
const maxTokens = Number(process.env.FIREFLY_EVAL_MAX_TOKENS ?? 512);
assert.ok(Number.isSafeInteger(maxTokens) && maxTokens >= 128 && maxTokens <= 2048);
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-skill-model-'));
const file = path.join(root, 'learning', 'learning.db');
const skillsDir = path.join(root, 'skills');
const sessionId = 'synthetic-skill-model';
const team = teamFile(root);
fs.mkdirSync(path.dirname(team), { recursive: true });
fs.writeFileSync(team, JSON.stringify({ version: 9, bots: { probe: { id: 'probe', name: 'Probe', sessionId } }, rooms: {} }));
process.env.FIREFLY_EVAL_LOOPBACK = 'local-probe';
installModuleRedirects();
installSkillCandidateAuthority('12'.repeat(32)); // Synthetic fixture key; never used by the app.

const { Context } = await load('@deepseek-ai/cordis');
const { createUserMessage, LlmRuntime } = await dsh('llm');
const { defineTool, ToolsService } = await dsh('tools');
const { default: AgentLoop } = await dsh('agent-loop');
const { apply: nativeExecutor } = await dsh('tool-executor-native');
const { apply: providerAdapter } = await dsh('llm-pi-ai');
const ctx = new Context();
const mounted = [];
const use = async (plugin, config) => {
  const fiber = ctx.plugin(plugin, config);
  mounted.push(fiber);
  await fiber;
};
const scoped = (inject, apply) => ({ inject, apply });
const output = { schema: { type: 'json' }, render: (_, value) => [{ type: 'text', text: JSON.stringify(value) }] };
const input = [17, 42];
const started = Date.now();

try {
  await use((await dsh('session-projection')).default);
  await use((await dsh('session')).default);
  await use((await dsh('agent')).default);
  await use((await dsh('system-prompt')).default);
  await use(ToolsService);
  await use(scoped(['tools'], nativeExecutor));
  await use(LlmRuntime);
  await use(scoped(['llm'], (scope) => providerAdapter(scope, { providers: { get: () => ({ [provider]: {
    api: 'openai-completions', baseURL: baseURL.href, apiKeyEnv: 'FIREFLY_EVAL_LOOPBACK', models: [{ id: model, contextWindow: 8192 }],
  } }) } })));
  await use(AgentLoop, { agents: [] });
  // HTTP registration is inert; the production plugin's Agent hooks and tools are live.
  ctx.provide('connection', { fetch: { register: () => () => {} } });
  await use(Learning, { file, skillsDir, embedder: null, taskEndSkillProposals: true });
  await use(scoped(['tools'], (scope) => {
    scope.effect(() => scope.tools.register(defineTool({
      name: 'read_fixture_vertex', description: 'Read the ordinate of synthetic point 1 or 2.',
      parameters: { point: { type: 'integer', required: true } }, output,
      execute({ point }) { if (point !== 1 && point !== 2) throw new Error('Choose 1 or 2'); return { point, y: input[point - 1] }; },
    })));
  }));
  const agent = await ctx.get('agentLoop').create(sessionId, { provider, model, maxTokens }, { cwd: root });
  const inbox = new SkillCandidates(new SkillFiles(skillsDir));
  const queuedCounts = [];
  const stopRecording = agent.ctx.on('session/event', (session, event) => {
    if (session !== agent.session || event.type !== 'tool/result') return;
    const text = event.data.message.content[0]?.text;
    if (text?.includes('"status":"waiting-for-successful-turn"')) queuedCounts.push(inbox.list().items.length);
  });
  if (process.env.FIREFLY_EVAL_NARROW_TOOLS === '1') {
    agent.ctx.tools.restrict({ allow: ['read_fixture_vertex', 'propose_learning_skill'] });
  }
  const cancel = setTimeout(() => agent.cancel({ kind: 'user' }), timeoutMS);
  const prompt = process.env.FIREFLY_EVAL_PROMPT ?? 'Compare two measured points. Read point 1 and point 2 using read_fixture_vertex in two tool calls. Compute y2 minus y1. Then use propose_learning_skill with trigger task-end, name compare-checked-vertices, a description, whenToUse, and a concise reusable Markdown body. Finally tell me the difference.';
  agent.followup(createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text: prompt }] }));
  try { await agent.whenIdle(); } finally { clearTimeout(cancel); stopRecording(); }
  const events = agent.session.snapshotEvents();
  const drafts = inbox.list().items.map(({ digest }) => {
    const entry = inbox.preview(digest);
    const envelope = JSON.parse(fs.readFileSync(path.join(inbox.dir, `${digest}.json`), 'utf8'));
    const payload = JSON.parse(Buffer.from(envelope.payload, 'base64'));
    return { digest, skill: entry.skill, provenance: payload.provenance };
  });
  assert.equal(fs.existsSync(skillsDir), false, 'drafting must never publish a skill');
  assert.ok(queuedCounts.every((count) => count === 0), 'an accepted task-end draft must remain off disk until completion');
  if (drafts.some(({ provenance }) => provenance?.kind === 'completed-task')) {
    assert.ok(queuedCounts.length > 0, 'record the real pending-tool state before durable staging');
    assert.equal(events.findLast(({ type }) => type === 'turn/end')?.data.reason.kind, 'completed');
  }
  console.log(JSON.stringify({
    fixture: 'two synthetic vertices', model, prompt, narrowedTools: process.env.FIREFLY_EVAL_NARROW_TOOLS === '1', timeoutMS, maxTokens, elapsedMS: Date.now() - started, queuedCounts, drafts,
    events: events.filter(({ type }) => ['turn/start', 'turn/end', 'step/end', 'request/header', 'tool/call', 'tool/result', 'assistant/message'].includes(type)).map(({ type, seq, data }) => {
      if (type === 'request/header') return { type, seq, tools: data.header.tools?.map(({ name }) => name), maxTokens: data.header.maxTokens };
      if (type === 'assistant/message') return { type, seq, content: data.message.content, usage: data.usage };
      return { type, seq, data };
    }),
  }));
} finally {
  for (const fiber of mounted.reverse()) await fiber.dispose();
  fs.rmSync(root, { recursive: true, force: true });
}
