// Observe what DS Bot actually recalls. Its store, ranking and permission checks
// remain authoritative. This shadow never reads files, stores text or prompts a model.
const RECALL = 'ds-bot-memory-recall';
const MAX_IDS = 32;

function ownerKey(owner) {
  if (owner?.kind === 'bot' && owner.botId) return JSON.stringify(['bot', owner.botId]);
  if (owner?.kind === 'member' && owner.botId && owner.roomId) return JSON.stringify(['member', owner.roomId, owner.botId]);
  return undefined;
}

export function createCompanionMemoryShadow(team) {
  const active = new WeakMap();
  const highWater = new WeakMap();
  const stats = { turns: 0, turnsWithRecall: 0, recalled: 0, ignored: 0 };
  const ownerOf = (session) => {
    if (session?.header?.origin === 'subagent' || session?.header?.delegationDepth > 0) return undefined;
    const id = session?.header?.id ?? session?.id;
    try {
      const resolved = team.resolveOwner(id);
      return resolved.known ? ownerKey(resolved.owner) : undefined;
    } catch { return undefined; }
  };
  return {
    observe(session, event) {
      if (!session || typeof session !== 'object') return;
      if (event.type === 'turn/start') {
        const turn = event.data?.turn;
        if (Number.isSafeInteger(turn) && turn > (highWater.get(session) ?? 0)) {
          highWater.set(session, turn);
          active.delete(session);
          const owner = ownerOf(session);
          if (owner) active.set(session, { owner, turn, ids: new Set() });
        }
        return;
      }
      const current = active.get(session);
      if (!current) return;
      // Catch an ownership change observed between recall and completion even
      // if the original owner returns. Stream deltas do not use session/event.
      if (ownerOf(session) !== current.owner) {
        active.delete(session);
        stats.ignored++;
        return;
      }
      if (event.type === 'user/message') {
        const source = event.data?.source;
        if (source?.kind !== RECALL || source.form !== 'snapshot') return;
        if (!Array.isArray(source.ids) || source.ids.length > MAX_IDS) {
          stats.ignored++;
          return;
        }
        for (const id of source.ids) {
          if (current.ids.size >= MAX_IDS) break;
          if (typeof id === 'string' && id.length > 0 && id.length <= 160) current.ids.add(id);
        }
      } else if (event.type === 'turn/end' && event.data?.turn === current.turn) {
        active.delete(session);
        if (event.data.reason?.kind !== 'completed') return;
        stats.turns++;
        if (current.ids.size) stats.turnsWithRecall++;
        stats.recalled += current.ids.size;
      }
    },
    summary: () => ({ ...stats }),
  };
}
