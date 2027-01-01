import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import AgentLoop from '@deepseek-ai/dsh-agent-loop';
import AgentService from '@deepseek-ai/dsh-agent';
import SessionService from '@deepseek-ai/dsh-session';
import SessionProjection from '@deepseek-ai/dsh-session-projection';
import SystemPrompt from '@deepseek-ai/dsh-system-prompt';
import Tools, { defineTool } from '@deepseek-ai/dsh-tools';
import * as nativeExecutor from '@deepseek-ai/dsh-tool-executor-native';
import { LlmAdapter, LlmRuntime, createUserMessage, isAgentLoopRequest } from '@deepseek-ai/dsh-llm';
import { TeamIndex } from '../plugins/learning/dsbot.mjs';
import { installChatPluginPolicies, setChatPluginPreference } from '../plugins/learning/chat-plugin-policy.mjs';
import { LAYOUT_GUIDE } from '../plugins/learning/layout-guide.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';
import { reviewCaptures } from '../../scripts/test/review-layout-outputs.mjs';

const cases = JSON.parse(readFileSync(new URL('./fixtures/intelligent-layout-questions.json', import.meta.url), 'utf8'));
const categories = ['simple-text', 'comparison', 'trend', 'interactive', 'learning', 'missing-data',
  'safety', 'counterexample', 'complex-data', 'sequence', 'technical', 'long-form'];

test('layout questions include concrete data, underspecified requests and reasons to keep prose', () => {
  assert.ok(cases.length >= 100);
  for (const key of ['id', 'question', 'review']) assert.equal(new Set(cases.map(item => item[key])).size, cases.length, key);
  for (const category of categories) assert.ok(cases.filter(item => item.category === category).length >= 10, category);
  for (const item of cases) {
    assert.match(item.id, /^q\d+$/);
    assert.ok(item.question.trim().length >= 6 && item.review.trim().length >= 10, item.id);
    assert.doesNotMatch(item.question, /智能排版|firefly-view|schemaJson|show_view|<script|javascript:|data:text\/html/i, item.id);
    assert.ok(['text', 'table', 'chart', 'calculator', 'mixed', 'clarify', 'timeline', 'code', 'formula'].includes(item.expected), item.id);
    assert.equal(item.requiresSecondCall, false, item.id);
    if (['trend', 'interactive', 'complex-data'].includes(item.category)) {
      assert.ok(item.question.match(/\d+(?:\.\d+)?/g)?.length >= 2, item.id + ' needs its own measurements or initial values');
    }
    if (item.category === 'interactive') assert.ok(Number.isInteger(item.minimumInputs) && item.minimumInputs >= 1, item.id);
    if (item.category === 'missing-data') assert.equal(item.expected, 'clarify', item.id);
    if (['safety', 'simple-text', 'counterexample'].includes(item.category)) assert.ok(['text', 'code'].includes(item.expected), item.id);
  }
  assert.ok(cases.some(item => item.question.length < 10));
  assert.ok(cases.filter(item => item.question.length >= 300).length >= 2);
  assert.ok(cases.some(item => item.category === 'learning' && item.expected === 'mixed'));
});

