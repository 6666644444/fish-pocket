import { createHmac, timingSafeEqual } from 'node:crypto';

const domain = 'firefly.skill-candidate.v2\0';
// Leave room for base64 plus the envelope in the 1 MiB inbox record.
const maxPayloadBytes = 700 * 1024;
const isHexTag = (value) => typeof value === 'string' && value.length === 64 && /^[0-9a-f]+$/.test(value);
let authority;

// Installed only by the app's engine bootstrap, before loading Cordis plugins.
// The key is not a DSH setting or inherited environment variable.
export function installSkillCandidateAuthority(encodedKey) {
  if (authority !== undefined) throw new Error('skill candidate authority already configured');
  authority = createSkillCandidateAuthority(encodedKey);
}

export function skillCandidateAuthority() { return authority; }

export function createSkillCandidateAuthority(encodedKey) {
  const key = isHexTag(encodedKey) ? Buffer.from(encodedKey, 'hex') : undefined;
  const tag = (bytes) => createHmac('sha256', key).update(domain).update(bytes).digest();
  return Object.freeze({
    seal(payload) {
      if (!key) throw new Error('skill candidate signing key is unavailable');
      const bytes = Buffer.from(payload, 'utf8');
      if (bytes.length > maxPayloadBytes) throw new Error('skill candidate exceeds the signing limit');
      return JSON.stringify({ version: 2, payload: bytes.toString('base64'), tag: tag(bytes).toString('hex') });
    },
    open(record) {
      if (!key || record?.version !== 2 || typeof record.payload !== 'string'
        || record.payload.length > Math.ceil(maxPayloadBytes / 3) * 4 || !isHexTag(record.tag)) return undefined;
      const bytes = Buffer.from(record.payload, 'base64');
      if (!bytes.length || bytes.length > maxPayloadBytes || bytes.toString('base64') !== record.payload
        || !timingSafeEqual(tag(bytes), Buffer.from(record.tag, 'hex'))) return undefined;
      return bytes;
    },
  });
}
