// Heartbeat 2.3 keeps addedAt when only one permission changes. Separate epochs
// invalidate delayed work on OFF -> ON without interrupting the other permission.
// These are generation markers, not credentials or new authority.
import { createHash, randomUUID } from 'node:crypto';
import { lstatSync } from 'node:fs';
import path from 'node:path';
import { isDeepStrictEqual } from 'node:util';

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

// Guard only the bot-facing conditional RPC. The upstream remove endpoint also
// resets the home agent and is intentionally not called here. All checks through
// saveBindings are synchronous on the engine thread, not a cross-process lock.
const leaseFields = new Set(['sessionId', 'deliver', 'observe', 'addedAt',
  'fireflyDeliverEpoch', 'fireflyObserveEpoch', 'fireflyObserveFrom']);

export function removeHeartbeatIfCurrent({ guard, paths }, request, { loadBindings, saveBindings, vault }) {
  const { sessionId, expected, homeSessionId } = request;
  const nonempty = value => typeof value === 'string' && !!value.trim();
  if (!nonempty(sessionId) || !sessionId.startsWith('session-') || sessionId.length <= 8 ||
      expected?.sessionId !== sessionId || !nonempty(expected.addedAt) ||
      typeof expected.deliver !== 'boolean' || typeof expected.observe !== 'boolean' ||
      Object.keys(expected).some(key => !leaseFields.has(key))) return null;
  for (const key of ['fireflyDeliverEpoch', 'fireflyObserveEpoch']) {
    if (Object.hasOwn(expected, key) && !nonempty(expected[key])) return null;
  }
  if (Object.hasOwn(expected, 'fireflyObserveEpoch') !== Object.hasOwn(expected, 'fireflyObserveFrom')) return null;
  const floor = expected.fireflyObserveFrom;
  if (floor != null && (!Number.isSafeInteger(floor) || floor < 0)) return null;

  // Upstream homeSessionId() also returns null for corrupt state. Require actual
  // absence or a readable matching gate; don't let a missing key be regenerated.
  const gate = guard.assert(path.join(paths.dataDir, 'gate.json'));
  const file = lstatSync(gate, { throwIfNoEntry: false });
  if (file) {
    if (!file.isFile()) return null;
    const format = vault.containerKind(gate);
    if (format === 'v1' || (format === 'v2' && !lstatSync(guard.assert(vault.vaultKeyPath()), { throwIfNoEntry: false })?.isFile())) return null;
    const home = vault.loadJson(guard, gate)?.sessionId;
    if (!nonempty(home) || !home.startsWith('session-') || home.length <= 8 || home !== homeSessionId || home === sessionId) return null;
  } else if (homeSessionId !== null) return null;

  const data = loadBindings(guard, paths.settingsDir, true, true);
  const index = data.bindings.findIndex(row => row.sessionId === sessionId);
  if (index < 0 || !isDeepStrictEqual(data.bindings[index], expected)) return null;
  const [receipt] = data.bindings.splice(index, 1);
  saveBindings(guard, paths.settingsDir, data);
  return receipt;
}