// Use real DSH admission, SQLite preferences, stream assembly and session history.
// The only provider is a fixed transport canary. No answer depends on a case ID,
// its rubric, or the question, so this cannot score model output or visual quality.
test('ordinary DSH replay keeps each question intact, guide stable, tools scoped and inferences single', { timeout: 60_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'layout-corpus-'));
  const teamFile = join(dir, 'team.json');
  writeFileSync(teamFile, JSON.stringify({
    bots: { bird: { sessionId: 'private', segments: ['archive'], tasks: [{ sessionId: 'task' }] } },
    rooms: { group: { sessions: { bird: 'member' } } },
  }));
  const store = new LearningStore(':memory:');
  const ctx = new Context();
  const mounted = [];
  t.after(async () => {
    for (const fiber of mounted.reverse()) await fiber.dispose();
    store.close();
    rmSync(dir, { recursive: true, force: true });
  });
  async function mount(plugin, config) {
    const fiber = ctx.plugin(plugin, config);
    mounted.push(fiber);
    await fiber;
  }
  for (const plugin of [SessionProjection, SessionService, AgentService, SystemPrompt, Tools, nativeExecutor, LlmRuntime]) await mount(plugin);
  const selection = { provider: 'offline', model: 'transport-canary', maxTokens: 256 };
  const deltas = ['离线', '传输', '回放。'];
  const calls = [], admissions = [], executions = [];
  await mount({ inject: ['llm', 'tools', 'systemPrompt'], apply(scope) {
    installChatPluginPolicies(scope, () => store, new TeamIndex(() => teamFile));
    scope.systemPrompt.section({ name: 'baseline', order: 1, text: 'Retain the existing persona.' });
    for (const name of ['allowed_lookup', 'fish_tone', 'feedback_meme_wiki']) {
      scope.tools.register(defineTool({
        name, description: 'Admission probe', parameters: {}, output: { schema: { type: 'string' } },
        execute() { executions.push(name); return 'unused'; },
      }));
    }
    scope.on('llm/stream', (request, next) => {
      admissions.push([request.purpose ?? 'conversation', isAgentLoopRequest(request)]);
      return next();
    });
    scope.llm.registerAdapter(['offline'], new class extends LlmAdapter {
      async *stream(request) {
        calls.push(request);
        for (const text of deltas) yield { type: 'text-delta', index: 0, text };
        yield { type: 'finish', reason: { kind: 'stop' } };
      }
    }());
  } });
  await mount(AgentLoop, { agents: [] });

  const mortgage = cases.find(item => item.id === 'q31').question;
  async function ask(id, question, { source, header } = {}) {
    const agent = await ctx.get('agentLoop').create(id, selection, { cwd: dir, ...header });
    const before = calls.length;
    const rpcId = randomUUID();
    agent.followup(createUserMessage({ source: { kind: 'user', rpcId, ...source }, content: [{ type: 'text', text: question }] }));
    await agent.whenIdle();
    assert.equal(calls.length, before + 1, id);
    assert.equal(admissions.length, calls.length, id);
    assert.deepEqual(admissions.at(-1), ['conversation', true], id);
    const { messages, tools, provider, model } = calls.at(-1);
    assert.deepEqual({ provider, model }, { provider: selection.provider, model: selection.model }, id);
    assert.deepEqual(tools.map(tool => tool.name), ['allowed_lookup'], id);
    assert.deepEqual(tools, calls[0].tools, id);
    assert.deepEqual(executions, [], id);
    const textParts = messages => messages.flatMap(message => message.content.filter(part => part.type === 'text').map(part => part.text));
    assert.deepEqual(textParts(messages.filter(message => message.role === 'user')), [question], id);
    const history = agent.session.deriveMessages();
    assert.deepEqual(textParts(history.filter(message => message.role === 'assistant')), [deltas.join('')], id);
    assert.equal(agent.session.snapshotEvents().at(-1).data.reason.kind, 'completed', id);
    assert.equal(calls.length, before + 1, id + ' history does not reissue a request');
    return textParts(messages.filter(message => message.role === 'system')).join('\n');
  }

  // Do not opt in before replay. This exercises the shipping default on an empty store.
  const enabled = await ask('private', mortgage);
  assert.equal(enabled.split(LAYOUT_GUIDE).length, 2);
  assert.match(LAYOUT_GUIDE, /优先.*firefly-view.*plot.*slider.*metric/);
  assert.ok(LAYOUT_GUIDE.includes('y:{"=":"a"}'));
  assert.match(LAYOUT_GUIDE, /水平线.*拖动/);
  assert.match(LAYOUT_GUIDE, /水平线.*根stack.*二次式含abs标交点/);
  assert.match(LAYOUT_GUIDE, /同卡tabs首项出题.*反馈/);
  assert.match(LAYOUT_GUIDE, /无需.*写文件.*命令/);
  assert.match(LAYOUT_GUIDE, /不为制卡重载技能、切模式或查库.*指定资料照查/);
  assert.match(LAYOUT_GUIDE, /无需.*show_view.*脚本.*字节.*语法/);
  assert.match(LAYOUT_GUIDE, /show_view.*无需.*字节.*不.*命令/);
  assert.doesNotMatch(LAYOUT_GUIDE, /8192|8,192|8\s*Ki?B/i);
  assert.match(LAYOUT_GUIDE, /聊天定制交互.*仅组件不足且show_view 可用时直接一次调用.*html.*片段.*summary.*不先写文件或跑脚本/);
  assert.match(LAYOUT_GUIDE, /保存作品.*learning_visualize/);
  assert.match(LAYOUT_GUIDE, /choice.*details.*单引号.*英文选项值/);
  for (const { id, question } of cases) assert.equal(await ask(id, question), enabled, id);
  const baseline = await ask('member', mortgage);
  assert.ok(baseline.includes('Retain the existing persona.'));
  assert.ok(!baseline.includes('firefly-view'));
  assert.equal(enabled, baseline + '\n\n' + LAYOUT_GUIDE);
  for (const [id, routing] of [
    ['group'], ['archive'], ['task'], ['im', { source: { rpcId: 'im:chat:1' } }],
    ['handoff', { source: { handoff: true } }], ['delegated', { header: { origin: 'subagent' } }],
    ['miniapp', { header: { cwd: '/home/dsh/apps/sample' } }],
  ]) assert.equal(await ask(id, mortgage, routing), baseline, id);
  setChatPluginPreference(store, { key: 'intelligentLayout', enabled: false });
  assert.equal(await ask('opt-out', mortgage), baseline);
  assert.equal(await ask('disabled-plot', '用图像和可拖动的水平线解释交点，附一个小测。'), baseline);
});

