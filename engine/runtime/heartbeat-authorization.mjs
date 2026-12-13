// Heartbeat 2.3 keeps addedAt when only one permission changes. Separate epochs
// invalidate delayed work on OFF -> ON without interrupting the other permission.
// These are generation markers, not credentials or new authority.
import { createHash, randomUUID } from 'node:crypto';

export function heartbeatGrant(row, permission) {
  if (row?.[permission] !== true || typeof row.addedAt !== 'string' || !row.addedAt) return null;
  const epoch = permission === 'deliver' ? row.fireflyDeliverEpoch : row.fireflyObserveEpoch;
  if (epoch !== undefined && (typeof epoch !== 'string' || !epoch)) return null;
  const stamp = createHash('sha256').update(JSON.stringify([row.sessionId, row.addedAt, permission, epoch])).digest('base64url');
  return (epoch ? '2:' : '1:') + stamp;
}

export function activeHeartbeatGrant(rows, id, permission) {
  if (!Array.isArray(rows)) return null;
  const hits = rows.filter(row => row?.sessionId === id);
  return hits.length === 1 ? heartbeatGrant(hits[0], permission) : null;
}

export function trackHeartbeatGrants(row, previous, readSeq) {
  if (row.deliver && !previous?.deliver) row.fireflyDeliverEpoch = randomUUID();
  if (row.observe && !previous?.observe) {
    row.fireflyObserveEpoch = randomUUID();
    row.fireflyObserveFrom = null;
    try {
      const seq = readSeq?.();
      if (Number.isSafeInteger(seq) && seq >= 0) row.fireflyObserveFrom = seq;
    } catch { /* cold session: start at the first live boundary, never from an old cursor */ }
  }
}

// A partial rollback of cursors.json must never move a permission's lower
// bound backwards. Re-anchor a cold grant at the first trustworthy snapshot.
export function heartbeatCursor(ledger, row, count) {
  const valid = n => Number.isSafeInteger(n) && n >= 0;
  const cursor = ledger.sessions[row.sessionId];
  const previous = valid(cursor) ? cursor : 0;
  const saved = ledger.epochs?.[row.sessionId];
  const epoch = row.fireflyObserveEpoch;
  const floor = row.fireflyObserveFrom;
  if (!heartbeatGrant(row, 'observe')) return null;
  if (!epoch) return saved === undefined && floor === undefined ? previous : null;
  if (floor !== null && !valid(floor)) return null;
  const checkpoint = saved?.epoch === epoch && valid(saved.seq) ? saved.seq : null;
  return Math.max(previous, floor ?? checkpoint ?? count, checkpoint ?? 0);
}
