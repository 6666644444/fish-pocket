import assert from 'node:assert/strict';
import { test } from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import AgentLoop from '@deepseek-ai/dsh-agent-loop';
import AgentService from '@deepseek-ai/dsh-agent';
import SessionService from '@deepseek-ai/dsh-session';
import SessionProjection from '@deepseek-ai/dsh-session-projection';
import SystemPrompt from '@deepseek-ai/dsh-system-prompt';
import ToolsService from '@deepseek-ai/dsh-tools';
import * as nativeExecutor from '@deepseek-ai/dsh-tool-executor-native';
import { LlmAdapter, LlmRuntime, createUserMessage } from '@deepseek-ai/dsh-llm';

const input = (rpcId, text) => createUserMessage({ source: { kind: 'user', rpcId }, content: [{ type: 'text', text }] });

test('the actual AgentLoop accepts steering into the same turn after streaming starts', { timeout: 10000 }, async (t) => {
  const ctx = new Context();
  const mounted = [];
  t.after(async () => { for (const fiber of mounted.reverse()) await fiber.dispose(); });
  const mount = async (plugin, config) => {
    const fiber = ctx.plugin(plugin, config);
    mounted.push(fiber);
    await fiber;
  };
  await mount(SessionProjection);
  await mount(SessionService);
  await mount(AgentService);
  await mount(SystemPrompt);
  await mount(ToolsService);
  await mount(nativeExecutor);
  await mount(LlmRuntime);
  const started = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const calls = [];
  await mount({ inject: ['llm'], apply(scope) {
    scope.llm.registerAdapter(['fixture'], new class extends LlmAdapter {
      async *stream(request) {
        calls.push(request.messages.filter((message) => message.source?.kind === 'user').map(({ source }) => source.rpcId));
        if (calls.length === 1) {
          yield { type: 'text-delta', index: 0, text: 'Tentative text' };
          started.resolve();
          await resume.promise;
        } else {
          yield { type: 'text-delta', index: 0, text: 'Response after steering' };
        }
        yield { type: 'finish', reason: { kind: 'stop' } };
      }
    }());
  } });
  await mount(AgentLoop, { agents: [] });
  const agent = await ctx.get('agentLoop').create('mini-app-probe', { provider: 'fixture', model: 'fixture', maxTokens: 256 }, { cwd: process.cwd() });
  const frames = [];
  const off = agent.ctx.on('agent/assistant-stream', ({ frame }) => frames.push(frame));
  t.after(off);
  agent.followup(input('own', 'Mini App request'));
  const deadline = AbortSignal.timeout(4000);
  try {
    await Promise.race([started.promise, new Promise((_, reject) => deadline.addEventListener('abort', () => reject(deadline.reason), { once: true }))]);
    assert.ok(frames.some(({ chunk }) => chunk?.text === 'Tentative text'));
    assert.equal(agent.session.snapshotEvents().some(({ type }) => type === 'turn/end'), false);
    agent.steer(input('later', 'An unrelated human input'));
  } finally {
    resume.resolve();
  }
  await agent.whenIdle();
  const events = agent.session.snapshotEvents();
  assert.deepEqual(calls, [['own'], ['own', 'later']]);
  assert.equal(events.filter(({ type }) => type === 'turn/start').length, 1);
  assert.equal(events.filter(({ type }) => type === 'turn/end').length, 1);
  assert.equal(events.find(({ type }) => type === 'turn/end').data.reason.kind, 'completed');
  const turns = events.filter(({ type }) => type === 'assistant/message').map(({ data }) => data.turn);
  assert.equal(turns.length, 2);
  assert.equal(turns[0], turns[1]);
  assert.deepEqual(events.filter(({ type, data }) => type === 'user/message' && data.source.kind === 'user')
    .map(({ data }) => data.source.rpcId), ['own', 'later']);
});
