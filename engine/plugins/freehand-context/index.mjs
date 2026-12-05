import os from 'node:os';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { TeamIndex, teamFile } from '../../runtime/bot-compatibility.mjs';
import {
  admitContextTurn, contextCandidates, forgetContextTurn, hasContextDispatch, measureContextToolDispatch, settleContextTurn, stageContextEdit,
} from '../../runtime/freehand-context.mjs';

const turnSignals = new WeakMap();

const editContext = defineTool({
  name: 'edit_working_context',
  deferLoading: true,
  description: 'Inspect older large tool results. Shorten only redundant results or restore previously shortened results. Original history is retained. Use sparingly; shortening can invalidate a cached prefix.',
  parameters: {
    action: { type: 'string', enum: ['inspect', 'shorten', 'restore'], required: true },
    revision: { type: 'number', description: 'Revision returned by inspect, required for edits' },
    ids: { type: 'array', items: { type: 'string' }, description: 'Result message IDs returned by inspect' },
  },
  output: { schema: { type: 'json' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
  execute: (args, { agent, signal }) => {
    signal?.throwIfAborted();
    const session = agent.session;
    if (args.action === 'inspect') return contextCandidates(session);
    const turnSignal = turnSignals.get(agent);
    if (!turnSignal || turnSignal.aborted) return { staged: false, reason: 'A running conversation turn is required.' };
    return stageContextEdit(session, args, turnSignal);
  },
});

export default class FreehandContext {
  static inject = ['tools'];

  constructor(ctx, config = {}) {
    // Explicit development opt-in until provider and task-level comparisons pass.
    if (config.enabled !== true) return;
    const team = new TeamIndex(() => teamFile(process.env.DSH_HOME || os.homedir()));
    ctx.on('session/event', (session, event) => {
      if (event.type === 'turn/end') settleContextTurn(session, event.data);
    });
    ctx.on('tools/execute', (execution, next) => measureContextToolDispatch(execution.agent?.session, next));
    ctx.on('agent/pre-step', ({ agent, messages, signal, step }, next) => {
      if (step === 1) {
        turnSignals.delete(agent);
        forgetContextTurn(agent.session);
        if (messages.some((message) => message.source.kind === 'user') && !team.ownerOf(agent.session.id)) {
          turnSignals.set(agent, signal);
          admitContextTurn(agent.session, signal);
        }
      }
      return next();
    });
    ctx.effect(() => ctx.tools.register(editContext, {
      when: ({ agent }) => hasContextDispatch() && agent.session.header?.origin !== 'subagent'
        && !team.ownerOf(agent.session.id),
    }), 'freehand-context: context editor');
  }
}
