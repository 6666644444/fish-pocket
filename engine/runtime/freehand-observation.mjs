import { readFileSync } from 'node:fs';
import { createHash, randomUUID } from 'node:crypto';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';

export const OBSERVATION_ROUTE = '/api/firefly/observation';
const MAX_EXCLUSIONS = 512;
const MAX_ROUTE_EXCLUSIONS = 128;
const MAX_ACTIVE = 128;
const digestPattern = /^[a-f0-9]{64}$/;
const uuidPattern = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const sessionKey = (id) => createHash('sha256').update('observation-session\0').update(id).digest('hex');
const isLabel = (value) => typeof value === 'string' && value.length > 0 && value.length <= 160 && !/[\u0000-\u001f\u007f]/u.test(value);
const publicRoute = ({ id, provider, model }) => ({ id, provider, model });

function readPreference(file) {
  try {
    const record = JSON.parse(readFileSync(file, 'utf8'));
    if (record?.version === 1) {
      const keys = record.excludedSessions ?? [];
      const routes = record.excludedRoutes ?? [];
      if (Array.isArray(keys) && keys.length <= MAX_EXCLUSIONS && keys.every((key) => typeof key === 'string' && digestPattern.test(key)) &&
          Array.isArray(routes) && routes.length <= MAX_ROUTE_EXCLUSIONS && routes.every((route) => route &&
            typeof route.digest === 'string' && digestPattern.test(route.digest) && typeof route.id === 'string' && uuidPattern.test(route.id) &&
            isLabel(route.provider) && isLabel(route.model))) {
        return { enabled: record.enabled === true, includeBots: record.includeBots === true, excludedSessions: new Set(keys),
          excludedRoutes: new Map(routes.map(({ digest, id, provider, model }) => [digest, { digest, id, provider, model }])) };
      }
    }
  } catch {
    // Start disabled when the preference is missing or cannot be read.
  }
  return { enabled: false, includeBots: false, excludedSessions: new Set(), excludedRoutes: new Map() };
}

// Fixed aggregate fields only. Never export requests, tool names, route
// labels, error bodies, timings of individual actions or user identifiers.
function timingReport(meter) {
  const tokens = field => {
    const value = meter.usage[field];
    return value.reportedAttempts === meter.attempts && Number.isSafeInteger(value.observed) ? value.observed : null;
  };
  const stages = {};
  for (const key of ['requestStartMs', 'firstOutputMs', 'firstTextMs', 'firstToolMs', 'viewStreamMs',
    'firstOutputWaitMs', 'acceptedViewStreamMs', 'acceptedViewLastDeltaMs', 'acceptedViewRequestMs', 'acceptedViewReasoningMs',
    'limitedViewRequestMs', 'limitedViewReasoningMs', 'limitedViewStreamMs', 'limitedViewLastDeltaMs',
    'limitedViewResultMs', 'callsAfterLimit',
    'viewCallMs', 'acceptedViewCallMs', 'viewReceiptMs', 'inlineMarkerMs', 'viewCalls', 'viewsAccepted', 'viewOverLimit']) {
    const value = meter.stages?.[key];
    if (Number.isSafeInteger(value) && value >= 0 && (!key.endsWith('Ms') || value <= meter.elapsedMs)) stages[key] = value;
  }
  return {
    ...stages, turnMs: meter.elapsedMs, modelMs: meter.modelElapsedMs, toolMs: meter.toolBatchElapsedMs,
    attempts: meter.attempts, repeated: meter.retries, failed: meter.failed,
    batches: meter.toolBatches, toolsRequested: meter.toolCallsRequested,
    inputTokens: tokens('inputTokens'), outputTokens: tokens('outputTokens'),
  };
}

