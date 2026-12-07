import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';

export const OBSERVATION_ROUTE = '/api/firefly/observation';
const MAX_EXCLUSIONS = 512;
const MAX_ACTIVE = 128;
const sessionKey = (id) => createHash('sha256').update('observation-session\0').update(id).digest('hex');

function readPreference(file) {
  try {
    const record = JSON.parse(readFileSync(file, 'utf8'));
    if (record?.version === 1) {
      const keys = record.excludedSessions ?? [];
      if (Array.isArray(keys) && keys.length <= MAX_EXCLUSIONS && keys.every((key) => typeof key === 'string' && /^[a-f0-9]{64}$/.test(key))) {
        return { enabled: record.enabled === true, includeBots: record.includeBots === true, excludedSessions: new Set(keys) };
      }
    }
  } catch {
    // Start disabled when the preference is missing or cannot be read.
  }
  return { enabled: false, includeBots: false, excludedSessions: new Set() };
}

export function createObservation(file, supported, ordinarySession) {
  let preference = readPreference(file);
  let latest = null;
  let pendingWrite = Promise.resolve();
  const active = new Map();

  const valid = (admission) => active.get(admission.key) === admission && supported();
  return {
    enabled() { return preference.enabled && supported(); },
    admission(id) {
      if (!preference.enabled || !supported()) return null;
      const key = sessionKey(id);
      active.delete(key);
      if (preference.excludedSessions.has(key)) return null;
      if (active.size === MAX_ACTIVE) active.delete(active.keys().next().value);
      const admission = { key, includeBots: preference.includeBots };
      active.set(key, admission);
      return admission;
    },
    valid,
    finish(admission, kind, meter) {
      if (!valid(admission)) return;
      active.delete(admission.key);
      if (!meter) return;
      latest = {
        key: admission.key,
        sample: { kind, attempts: meter.attempts, elapsedMs: meter.modelElapsedMs,
          promptTokens: meter.lastObservedPromptTokens },
      };
    },
    async respond(request) {
      const reply = (data, status = 200) => Response.json(data, { status, headers: { 'cache-control': 'no-store' } });
      const ids = new URL(request.url).searchParams.getAll('session');
      const id = ids[0];
      if (ids.length > 1 || (id !== undefined && !/^session-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(id))) {
        return reply({ ok: false }, 400);
      }
      if (id && !ordinarySession(id)) return reply({ ok: false }, 409);
      const key = id && sessionKey(id);
      if (request.method === 'POST') {
        if (request.headers.get('content-type')?.split(';', 1)[0]?.trim().toLowerCase() !== 'application/json') {
          return reply({ ok: false }, 415);
        }
        const params = await request.json().catch(() => null);
        const fields = key ? ['excluded'] : ['enabled', 'includeBots'];
        if (!params || typeof params !== 'object' || Array.isArray(params) || Object.keys(params).length === 0 ||
            Object.entries(params).some(([key, value]) => !fields.includes(key) || typeof value !== 'boolean')) {
          return reply({ ok: false }, 400);
        }
        if (!supported()) return reply({ ok: false }, 409);
        const write = pendingWrite.then(async () => {
          const next = { ...preference };
          if (key) {
            if (!ordinarySession(id)) return 409;
            if (preference.excludedSessions.has(key) === params.excluded) return;
            if (params.excluded && preference.excludedSessions.size >= MAX_EXCLUSIONS) return 409;
            next.excludedSessions = new Set(preference.excludedSessions);
            if (params.excluded) next.excludedSessions.add(key);
            else next.excludedSessions.delete(key);
          } else {
            Object.assign(next, params);
            if (next.enabled === preference.enabled && next.includeBots === preference.includeBots) return;
          }
          await writeFileAtomic(file, JSON.stringify({ version: 1, ...next, excludedSessions: [...next.excludedSessions] }) + '\n', { mode: 0o600 });
          preference = next;
          if (key) {
            active.delete(key);
            if (latest?.key === key) latest = null;
          } else {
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
        includeBots: available && preference.includeBots, latest: enabled ? latest?.sample ?? null : null });
    },
  };
}
