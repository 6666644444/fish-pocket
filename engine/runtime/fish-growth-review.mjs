// User review is recorded in the upstream append-only event stream. Restoring
// names the exact withdrawal it cancels, so replay is independent of clock order.
const PREFIX = 'firefly-growth-review:';
const idPattern = /^[A-Za-z0-9._:-]{1,160}$/;
const validId = (id) => typeof id === 'string' && idPattern.test(id);
const pendingWrites = new Map();

export async function serializeGrowthReview(root, operation) {
  const previous = pendingWrites.get(root);
  const current = (previous ?? Promise.resolve()).catch(() => {}).then(operation);
  pendingWrites.set(root, current);
  try { return await current; }
  finally { if (pendingWrites.get(root) === current) pendingWrites.delete(root); }
}

export function reviewableGrowth(event) {
  return validId(event?.id) && typeof event.text === 'string' && event.text.trim() !== ''
    && (event.type === 'revise' || (event.type === 'utterance'
      && !event.flags?.includes('uncommitted') && !event.flags?.includes('selfmod')));
}

export function growthReviewState(events) {
  const withdrawals = new Map();
  const restored = new Map();
  for (const event of events) {
    if (event?.type !== 'meta' || event.source !== 'system' || !validId(event.id)
      || typeof event.text !== 'string' || !event.text.startsWith(PREFIX) || event.text.length > 420) continue;
    let record;
    try { record = JSON.parse(event.text.slice(PREFIX.length)); } catch { continue; }
    if (!validId(record?.target)) continue;
    if (record.action === 'withdraw') withdrawals.set(event.id, record.target);
    if (record.action === 'restore' && validId(record.withdrawal)) {
      if (!restored.has(record.withdrawal)) restored.set(record.withdrawal, new Set());
      restored.get(record.withdrawal).add(record.target);
    }
  }
  const active = new Map();
  for (const [marker, target] of withdrawals) {
    if (restored.get(marker)?.has(target)) continue;
    if (!active.has(target)) active.set(target, []);
    active.get(target).push(marker);
  }
  return active;
}

export function growthReviewMarker(events, { id, action, withdrawal } = {}) {
  const event = events.find((row) => row.id === id);
  if (!reviewableGrowth(event)) return { status: 404 };
  const active = growthReviewState(events).get(id) ?? [];
  if (action === 'withdraw') {
    if (active.length || events.some((row) => row.type === 'revise' && row.refs?.includes(id))) return { status: 409 };
    return { status: 200, text: PREFIX + JSON.stringify({ action, target: id }) };
  }
  if (action === 'restore') {
    if (!validId(withdrawal) || !active.includes(withdrawal)) return { status: 409 };
    return { status: 200, text: PREFIX + JSON.stringify({ action, target: id, withdrawal }) };
  }
  return { status: 400 };
}

export function growthReviewRows(events, beliefs = []) {
  const active = growthReviewState(events);
  const referenced = new Set(events.flatMap((row) => row.type === 'revise' && Array.isArray(row.refs) ? row.refs : []));
  const basisById = new Map(beliefs.map((row) => [row.id, row.basis]));
  return events.filter(reviewableGrowth).slice(-150).reverse().map((row) => ({
    id: row.id, text: row.text, at: row.ts, basis: row.basis ?? basisById.get(row.id) ?? [],
    references: Array.isArray(row.refs) ? row.refs.filter(validId) : [],
    withdrawals: active.get(row.id) ?? [], canWithdraw: !referenced.has(row.id),
  }));
}

// Use this before upstream derivation, never to rewrite the source log. Only
// native reviewable records can be masked, even if a marker names another ID.
export function applyGrowthReview(events) {
  const active = growthReviewState(events);
  return active.size ? events.filter((event) => !active.has(event?.id) || !reviewableGrowth(event)) : events;
}

export function recallGrowthEvents(events) {
  return applyGrowthReview(events).filter((event) => !(event.type === 'meta'
    && event.source === 'system' && event.text?.startsWith(PREFIX)));
}
