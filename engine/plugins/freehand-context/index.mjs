import os from 'node:os';
import path from 'node:path';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { TeamIndex, teamFile } from '../../runtime/bot-compatibility.mjs';
import { freehandTurnMode } from '../../runtime/freehand-admission.mjs';
import { createObservation, OBSERVATION_ROUTE } from '../../runtime/freehand-observation.mjs';
import { observeWorkspaceChanges, previewWorkspaceChanges } from '../../runtime/freehand-workspace.mjs';
import {
  activeContextTurnSignal, admitContextTurn, contextCandidates, contextTaskMeter, forgetContextTurn, hasContextDispatch,
  limitContextToolDispatch, measureContextToolDispatch, ownsLiveWorkspaceTurn, recheckContextTurnOwner, revokeContextOwnership,
  observeCardEvent, settleContextTurn, stageContextEdit, suggestContextToolTimeout,
} from '../../runtime/freehand-context.mjs';

const editContext = (ordinary) => defineTool({
  name: 'edit_working_context',
  deferLoading: true,
  description: 'Inspect older large tool results. Shorten redundant results, retain an exact middle excerpt in addition to the ends, or restore the original. Use sparingly; edits can invalidate a cached prefix.',
  parameters: {
    action: { type: 'string', enum: ['inspect', 'shorten', 'retain_excerpt', 'restore'], required: true },
    revision: { type: 'number', description: 'Revision returned by inspect, required for edits' },
    ids: { type: 'array', items: { type: 'string' }, description: 'Result message IDs returned by inspect' },
    excerpt: { type: 'string', description: 'For retain_excerpt only: one unique, verbatim middle excerpt, at most 2048 UTF-16 units' },
  },
  output: { schema: { type: 'json' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
  execute: (args, { agent, signal }) => {
    signal?.throwIfAborted();
    const session = agent.session;
    const turnSignal = activeContextTurnSignal(session);
    if (!turnSignal || !ordinary({ agent })) return { available: false, reason: 'A user-started conversation turn is required.' };
    if (args.action === 'inspect') return contextCandidates(session);
    return stageContextEdit(session, args, turnSignal);
  },
});

export default class FreehandContext {
  static inject = ['tools'];

  constructor(ctx, config = {}) {
    const development = config.enabled === true;
    const home = process.env.DSH_HOME || os.homedir();
    const team = new TeamIndex(() => teamFile(home));
    const observation = config.nativeObservation === true && createObservation(
      config.observationFile ?? path.join(home, 'firefly-observation.json'), () => !development && hasContextDispatch(), (id) => {
        const { known, owner } = team.resolveOwner(id);
        return known && !owner;
      });
    if (observation) ctx.inject(['connection'], (scope) => scope.effect(() => scope.connection.fetch.register({
      path: OBSERVATION_ROUTE,
      methods: ['GET', 'POST'],
      requestBody: 'buffered',
      fetch: (request) => observation.respond(request),
    }), 'firefly: local model observation'));
    if (!development && !observation) return;
    const observationTurns = new WeakMap();
    const measurement = { measureBot: config.measureBot === true, measureGroup: config.measureGroup === true,
      contextEdits: config.contextEdits !== false };
    const control = (name) => config[name] === undefined ? measurement.contextEdits : config[name] === true;
    const controls = { taskUsage: control('taskUsage'), toolTimeouts: control('toolTimeouts'), workspacePreview: control('workspacePreview') };
    if (config.experimentalRoutes !== undefined) controls.experimentalRoutes = new Set(
      (Array.isArray(config.experimentalRoutes) ? config.experimentalRoutes : []).filter((digest) =>
        typeof digest === 'string' && /^[a-f0-9]{64}$/.test(digest)));
    const limits = new Map(Object.entries(config.toolTimeoutsMs ?? {}).filter(([, ms]) =>
      Number.isSafeInteger(ms) && ms >= 100 && ms <= 600_000));
    const ordinary = ({ agent }) => {
      if (agent.session.header?.origin === 'subagent' || agent.session.header?.delegationDepth > 0) return false;
      const { known, owner } = team.resolveOwner(agent.session.id);
      return known && !owner;
    };
    const stillOwnedBy = (session, owner) => {
      const current = team.resolveOwner(session.id);
      if (!current.known) return false;
      if (!owner) return !current.owner;
      return current.owner?.kind === owner.kind && current.owner.botId === owner.botId && current.owner.roomId === owner.roomId;
    };
    ctx.on('session/event', (session, event) => {
      if (!development) {
        const active = observationTurns.get(session);
        if (!active) return;
        // A change observed between dispatch and the end of a turn must not
        // vanish if the session owner later returns to its previous value.
        if (!observation.valid(active.admission) || !stillOwnedBy(session, active.owner)) {
          observationTurns.delete(session);
          forgetContextTurn(session);
          observation.finish(active.admission);
          return;
        }
        if (active.turn === event.data?.turn && ['assistant/message', 'tool/call', 'tool/result'].includes(event.type)) {
          observeCardEvent(session, event);
        }
        if (event.type === 'turn/end' && active.turn === event.data?.turn) {
          observationTurns.delete(session);
          observation.finish(active.admission, active.kind, settleContextTurn(session, event.data));
        }
        return;
      }
      // Durable events can see a migration that reverses before the next
      // provider or tool call. Invalidate the live turn at that boundary too.
      recheckContextTurnOwner(session);
      if (event.type === 'workspace/changes' && ownsLiveWorkspaceTurn(session, event.data?.turn)
        && ordinary({ agent: { session } })) observeWorkspaceChanges(session, event);
      if (event.type !== 'turn/end') return;
      const meter = settleContextTurn(session, event.data);
      if (meter && config.logMetrics === true) {
        const owner = team.ownerOf(session.id);
        ctx.logger.info('freehand-turn %s %s', owner?.kind ?? 'conversation', JSON.stringify(meter));
      }
    });
    ctx.on('tools/execute', (execution, next) => measureContextToolDispatch(execution.agent?.session,
      () => limits.has(execution.name) && execution.agent && ordinary(execution) ? limitContextToolDispatch(execution, limits, next) : next()));
    ctx.on('agent/pre-step', ({ agent, messages, signal, turn, step }, next) => {
      if (step === 1) {
        if (!development) {
          forgetContextTurn(agent.session);
          const previous = observationTurns.get(agent.session);
          if (previous) observation.finish(previous.admission, previous.kind);
          observationTurns.delete(agent.session);
          if (!observation.enabled()) return next();
          const { known, owner } = team.resolveOwner(agent.session.id);
          const mode = known && freehandTurnMode(agent.session, owner, messages, { contextEdits: false, measureBot: true });
          if (mode === 'meter') {
            const admission = observation.admission(agent.session.id, owner?.kind === 'bot' ? turn : undefined);
            if (!admission) return next();
            if (owner && !admission.includeBots) {
              observation.finish(admission);
              return next();
            }
            admitContextTurn(agent.session, signal, turn, 'meter', undefined,
              () => observation.valid(admission) && stillOwnedBy(agent.session, owner),
              { observeRoute: (route, request) => observation.observeRoute(admission, route, request) });
            observationTurns.set(agent.session, { turn, admission, owner, kind: owner ? 'bot' : 'conversation' });
          }
          return next();
        }
        forgetContextTurn(agent.session);
        const { known, owner } = team.resolveOwner(agent.session.id);
        if (!known || owner) revokeContextOwnership(agent.session);
        const mode = known ? freehandTurnMode(agent.session, owner, messages, measurement) : undefined;
        if (mode) admitContextTurn(agent.session, signal, turn, mode, config.rates, () => {
          if (!owner) return ordinary({ agent });
          return stillOwnedBy(agent.session, owner);
        }, !owner ? controls : undefined);
      } else {
        recheckContextTurnOwner(agent.session);
      }
      return next();
    });
    if (!development) return;
    if (measurement.contextEdits) ctx.effect(() => ctx.tools.register(editContext(ordinary), {
      when: (scope) => hasContextDispatch() && ordinary(scope),
    }), 'freehand-context: context editor');
    if (controls.taskUsage === true) ctx.effect(() => ctx.tools.register(defineTool({
      name: 'track_task_usage',
      deferLoading: true,
      description: 'Track observed model and tool usage for a task across user turns in this live conversation. Start includes the current turn so far. Inspect reads totals; finish freezes them and excludes calls made after it. This is an estimate, not a spending limit or bill.',
      parameters: { action: { type: 'string', enum: ['start', 'inspect', 'finish'], required: true } },
      output: { schema: { type: 'json' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
      execute: ({ action }, { agent, signal }) => {
        signal?.throwIfAborted();
        if (!ordinary({ agent })) return { available: false, reason: 'No eligible turn.' };
        return contextTaskMeter(agent.session, action);
      },
    }), { when: (scope) => hasContextDispatch() && ordinary(scope) }), 'freehand-context: task usage window');
    if (controls.toolTimeouts === true && limits.size) ctx.effect(() => ctx.tools.register(defineTool({
      name: 'suggest_tool_timeout',
      deferLoading: true,
      description: 'Shorten the cooperative timeout for a configured tool in later tool batches of this user turn, starting at the next batch. Cannot extend a timeout or change permissions. Prefer the existing limit unless a shorter wait would help.',
      parameters: {
        tool: { type: 'string', enum: [...limits.keys()], required: true },
        timeoutMs: { type: 'number', description: 'Requested timeout in milliseconds, at least 100', required: true },
      },
      output: { schema: { type: 'json' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
      execute: (args, { agent, signal }) => {
        signal?.throwIfAborted();
        if (!ordinary({ agent })) return { applied: false, reason: 'No eligible turn.' };
        return suggestContextToolTimeout(agent.session, limits, args);
      },
    }), { when: (scope) => hasContextDispatch() && ordinary(scope) }),
    'freehand-context: tool timeout suggestions');
    if (controls.workspacePreview === true) ctx.inject?.(['workspaceChanges'], (scope) => {
      scope.effect(() => scope.tools.register(defineTool({
        name: 'preview_workspace_changes',
        deferLoading: true,
        description: 'List paths and line counts recorded during an earlier turn in this conversation. Changes can include concurrent edits. Review content in the host diff viewer.',
        parameters: { turn: { type: 'number', description: 'Turn to inspect; omit for the latest available turn' } },
        output: { schema: { type: 'json' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
        execute: (args, { agent, signal }) => {
          const turnSignal = activeContextTurnSignal(agent.session, 'workspacePreview');
          if (!turnSignal || !ordinary({ agent })) return { available: false, reason: 'A user-started conversation turn is required.' };
          return previewWorkspaceChanges(scope.workspaceChanges, agent.session, args, signal ? AbortSignal.any([signal, turnSignal]) : turnSignal);
        },
      }), { when: ordinary }), 'freehand-context: read-only workspace preview');
    });
  }
}
