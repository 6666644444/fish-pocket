import { readFileSync } from 'node:fs';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';

export const OBSERVATION_ROUTE = '/api/firefly/observation';

function readPreference(file) {
  try {
    const record = JSON.parse(readFileSync(file, 'utf8'));
    if (record?.version === 1) return { enabled: record.enabled === true, includeBots: record.includeBots === true };
  } catch {
    // Start disabled when the preference is missing or cannot be read.
  }
  return { enabled: false, includeBots: false };
}

export function createObservation(file, supported) {
  let preference = readPreference(file);
  let epoch = 0;
  let latest = null;
  let pendingWrite = Promise.resolve();

  const valid = (admission) => preference.enabled && admission === epoch && supported();
  return {
    admission() { return preference.enabled && supported() ? { epoch, includeBots: preference.includeBots } : null; },
    valid,
    finish(admission, kind, meter) {
      if (!valid(admission)) return;
      latest = {
        kind,
        attempts: meter.attempts,
        elapsedMs: meter.modelElapsedMs,
        promptTokens: meter.lastObservedPromptTokens,
      };
    },
    async respond(request) {
      const reply = (data, status = 200) => Response.json(data, { status, headers: { 'cache-control': 'no-store' } });
      if (request.method === 'POST') {
        const params = await request.json().catch(() => null);
        const fields = ['enabled', 'includeBots'];
        if (!params || typeof params !== 'object' || Array.isArray(params) || Object.keys(params).length === 0 ||
            Object.entries(params).some(([key, value]) => !fields.includes(key) || typeof value !== 'boolean')) {
          return reply({ ok: false }, 400);
        }
        if (!supported()) return reply({ ok: false }, 409);
        const write = pendingWrite.then(async () => {
          const next = { ...preference, ...params };
          if (next.enabled === preference.enabled && next.includeBots === preference.includeBots) return;
          await writeFileAtomic(file, JSON.stringify({ version: 1, ...next }) + '\n', { mode: 0o600 });
          preference = next;
          epoch++;
          latest = null;
        });
        pendingWrite = write.catch(() => {});
        try { await write; } catch { return reply({ ok: false }, 500); }
      }
      const available = supported();
      return reply({ ok: true, available, enabled: available && preference.enabled,
        includeBots: available && preference.includeBots, latest: available && preference.enabled ? latest : null });
    },
  };
}
