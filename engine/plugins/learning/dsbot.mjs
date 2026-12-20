import { isBotContext } from '../../runtime/bot-compatibility.mjs';

export { indexTeam, TeamIndex, teamFile } from '../../runtime/bot-compatibility.mjs';

/**
 * The learning owner a Session's mode is kept on: a Bot's chat follows the Bot, a member's
 * group Session follows the group, anything else is its own. A group's own Session is
 * 'relay': it gets nothing.
 */
export function learningOwner(team, sessionId) {
  // An invalid team snapshot cannot vouch for a plain conversation. Keep
  // learning and research unavailable until the owner can be resolved again.
  const resolved = team?.resolveOwner?.(sessionId);
  if (resolved && !resolved.known) return { kind: 'unknown', id: sessionId };
  const found = resolved ? resolved.owner : team?.ownerOf?.(sessionId);
  if (!found) return { kind: 'session', id: sessionId };
  if (found.kind === 'bot') return { kind: 'bot', id: found.botId };
  if (found.kind === 'task') return { kind: 'task', id: sessionId };
  if (found.kind === 'member') return { kind: 'room', id: found.roomId, botId: found.botId };
  return { kind: 'relay', id: found.roomId };
}

/** The key that groups a research job's Sessions: one research at a time per key. */
export function ownerKey(team, sessionId) {
  const owner = learningOwner(team, sessionId);
  if (owner.kind === 'unknown') return undefined;
  return owner.kind === 'relay' ? `room:${owner.id}` : `${owner.kind}:${owner.id}`;
}

// ds-bot's relays (source.kind 'bot', form 'relay'): which of their roles are the learner's
// own turn, per kind of Session (ds-bot 0.3.8 delivery.js headerFor). In a Bot's chat a
// request/reply/report is another Bot's errand; in a group the round ('room') and the
// answers to one's own post ('report') are the lesson.
const LEARNING_ROLES = {
  bot: new Set(['continue', 'resume']),
  room: new Set(['room', 'report', 'continue', 'resume']),
};

/**
 * Whether a turn bringing `messages` is one the learning mode applies to. A plain
 * conversation: anything but a scheduled reminder. A Bot's chat or a group: the user's own
 * messages and the relays above; never a reminder, a kickoff, a profile update, a goal or
 * another Bot's errand.
 */
export function learningTurn(ownerKind, messages) {
  if (!['session', 'bot', 'room'].includes(ownerKind)) return false;
  for (const message of messages ?? []) {
    if (message?.role !== 'user') continue;
    const source = message.source ?? { kind: 'user' };
    if (source.kind === 'schedule' || isBotContext(source)) continue;
    if (ownerKind === 'session') return true;
    if (source.kind === 'user') return true;
    if (source.kind === 'bot' && source.form === 'relay' && LEARNING_ROLES[ownerKind]?.has(source.role)) return true;
  }
  return false;
}
