import { isBotContext, roomUserText } from './bot-compatibility.mjs';

/** DS Bot's structured relay flag is necessary but not sufficient: it also marks resumes. */
export function freehandTurnMode(session, owner, messages, {
  measureBot = false, measureGroup = false, contextEdits = true,
} = {}) {
  if (session.header?.origin === 'subagent' || session.header?.delegationDepth > 0) return undefined;
  const directUser = ({ role, source }) => role === 'user' && source?.kind === 'user' && !isBotContext(source);
  if (!owner) return messages.some(directUser) ? (contextEdits ? 'edit' : 'meter') : undefined;
  if (owner.kind === 'bot') return measureBot && messages.some(directUser) ? 'meter' : undefined;
  if (owner.kind !== 'member' || !measureGroup) return undefined;
  const groupUser = ({ role, source, content }) => {
    if (role !== 'user' || source?.roomId !== owner.roomId || source.userOriginated !== true || isBotContext(source)
      || source.resumedUpstream || source.abandoned || source.work || source.batchKey || source.resultRef || source.taskId) return false;
    const text = content?.[0]?.text;
    return typeof text === 'string' && Boolean(roomUserText(source, text));
  };
  return messages.some(groupUser) ? 'meter' : undefined;
}
