import { defineTool } from '@deepseek-ai/dsh-tools';
import { learningOwner } from './dsbot.mjs';
import { MODES, MODE_IDS } from './modes.mjs';
import { roomUserText } from '../../runtime/chat-plugin-support.mjs';

export function switchOwner(team, agent) {
  const session = agent?.session;
  if (!session?.id || session.header?.origin === 'subagent') return undefined;
  const owner = learningOwner(team, session.id);
  if (owner.kind === 'bot' || (owner.kind === 'room' && team.room(owner.id)?.admin === owner.botId)) return owner;
  return undefined;
}

/** A new learner message, including the user's lines in the current ds-bot group round. */
export function learnerCanSwitch(owner, messages) {
  if (!owner) return false;
  return messages.some((message) => {
    if (message.role !== 'user') return false;
    const source = message.source ?? { kind: 'user' };
    if (source.kind === 'user') return owner.kind === 'bot';
    if (owner.kind !== 'room' || source.kind !== 'bot' || source.form !== 'relay' || source.role !== 'room'
      || source.roomId !== owner.id || source.askedBy || source.resumed || source.deferred || source.retried) return false;
    const transcript = message.content?.[0]?.text;
    if (typeof transcript !== 'string') return false;
    return Boolean(roomUserText(source, transcript));
  });
}

export function learningModeTool(change) {
  return defineTool({
    name: 'learning_mode',
    description: "Switch the actual learning mode of this Bot chat or the group you lead. Use it yourself when the user's "
      + 'current message clearly asks to start a lesson, change the way you teach, begin a quiz, or stop learning. '
      + 'Choose the mode from what they ask. Once a lesson or quiz with an agreed endpoint is complete, you may close it '
      + 'with normal. A casual question or mention of studying is not a request to switch. Never ask the user to tap '
      + 'the menu when you can make the change here. Wait for a successful result before confirming the switch.',
    parameters: {
      mode: {
        type: 'string', enum: [...MODE_IDS, 'normal'], required: true,
        description: 'qa: teach or answer directly. socratic: guide with questions. quiz: test and grade. solve: rigorous step-by-step solving with Python verification. mastery: structured DAG mastery path. normal: end learning.',
      },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, { mode, changed }) => [{
        type: 'text',
        text: changed
          ? `Switched to ${MODES[mode]?.title ?? 'normal chat'} for this chat, effective in this reply.`
          : `Already in ${MODES[mode]?.title ?? 'normal chat'}.`,
      }],
    },
    execute: async ({ mode }, exec) => change(mode === 'normal' ? null : mode, exec),
  });
}