export function createObservation(file, supported, ordinarySession) {
  let preference = readPreference(file);
  // Ephemeral join for native presentation timing. Never put a session ID,
  // a turn number, or the join itself in a copied report or persisted file.
  let window = randomUUID();
  const canJoin = () => preference.enabled && preference.includeBots
    && !preference.excludedSessions.size && !preference.excludedRoutes.size;
  let latest = null;
  let pendingWrite = Promise.resolve();
  const active = new Map();

  const valid = (admission) => active.get(admission.key) === admission && supported();
  return {
    enabled() { return preference.enabled && supported(); },
    admission(id, botTurn) {
      if (!preference.enabled || !supported()) return null;
      const key = sessionKey(id);
      active.delete(key);
      if (preference.excludedSessions.has(key)) return null;
      if (active.size === MAX_ACTIVE) active.delete(active.keys().next().value);
      const admission = { key, includeBots: preference.includeBots, digests: new Set(), unknown: false, route: null };
      if (canJoin() && Number.isSafeInteger(botTurn) && botTurn >= 0) {
        admission.window = window;
        admission.join = createHash('sha256').update([window, id, String(botTurn)].join('\0')).digest('base64');
      }
      active.set(key, admission);
      return admission;
    },
    valid,
    observeRoute(admission, route, { provider, model }) {
      if (!valid(admission)) return false;
      const digest = route?.digest;
      if (digest === undefined) admission.unknown = true;
      if (admission.snapshot && route?.snapshot !== admission.snapshot) admission.changedSnapshot = true;
      if (route?.snapshot) admission.snapshot = route.snapshot;
      // With an exclusion in effect, an unbound route cannot be distinguished from
      // the excluded one. Drop the entire sample rather than count part of a turn.
      if (preference.excludedRoutes.has(digest) || (admission.unknown && preference.excludedRoutes.size)) {
        active.delete(admission.key);
        return false;
      }
      if (digest !== undefined) admission.digests.add(digest);
      // No unbounded request history, even with a malformed provider loop.
      if (admission.digests.size > 16) {
        active.delete(admission.key);
        return false;
      }
      admission.route = !admission.unknown && !admission.changedSnapshot && admission.digests.size === 1 && isLabel(provider) && isLabel(model)
        ? { digest, provider, model } : null;
      return true;
    },
    finish(admission, kind, meter) {
      if (!valid(admission)) return;
      active.delete(admission.key);
      if (!meter) return;
      latest = {
        key: admission.key,
        join: kind === 'bot' && admission.window === window && (meter.stages?.viewReceiptMs != null
          || meter.stages?.inlineMarkerMs != null) ? admission.join : undefined,
        digests: admission.digests,
        unknown: admission.unknown,
        route: admission.route && { id: randomUUID(), ...admission.route },
        sample: { kind, attempts: meter.attempts, elapsedMs: meter.modelElapsedMs, timing: timingReport(meter),
          promptTokens: meter.lastObservedPromptTokens, cacheReadTokens: meter.lastCacheReadTokens,
          ...(meter.lastObservedPromptTokens > 0 && meter.lastCacheReadTokens != null
            && meter.lastCacheReadTokens <= meter.lastObservedPromptTokens
            ? { cacheHitPercent: Math.round(100 * meter.lastCacheReadTokens / meter.lastObservedPromptTokens) } : {}) },
      };
    },
    async respond(request) {
      const reply = (data, status = 200) => Response.json(data, { status, headers: { 'cache-control': 'no-store' } });
      const ids = new URL(request.url).searchParams.getAll('session');
      const id = ids[0];
      if (ids.length > 1 || (id !== undefined && (!id.startsWith('session-') || !uuidPattern.test(id.slice(8))))) {
        return reply({ ok: false }, 400);
      }
      if (id && !ordinarySession(id)) return reply({ ok: false }, 409);
      const key = id && sessionKey(id);
      if (request.method === 'POST') {
        if (request.headers.get('content-type')?.split(';', 1)[0]?.trim().toLowerCase() !== 'application/json') {
          return reply({ ok: false }, 415);
        }
        const params = await request.json().catch(() => null);
        const fields = key ? ['excluded'] : ['enabled', 'includeBots', 'excludeRoute', 'includeRoute'];
        const routeChange = params && (Object.hasOwn(params, 'excludeRoute') || Object.hasOwn(params, 'includeRoute'));
        if (!params || typeof params !== 'object' || Array.isArray(params) || Object.keys(params).length === 0 ||
            (routeChange && Object.keys(params).length !== 1) ||
            Object.entries(params).some(([field, value]) => !fields.includes(field) || (routeChange
              ? typeof value !== 'string' || !uuidPattern.test(value) : typeof value !== 'boolean'))) {
          return reply({ ok: false }, 400);
        }
        if (!supported()) return reply({ ok: false }, 409);
        const write = pendingWrite.then(async () => {
          const next = { ...preference };
          let newlyExcluded;
          if (key) {
            if (!ordinarySession(id)) return 409;
            if (preference.excludedSessions.has(key) === params.excluded) return;
            if (params.excluded && preference.excludedSessions.size >= MAX_EXCLUSIONS) return 409;
            next.excludedSessions = new Set(preference.excludedSessions);
            if (params.excluded) next.excludedSessions.add(key);
            else next.excludedSessions.delete(key);
          } else if (routeChange) {
            next.excludedRoutes = new Map(preference.excludedRoutes);
            if (params.excludeRoute) {
              const route = latest?.route;
              if (!route || route.id !== params.excludeRoute || !preference.enabled || next.excludedRoutes.size >= MAX_ROUTE_EXCLUSIONS) return 409;
              next.excludedRoutes.set(route.digest, route);
              newlyExcluded = route.digest;
            } else {
              const route = [...next.excludedRoutes.values()].find((value) => value.id === params.includeRoute);
              if (!route) return 409;
              next.excludedRoutes.delete(route.digest);
            }
          } else {
            Object.assign(next, params);
            if (next.enabled === preference.enabled && next.includeBots === preference.includeBots) return;
          }
          await writeFileAtomic(file, JSON.stringify({ version: 1, ...next, excludedSessions: [...next.excludedSessions],
            excludedRoutes: [...next.excludedRoutes.values()] }) + '\n', { mode: 0o600 });
          preference = next;
          window = randomUUID();
          if (latest) latest.join = undefined;
          if (key) {
            active.delete(key);
            if (latest?.key === key) latest = null;
          } else if (newlyExcluded) {
            for (const [id, admission] of active) {
              if (admission.unknown || admission.digests.has(newlyExcluded)) active.delete(id);
            }
            if (latest?.unknown || latest?.digests.has(newlyExcluded)) latest = null;
          } else if (!routeChange) {
            active.clear();
            latest = null;
          }
        });
        pendingWrite = write.catch(() => {});
        try {
          const status = await write;
          if (status) return reply({ ok: false }, status);
        } catch { return reply({ ok: false }, 500); }
      }
      const available = supported();
      const enabled = available && preference.enabled;
      if (key) return reply({ ok: true, available, enabled, excluded: preference.excludedSessions.has(key) });
      return reply({ ok: true, available, enabled,
        ...(available && canJoin() ? { displayWindow: window, displayMatch: latest?.join } : {}),
        includeBots: available && preference.includeBots,
        latest: enabled && latest ? { ...latest.sample, ...(latest.route && { route: publicRoute(latest.route) }) } : null,
        ...(available && preference.excludedRoutes.size && { excludedRoutes: [...preference.excludedRoutes.values()].map(publicRoute) }) });
    },
  };
}
