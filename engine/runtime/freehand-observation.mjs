import { readFileSync } from 'node:fs';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';

export const OBSERVATION_ROUTE = '/api/firefly/observation';

function readPreference(file) {
  try {
    const record = JSON.parse(readFileSync(file, 'utf8'));
    return record?.version === 1 && record.enabled === true;
  } catch {
    return false;
  }
}

export function createObservation(file, supported) {
  let enabled = readPreference(file);
  let epoch = 0;
  let latest = null;
  let pendingWrite = Promise.resolve();

  return {
    admission() { return enabled && supported() ? epoch : undefined; },
    valid(admission) { return enabled && admission === epoch && supported(); },
    finish(admission, meter) {
      if (!this.valid(admission)) return;
      latest = {
        attempts: meter.attempts,
        elapsedMs: meter.modelElapsedMs,
        promptTokens: meter.lastObservedPromptTokens,
      };
    },
    async respond(request) {
      const reply = (data, status = 200) => Response.json(data, { status, headers: { 'cache-control': 'no-store' } });
      if (request.method === 'POST') {
        const params = await request.json().catch(() => null);
        if (typeof params?.enabled !== 'boolean') return reply({ ok: false }, 400);
        if (!supported()) return reply({ ok: false }, 409);
        const write = pendingWrite.then(async () => {
          if (params.enabled === enabled) return;
          await writeFileAtomic(file, JSON.stringify({ version: 1, enabled: params.enabled }) + '\n', { mode: 0o600 });
          enabled = params.enabled;
          epoch++;
          latest = null;
        });
        pendingWrite = write.catch(() => {});
        try { await write; } catch { return reply({ ok: false }, 500); }
      }
      const available = supported();
      return reply({ ok: true, available, enabled: available && enabled, latest: available && enabled ? latest : null });
    },
  };
}
