import { createHash } from 'node:crypto';

// Keep route information out of the model request, session history, and UI.
// The adapter and runtime associate it with the exact prepared call by identity.
const routes = new WeakMap();
const snapshots = new WeakMap();

export function bindFreehandRoute(call, snapshot, model, revision) {
  const { provider, id, api, baseUrl } = model ?? {};
  if (snapshot && typeof snapshot === 'object' && [provider, id, api, baseUrl, revision].every((value) => typeof value === 'string' && value)) {
    // Kept in memory only: changes to credentials or configuration invalidate the
    // snapshot without reading secrets or trying to compare user accounts by name.
    let stamp = snapshots.get(snapshot);
    if (!stamp) {
      stamp = Symbol('prepared adapter configuration');
      snapshots.set(snapshot, stamp);
    }
    routes.set(call, Object.freeze({ snapshot: stamp, digest: createHash('sha256').update(JSON.stringify([provider, id, api, baseUrl, revision])).digest('hex') }));
  }
  return call;
}

export function carryFreehandRoute(call, source) {
  const route = routes.get(source);
  if (route) routes.set(call, route);
  return call;
}

export function preparedFreehandRoute(call) { return routes.get(call) ?? null; }
