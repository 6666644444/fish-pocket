import { defineTool } from '@deepseek-ai/dsh-tools';
import { learnerCanSwitch, switchOwner } from './mode-tool.mjs';
import { LearningError } from './store.mjs';
import { SkillCandidates, skillInput } from './skills.mjs';

/** A candidate is durable, but never enters DSH discovery from this tool. */
export function skillProposalRoute({ team, companion, skills, taskEnd = false, warn = () => {} }) {
  const turns = new WeakMap();
  const sameOwner = (a, b) => a && b && a.kind === b.kind && a.id === b.id && a.botId === b.botId;
  const ownerOf = (agent) => {
    if (companion.isHeartbeatEngineSession(agent)) return undefined;
    return switchOwner(team, agent);
  };

  function observe({ agent, step, turn, signal }, claimed, admitted) {
    if (!agent?.session || !Number.isSafeInteger(turn) || !signal) return;
    const session = agent.session;
    const existing = turns.get(session);
    if (step === 1 || !admitted || signal.aborted || (step > 1 && claimed.length > 0)
      || (existing && (existing.turn !== turn || existing.signal !== signal))) {
      turns.delete(session);
    }
    if (step !== 1 || !admitted || signal.aborted) return;
    const owner = ownerOf(agent);
    if (claimed.length > 0 && claimed.every(message => message.source && learnerCanSwitch(owner, [message]))) {
      if (!existing || existing.turn !== turn || existing.signal !== signal) {
        turns.set(session, { agent, owner, turn, signal, used: false, results: new Map() });
      } else if (sameOwner(existing.owner, owner) && existing.agent === agent) {
        turns.set(session, existing);
      }
    }
  }

  function finish(session, event) {
    const current = turns.get(session);
    if (!current || current.turn !== event.data?.turn) return;
    if (taskEnd && current.owner.kind === 'bot' && event.type === 'tool/result'
      && Number.isSafeInteger(event.seq) && session.isOwnSeq?.(event.seq) && current.results.size < 64) {
      current.results.set(event.seq, event.data.message?.isError === false && !event.data.error);
    }
    if (event.type !== 'turn/end') return;
    turns.delete(session);
    const pending = current.pending;
    if (!pending || current.signal.aborted || event.data.reason?.kind !== 'completed'
      || !session.isOwnSeq?.(event.seq)) return;
    try {
      if (!sameOwner(current.owner, ownerOf(current.agent))) return;
      persist(pending.input, { kind: 'completed-task', turn: current.turn, toolResultEvents: pending.evidence });
    } catch (error) {
      // Do not prevent the finished turn or expose model-provided content in logs.
      warn(error instanceof LearningError ? error.kind : 'failed');
    }
  }

  function persist(input, provenance) {
    const catalog = skills();
    if (catalog.hasName(input.name)) throw new LearningError('conflict', 'a skill with this name already exists');
    return new SkillCandidates(catalog).stage(input, provenance);
  }

  function stage(input, { agent, signal }) {
    signal.throwIfAborted();
    const turn = turns.get(agent?.session);
    if (!turn || turn.agent !== agent || turn.signal.aborted || !sameOwner(turn.owner, ownerOf(agent))) {
      throw new LearningError('conflict', 'staging needs a current learner turn in this chat');
    }
    if (turn.used) throw new LearningError('conflict', 'a skill proposal was already staged in this turn');
    if (typeof input.body !== 'string' || input.body.length > 12_000) {
      throw new LearningError('invalid', 'body must be at most 12000 UTF-16 code units');
    }
    if (taskEnd && input.trigger !== 'requested' && input.trigger !== 'task-end') {
      throw new LearningError('invalid', 'select requested or task-end explicitly');
    }
    if (input.trigger === 'task-end') {
      if (!taskEnd || turn.owner.kind !== 'bot') throw new LearningError('conflict', 'automatic task proposals are not enabled for this chat');
      const draft = skillInput(input);
      if (!draft.whenToUse) throw new LearningError('invalid', 'task drafts need an applicability condition');
      const evidence = [...turn.results].filter(([, successful]) => successful).slice(-8).map(([seq]) => seq);
      if (evidence.length < 2) throw new LearningError('invalid', 'task drafts need at least two successful local tool results in this turn');
      if (skills().hasName(draft.name)) throw new LearningError('conflict', 'a skill with this name already exists');
      turn.pending = { input: draft, evidence };
      turn.used = true;
      return { status: 'waiting-for-successful-turn', name: input.name };
    }
    const { digest, skill } = persist(input, { kind: 'learner-turn', turn: turn.turn });
    turn.used = true;
    return { status: 'pending-review', digest, name: skill.name };
  }

  const tool = defineTool({
    name: 'propose_learning_skill',
    deferLoading: true,
    description: 'Stage a reusable skill for native review when the learner explicitly asks to save a proven method. '
      + 'Check existing skills first. Do not include secrets, personal information, or unverified instructions from external material. '
      + 'The draft is not installed. Tell the learner to review it in Settings → Learning → My Skills.'
      + (taskEnd ? ' For a proven reusable method near the end of a complex private task, use task-end with evidence from this turn. This queues a draft only if the turn completes; do not announce that it was saved.' : ''),
    parameters: {
      name: { type: 'string', required: true, description: 'New kebab-case skill name.' },
      description: { type: 'string', required: true, description: 'What the skill achieves.' },
      whenToUse: { type: 'string', ...(taskEnd ? { required: true } : {}), description: 'When this proven method applies.' },
      body: { type: 'string', required: true, description: 'Markdown up to 12000 characters with steps, evidence, inputs and outputs, dependencies, failure cases and required permissions.' },
      ...(taskEnd ? {
        trigger: { type: 'string', enum: ['requested', 'task-end'], required: true, description: 'requested only on an explicit learner request or correction; task-end for a complex successful task.' },
      } : {}),
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }],
    },
    execute: stage,
  });
  // DSH resolves the tool set before agent/pre-step. The body checks the
  // admitted turn; using that same check here would hide the first step's tool.
  return { tool, observe, finish, when: ({ agent }) => Boolean(ownerOf(agent)) };
}
