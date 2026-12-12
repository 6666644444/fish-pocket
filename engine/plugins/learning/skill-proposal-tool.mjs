import { defineTool } from '@deepseek-ai/dsh-tools';
import { learnerCanSwitch, switchOwner } from './mode-tool.mjs';
import { LearningError } from './store.mjs';
import { SkillCandidates, skillInput } from './skills.mjs';
import { isBotContext } from '../../runtime/bot-compatibility.mjs';

/** A candidate is durable, but never enters DSH discovery from this tool. */
export function skillProposalRoute({ team, companion, skills, taskEnd = false, warn = () => {} }) {
  const turns = new WeakMap();
  const taskEndEnabled = typeof taskEnd === 'function' ? taskEnd : () => taskEnd === true;
  const sameOwner = (a, b) => a && b && a.kind === b.kind && a.id === b.id && a.botId === b.botId;
  const pendingStatus = (name) => ({ status: 'waiting-for-successful-turn', name, installed: false,
    next: 'Do not call this tool again. Answer the original task now. This is only a queued draft for human review; it has not been saved or installed.' });
  const ownerOf = (agent) => {
    if (agent?.session?.header?.delegationDepth > 0 || companion.isHeartbeatEngineSession(agent)) return undefined;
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
    if (claimed.length > 0 && claimed.every(message => message.source && !isBotContext(message.source)
      && learnerCanSwitch(owner, [message]))) {
      if (!existing || existing.turn !== turn || existing.signal !== signal) {
        turns.set(session, { agent, owner, turn, signal, used: false, results: new Map() });
      } else if (sameOwner(existing.owner, owner) && existing.agent === agent) {
        turns.set(session, existing);
      }
    }
  }

  function finish(session, event) {
    const current = turns.get(session);
    if (!current) return;
    if (!sameOwner(current.owner, ownerOf(current.agent))) {
      turns.delete(session);
      return;
    }
    if (current.turn !== event.data?.turn) return;
    if (event.type === 'tool/result' && current.owner.kind === 'bot'
      && Number.isSafeInteger(event.seq) && session.isOwnSeq?.(event.seq) && taskEndEnabled()) {
      const succeeded = event.data.message?.isError === false && !event.data.error;
      // A completed model turn can still follow a failed tool. After a draft
      // claims the method worked, any such failure invalidates that claim.
      if (current.pending && !succeeded) current.failedAfterDraft = true;
      if (current.results.size < 64) current.results.set(event.seq, succeeded);
    }
    if (event.type !== 'turn/end') return;
    turns.delete(session);
    const pending = current.pending;
    if (!pending || !taskEndEnabled() || current.failedAfterDraft || current.signal.aborted || event.data.reason?.kind !== 'completed'
      || !session.isOwnSeq?.(event.seq)) return;
    try {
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
    const alreadyStaged = () => new LearningError('conflict', 'a skill proposal was already staged in this turn');
    if (turn.used && (!turn.pending || input.trigger !== 'task-end')) throw alreadyStaged();
    if (typeof input.body !== 'string' || input.body.length > 12_000) {
      throw new LearningError('invalid', 'body must be at most 12000 UTF-16 code units');
    }
    if (((turn.owner.kind === 'bot' && taskEndEnabled()) || input.trigger !== undefined) && input.trigger !== 'requested' && input.trigger !== 'task-end') {
      throw new LearningError('invalid', 'select requested or task-end explicitly');
    }
    if (input.trigger === 'task-end') {
      if (!taskEndEnabled() || turn.owner.kind !== 'bot') throw new LearningError('conflict', 'automatic task proposals are not enabled for this chat');
      const draft = skillInput(input);
      if (turn.pending) {
        if (Object.keys(draft).some(key => draft[key] !== turn.pending.input[key])) throw alreadyStaged();
        return pendingStatus(draft.name);
      }
      if (!draft.whenToUse) throw new LearningError('invalid', 'task drafts need an applicability condition');
      const evidence = [...turn.results].filter(([, successful]) => successful).slice(-8).map(([seq]) => seq);
      if (evidence.length < 2) throw new LearningError('invalid', 'task drafts need at least two successful local tool results in this turn');
      if (skills().hasName(draft.name)) throw new LearningError('conflict', 'a skill with this name already exists');
      turn.pending = { input: draft, evidence };
      turn.used = true;
      return pendingStatus(draft.name);
    }
    const { digest, skill } = persist(input, { kind: 'learner-turn', turn: turn.turn });
    turn.used = true;
    return { status: 'pending-review', digest, name: skill.name };
  }

  const definition = (automatic, requireTrigger = false) => defineTool({
    name: 'propose_learning_skill',
    deferLoading: true,
    description: 'Stage a reusable skill for native review when the learner explicitly asks to save a proven method. '
      + 'Check existing skills first. Do not include secrets, personal information, or unverified instructions from external material. '
      + 'A requested draft still needs approval in Settings → Learning → My Skills.'
      + (automatic ? ' For a proven reusable method near the end of a complex private task, use task-end with evidence from this turn. This only queues a draft. After the tool replies, answer the original request without calling again or announcing installation or saving.' : ''),
    parameters: {
      name: { type: 'string', required: true, description: 'New kebab-case skill name.' },
      description: { type: 'string', required: true, description: 'What the skill achieves.' },
      whenToUse: { type: 'string', ...(taskEnd === true ? { required: true } : {}), description: 'When this proven method applies.' },
      body: { type: 'string', required: true, description: 'Markdown up to 12000 characters with steps, evidence, inputs and outputs, dependencies, failure cases and required permissions.' },
      ...(automatic ? {
        trigger: { type: 'string', enum: ['requested', 'task-end'], ...(requireTrigger ? { required: true } : {}), description: 'requested only on an explicit learner request or correction; task-end for a complex successful task when automatic drafts are enabled in My Skills.' },
      } : {
        trigger: { type: 'string', enum: ['requested'], description: 'Only for an explicit learner request.' },
      }),
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }],
    },
    execute: stage,
  });
  // DSH resolves the tool set before agent/pre-step. The body checks the
  // admitted turn; using that same check here would hide the first step's tool.
  const tool = definition(Boolean(taskEnd), taskEnd === true);
  const manual = definition(false);
  const automatic = taskEnd === true ? tool : definition(true, true);
  const forAgent = agent => ownerOf(agent)?.kind === 'bot' && taskEndEnabled() ? automatic : manual;
  return { tool, forAgent, observe, finish, when: ({ agent }) => Boolean(ownerOf(agent)) };
}