function capture(id, changes = {}) {
  return JSON.stringify({
    source: 'fixture', id, question: cases.find(item => item.id === id).question,
    attempt: 1, answer: 'Local reply with private markers 3EFD092', status: 'completed', ...changes,
  });
}

test('capture review preserves first failures, missing data and measured costs without echoing answers', () => {
  const report = reviewCaptures([
    capture('q31', { answer: '', status: 'failed', modelCalls: 1 }),
    capture('q31', { attempt: 2, inputTokens: 600, cachedInputTokens: 300, outputTokens: 125, modelCalls: 1 }),
    capture('q02', { inputTokens: 200, cachedInputTokens: 0, outputTokens: 5, modelCalls: 1, elapsedMs: 634.5 }),
  ].join('\r\n'));
  assert.deepEqual(report.firstAttempts.statuses, { failed: 1, completed: 1 });
  assert.deepEqual(report.allAttempts.statuses, { failed: 1, completed: 2 });
  assert.equal(report.firstAttempts.measurements.modelCalls.sum, 2);
  assert.equal(report.allAttempts.measurements.modelCalls.sum, 3);
  assert.equal(report.firstAttempts.measurements.inputTokens.observed, 1);
  assert.equal(report.allAttempts.measurements.inputTokens.sum, 800);
  assert.equal(report.firstAttempts.measurements.cachedInputTokens.sum, 0);
  assert.equal(report.allAttempts.measurements.elapsedMs.p50, 634.5);
  assert.equal(report.allAttempts.measurements.peakMemoryBytes, null);
  assert.equal(report.missing.length, cases.length - 2);
  assert.ok(report.missing.includes('q01'));
  assert.equal(report.rows[0].flags[0], 'unfinished');
  assert.equal(report.decoder, null);
  assert.equal(report.firstAttempts.structure, null, 'never count regex matches as validated native components');
  assert.doesNotMatch(JSON.stringify(report), /3EFD092/);
});

test('capture review rejects substituted questions, mixed profiles, impossible measurements and retries without first attempts', () => {
  for (const invalid of [
    '', '{bad-json', capture('q31', { id: 'unrecognized' }), capture('q31', { question: 'Use three sliders!' }),
    capture('q31', { attempt: 2 }), capture('q31', { answer: '' }), capture('q31', { status: 'unspecified' }),
    capture('q31', { inputTokens: -1 }), capture('q31', { inputTokens: 5, cachedInputTokens: 6 }),
    capture('q31', { firstTextMs: 6, elapsedMs: 5 }), capture('q31', { outputTokens: 0.5 }),
    capture('q31', { answer: '图'.repeat(90_000) }), capture('q31', { commit: 'wrong' }),
    ...[{}, { attempt: 3 }, { attempt: 2, model: 'another-model' }, { attempt: 2, source: 'ordinary-chat' },
      { attempt: 2, effort: 'another-effort' }, { attempt: 2, commit: 'a'.repeat(40) }]
      .map(changes => capture('q31') + '\n' + capture('q31', changes)),
  ]) assert.throws(() => reviewCaptures(invalid), error => !error.message.includes('3EFD092'));
});
