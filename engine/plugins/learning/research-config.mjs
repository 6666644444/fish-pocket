// Deep Research dedicated API & search configuration:
// - Lets the user configure and hot-switch multiple custom LLM API profiles (OpenAI-compatible,
//   OpenAI Responses, Anthropic Messages, Google Gemini) or pick any already-configured app
//   provider/model, directly inside Settings → 学习 → 深度研究.
// - Fetches real model lists from each API's `/models` endpoint and tests connectivity.
// - Stores only non-secret config in SQLite `meta` (`research_config`); API keys live exclusively
//   in the host credential service, separate from restorable learning data.
// - Provides a reliable search pipeline for Deep Research: dedicated Search APIs (Bocha, Tavily,
//   Brave, Exa), native search against the configured research API itself (working even when
//   resumed from settings), global app search, and an improved keyless fallback with relevance
//   verification to reject anti-bot decoy pages.
import crypto from 'node:crypto';
import { credentialRef } from '@deepseek-ai/dsh-credentials';
import { planNative, parseBing, parseDuckDuckGo } from 'ds-bot/web-search';
import { LearningError, RESEARCH_MODES } from './store.mjs';
import { transientModelError } from './research.mjs';

const META_KEY = 'research_config';
const PROFILE_ID_RE = /^[a-z0-9_]{1,32}$/;
const DEFAULT_REPORT_TOKEN_LIMIT = 32_768;
const validReportTokenLimit = (limit) => Number.isInteger(limit) && limit >= 1_000 && limit <= 384_000;

export const RESEARCH_MODEL_MODES = ['session', 'app-provider', 'custom'];
export const RESEARCH_APIS = ['openai-completions', 'openai-responses', 'anthropic-messages', 'google-generative-ai'];
export const RESEARCH_SEARCH_MODES = ['auto', 'app-web', 'bocha', 'tavily', 'brave', 'exa'];
export const SEARCH_API_PROVIDERS = ['bocha', 'tavily', 'brave', 'exa'];

const BROWSER_UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const CJK_RE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;

export function profileKeyRef(profileId) {
  const clean = String(profileId ?? '').trim().toLowerCase();
  if (!PROFILE_ID_RE.test(clean)) throw new LearningError('invalid', 'invalid research profile id');
  return `FIREFLY_RESEARCH_PROFILE_${clean.toUpperCase()}_KEY`;
}

export function searchKeyRef(provider) {
  const clean = String(provider ?? '').trim().toLowerCase();
  if (!SEARCH_API_PROVIDERS.includes(clean)) throw new LearningError('invalid', `unsupported search provider: ${provider}`);
  return `FIREFLY_RESEARCH_SEARCH_${clean.toUpperCase()}_KEY`;
}

function defaultConfig() {
  return {
    modelMode: 'session',
    appProvider: null,
    activeProfileId: null,
    profiles: [],
    fallbackModels: [],
    searchMode: 'auto',
    clarifyBeforeRun: false,
    defaultMode: 'report',
    reportTokenLimit: DEFAULT_REPORT_TOKEN_LIMIT,
  };
}

function cleanHttpUrl(value) {
  const raw = String(value ?? '').trim().replace(/\/+$/, '');
  if (!raw) throw new LearningError('invalid', 'baseURL is required');
  let parsed;
  try { parsed = new URL(raw); } catch {
    throw new LearningError('invalid', 'baseURL must be a valid http(s) URL');
  }
  if (/[?#]/.test(raw)) throw new LearningError('invalid', 'The research base URL cannot contain a query or fragment.');
  if (parsed.username || parsed.password) throw new LearningError('invalid', 'Use the dedicated API key field');
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new LearningError('invalid', 'baseURL must start with http:// or https://');
  }
  return raw;
}

function normalizeProfile(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const id = String(raw.id ?? '').trim().toLowerCase();
  if (!PROFILE_ID_RE.test(id)) return null;
  // Only legacy profiles without a protocol may use the original default.
  const api = raw.api ?? 'openai-completions';
  if (!RESEARCH_APIS.includes(api)) return null;
  if (typeof raw.baseURL !== 'string') return null;
  const baseURL = cleanHttpUrl(raw.baseURL);
  const name = String(raw.name ?? '').trim().slice(0, 80) || new URL(baseURL).host;
  const model = String(raw.model ?? '').trim().slice(0, 200);
  const models = Array.isArray(raw.models)
    ? [...new Set(raw.models.map((m) => String(m ?? '').trim()).filter(Boolean))].slice(0, 500)
    : [];
  return { id, name, api, baseURL, model, models, ...(raw.requiresStoredKey === true ? { requiresStoredKey: true } : {}) };
}

function normalizeFallbackModels(values, profiles) {
  const seen = new Set();
  const output = [];
  for (const entry of Array.isArray(values) ? values : []) {
    const provider = typeof entry?.provider === 'string' ? entry.provider.trim() : '';
    const model = typeof entry?.model === 'string' ? entry.model.trim() : '';
    if (!provider || provider.length > 200 || model.length > 200) continue;
    const custom = provider.startsWith('custom:');
    if (custom ? !profiles.some(({ id }) => provider === `custom:${id}`) : !model) continue;
    const key = JSON.stringify([provider, custom ? '' : model]);
    if (seen.has(key)) continue;
    seen.add(key);
    output.push({ provider, model: custom ? '' : model });
    if (output.length === 8) break;
  }
  return output;
}

// Keep quarantined records out of public API results. A settings edit unrelated
// to the broken route must not erase it or implicitly activate a different model.
const quarantined = new WeakMap();

function storedConfig(store) {
  return store.db.prepare('SELECT value FROM meta WHERE key = ?').get(META_KEY)?.value;
}

export function readResearchConfig(store) {
  return decodeResearchConfig(storedConfig(store));
}

function decodeResearchConfig(value) {
  if (!value) return defaultConfig();
  let parsed;
  try { parsed = JSON.parse(value); } catch { return defaultConfig(); }
  const profiles = [];
  const rejected = [];
  for (const record of Array.isArray(parsed?.profiles) ? parsed.profiles : []) {
    let profile;
    try { profile = normalizeProfile(record); }
    catch { /* isolate malformed legacy data without logging URLs or keys */ }
    if (!profile || profiles.some((item) => item.id === profile.id)) rejected.push(record);
    else profiles.push(profile);
  }
  const modelMode = RESEARCH_MODEL_MODES.includes(parsed?.modelMode) ? parsed.modelMode : 'session';
  const searchMode = RESEARCH_SEARCH_MODES.includes(parsed?.searchMode) ? parsed.searchMode : 'auto';
  const appProvider = parsed?.appProvider && typeof parsed.appProvider.provider === 'string' && typeof parsed.appProvider.model === 'string'
    && parsed.appProvider.provider.trim() && parsed.appProvider.model.trim()
    ? { provider: parsed.appProvider.provider.trim(), model: parsed.appProvider.model.trim() }
    : null;
  const activeProfileId = typeof parsed?.activeProfileId === 'string' && profiles.some((p) => p.id === parsed.activeProfileId)
    ? parsed.activeProfileId
    : (profiles[0]?.id ?? null);
  const clarifyBeforeRun = typeof parsed?.clarifyBeforeRun === 'boolean' ? parsed.clarifyBeforeRun : false;
  const defaultMode = RESEARCH_MODES.includes(parsed?.defaultMode) ? parsed.defaultMode : 'report';
  const reportTokenLimit = validReportTokenLimit(parsed?.reportTokenLimit) ? parsed.reportTokenLimit : DEFAULT_REPORT_TOKEN_LIMIT;
  const fallbackModels = normalizeFallbackModels(parsed?.fallbackModels, profiles);
  const config = { modelMode, appProvider, activeProfileId, profiles, fallbackModels, searchMode, clarifyBeforeRun, defaultMode, reportTokenLimit };
  const invalidActive = Boolean((parsed?.activeProfileId || modelMode === 'custom') && parsed?.activeProfileId !== activeProfileId);
  if (invalidActive || rejected.length) quarantined.set(config, { rejected, invalidActive, active: parsed?.activeProfileId });
  return config;
}

function encodeResearchConfig(config) {
  const saved = { ...config };
  const recovery = quarantined.get(config);
  if (recovery) {
    saved.profiles = [...config.profiles, ...recovery.rejected];
    if (recovery.invalidActive) saved.activeProfileId = recovery.active;
  }
  return JSON.stringify(saved);
}

// Re-entering a different key can leave the serialized profile byte-identical.
// A successful settings write retires all requests made under the prior binding.
const pendingCatalogs = new WeakMap();
const credentialWrites = new WeakMap();
const configRevisions = new WeakMap();

function configConflict() {
  return new LearningError('conflict', '研究设置已更改，请刷新后重试。');
}

export function writeResearchConfig(store, config, snapshot) {
  const db = store.db;
  const value = encodeResearchConfig(config);
  if (!snapshot) {
    db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run(META_KEY, value);
  } else {
    const saved = snapshot.value === undefined
      ? db.prepare('INSERT OR IGNORE INTO meta(key, value) VALUES (?, ?)').run(META_KEY, value)
      : db.prepare('UPDATE meta SET value = ? WHERE key = ? AND value = ?').run(value, META_KEY, snapshot.value);
    if (!saved.changes) throw configConflict();
  }
  configRevisions.set(db, Symbol());
  pendingCatalogs.delete(db);
  return readResearchConfig(store);
}

async function resolveSecret(credentials, refName) {
  if (!refName) return undefined;
  try {
    if (credentials?.resolve) {
      const found = await credentials.resolve(credentialRef(refName));
      if (found?.value?.trim()) return found.value.trim();
    }
  } catch { /* fall through */ }
  const envVal = process.env[refName];
  return typeof envVal === 'string' && envVal.trim() ? envVal.trim() : undefined;
}

async function hasSecret(credentials, refName) {
  if (!refName) return false;
  try {
    if (credentials?.describe) {
      const info = await credentials.describe(credentialRef(refName));
      if (info?.configured) return true;
    }
  } catch { /* fall through */ }
  return Boolean(await resolveSecret(credentials, refName));
}

async function storeSecret(credentials, refName, value) {
  const trimmed = typeof value === 'string' ? value.trim() : '';
  if (!credentials?.set || !credentials?.unset) {
    throw new LearningError('unavailable', 'credential store is not available');
  }
  if (trimmed) await credentials.set(credentialRef(refName), trimmed);
  else await credentials.unset(credentialRef(refName));
}

// A learning backup can roll back the URL but not the host credential. Keep its proof
// beside the credential, never in SQLite. Tying it to the value also fails closed
// between writes or when a host replaces a key without confirming its endpoint.
function profileEndpoint(baseURL) {
  const u = new URL(cleanHttpUrl(baseURL));
  return u.origin + u.pathname.replace(/\/+$/, '');
}

function profileProof(ref, baseURL, key) {
  return crypto.createHmac('sha256', key).update(JSON.stringify([ref, profileEndpoint(baseURL)])).digest('hex');
}

function recheckProfile() {
  return new LearningError('invalid', '请核对深度研究 API 地址，重新输入并保存该地址的 API Key 后重试。');
}

async function savedProfileKey(credentials, profile) {
  const ref = profileKeyRef(profile.id);
  let secret, binding;
  try {
    [secret, binding] = await Promise.all([ref, ref + '_BINDING_V1'].map((name) =>
      credentials?.resolve(credentialRef(name))));
  } catch { throw recheckProfile(); }
  // Preserve explicitly keyless local endpoints. An inherited value is not a binding.
  if (!secret && !binding && !profile.requiresStoredKey && !process.env[ref]?.trim()) return '';
  const key = typeof secret?.value === 'string' ? secret.value.trim() : '';
  if (!key || [secret?.source, binding?.source].some((source) => ['env', 'project-env', 'user-env'].includes(source))
      || binding?.value !== profileProof(ref, profile.baseURL, key)) throw recheckProfile();
  return key;
}

async function setProfileKey(credentials, profile, key) {
  const ref = profileKeyRef(profile.id);
  try {
    // Do not replace a working key if the host cannot store a binding. A partial
    // update cannot validate a different value against a stale proof.
    await storeSecret(credentials, ref + '_BINDING_V1', key ? profileProof(ref, profile.baseURL, key) : '');
    await storeSecret(credentials, ref, key);
    if (key && await savedProfileKey(credentials, profile) !== key) throw recheckProfile();
  } catch { throw new LearningError('unavailable', '无法安全保存研究服务凭据，请核对设置后重试。'); }
}

// Match path segments, not just origins or string prefixes: /tenant-other isn't /tenant.
function profileFetch(fetchImpl, baseURL) {
  const root = profileEndpoint(baseURL);
  return (url, init) => {
    const dest = new URL(url);
    const path = dest.origin + dest.pathname;
    if (dest.username || dest.password || (path !== root && !path.startsWith(root + '/'))) throw recheckProfile();
    return fetchImpl(url, init);
  };
}

/** Public view of the config: adds `hasKey` flags without ever returning secret values. */
export async function describeResearchConfig(store, credentials) {
  const cfg = readResearchConfig(store);
  const profiles = await Promise.all(cfg.profiles.map(async (profile) => {
    try { return { ...profile, hasKey: Boolean(await savedProfileKey(credentials, profile)) }; }
    catch { return { ...profile, hasKey: false, requiresKeyConfirmation: true }; }
  }));
  const searchKeys = Object.fromEntries(await Promise.all(
    SEARCH_API_PROVIDERS.map(async (provider) => [provider, await hasSecret(credentials, searchKeyRef(provider))]),
  ));
  // The read-time fallback is a suggestion, not a route the user authorized.
  const requiresProfileSelection = cfg.modelMode === 'custom' && Boolean(quarantined.get(cfg)?.invalidActive);
  return {
    ...cfg, profiles, searchKeys, requiresProfileSelection,
    activeProfileId: requiresProfileSelection ? null : cfg.activeProfileId,
    suggestedProfileId: requiresProfileSelection ? cfg.activeProfileId : null,
  };
}

/** Apply a partial update to the research config (and any key writes/deletes). */
export async function updateResearchConfig(store, credentials, patch = {}) {
  const db = store.db;
  // Serialize only credential writes. A delayed credential read must not block
  // revocation or let a stale snapshot resurrect a deleted account.
  while (credentialWrites.has(db)) await credentialWrites.get(db);
  const snapshot = { value: storedConfig(store), revision: configRevisions.get(db) };
  const cfg = decodeResearchConfig(snapshot.value);
  const writes = [];

  if (patch.modelMode !== undefined) {
    if (!RESEARCH_MODEL_MODES.includes(patch.modelMode)) {
      throw new LearningError('invalid', `modelMode must be one of ${RESEARCH_MODEL_MODES.join(', ')}`);
    }
    cfg.modelMode = patch.modelMode;
  }

  if (patch.appProvider !== undefined) {
    if (patch.appProvider === null) {
      cfg.appProvider = null;
    } else {
      const provider = String(patch.appProvider?.provider ?? '').trim();
      const model = String(patch.appProvider?.model ?? '').trim();
      if (!provider || !model) throw new LearningError('invalid', 'appProvider requires provider and model');
      cfg.appProvider = { provider, model };
    }
  }

  if (patch.fallbackModels !== undefined) {
    if (!Array.isArray(patch.fallbackModels)) throw new LearningError('invalid', 'fallbackModels must be an array');
    cfg.fallbackModels = normalizeFallbackModels(patch.fallbackModels, cfg.profiles);
  }

  if (patch.searchMode !== undefined) {
    if (!RESEARCH_SEARCH_MODES.includes(patch.searchMode)) {
      throw new LearningError('invalid', `searchMode must be one of ${RESEARCH_SEARCH_MODES.join(', ')}`);
    }
    cfg.searchMode = patch.searchMode;
  }

  if (patch.clarifyBeforeRun !== undefined) {
    cfg.clarifyBeforeRun = Boolean(patch.clarifyBeforeRun);
  }

  if (patch.reportTokenLimit !== undefined) {
    if (!validReportTokenLimit(patch.reportTokenLimit)) {
      throw new LearningError('invalid', 'reportTokenLimit must be an integer from 1000 to 384000');
    }
    cfg.reportTokenLimit = patch.reportTokenLimit;
  }

  if (patch.defaultMode !== undefined) {
    if (!RESEARCH_MODES.includes(patch.defaultMode)) {
      throw new LearningError('invalid', `defaultMode must be one of ${RESEARCH_MODES.join(', ')}`);
    }
    cfg.defaultMode = patch.defaultMode;
  }

  if (patch.upsertProfile) {
    const input = patch.upsertProfile;
    const baseURL = cleanHttpUrl(input.baseURL);
    const rawId = typeof input.id === 'string' && input.id.trim()
      ? input.id.trim().toLowerCase()
      : `p_${crypto.randomBytes(4).toString('hex')}`;
    if (!PROFILE_ID_RE.test(rawId)) throw new LearningError('invalid', 'profile id must match [a-z0-9_]{1,32}');
    const existing = cfg.profiles.find((p) => p.id === rawId);
    const api = input.api ?? existing?.api ?? 'openai-completions';
    if (!RESEARCH_APIS.includes(api)) throw new LearningError('invalid', `api must be one of ${RESEARCH_APIS.join(', ')}`);
    const replacedBroken = quarantined.get(cfg)?.rejected.some((item) =>
      typeof item?.id === 'string' && item.id.trim().toLowerCase() === rawId);
    if ((existing ? profileEndpoint(existing.baseURL) !== profileEndpoint(baseURL) : replacedBroken)
        && !(typeof input.apiKey === 'string' && input.apiKey.trim()) && input.clearApiKey !== true
        && await hasSecret(credentials, profileKeyRef(rawId))) {
      throw new LearningError('invalid', 'Confirm a new API key or clear the saved credential for this endpoint.');
    }
    const name = String(input.name ?? existing?.name ?? '').trim().slice(0, 80) || new URL(baseURL).host;
    const rawModel = String(input.model ?? existing?.model ?? '').trim();
    const model = rawModel.slice(0, 200);
    const suppliedKey = typeof input.apiKey === 'string' ? input.apiKey.trim() : '';
    const newCatalog = !existing || suppliedKey || input.clearApiKey === true || existing.api !== api
      || profileEndpoint(existing.baseURL) !== profileEndpoint(baseURL);
    const models = Array.isArray(input.models)
      ? [...new Set(input.models.map((m) => String(m ?? '').trim()).filter(Boolean))].slice(0, 500)
      : (newCatalog ? [] : existing.models);
    const key = suppliedKey || (input.clearApiKey === true ? '' : await savedProfileKey(credentials,
      { id: rawId, baseURL, requiresStoredKey: existing?.requiresStoredKey }));
    if (echoesCredential(rawModel, key)) throw new LearningError('invalid', '模型 ID 不能包含 API Key。');
    const next = { id: rawId, name, api, baseURL, model, models: models.filter(id => !echoesCredential(id, key)) };
    const idx = cfg.profiles.findIndex((p) => p.id === rawId);
    if (idx >= 0) cfg.profiles[idx] = next;
    else cfg.profiles.push(next);

    if (suppliedKey || input.clearApiKey === true) writes.push(() => setProfileKey(credentials, next, suppliedKey));
    if (key) next.requiresStoredKey = true;

    if (patch.activate !== false) {
      cfg.activeProfileId = rawId;
      if (patch.modelMode === undefined && input.activate !== false) cfg.modelMode = 'custom';
    }
  }

  if (typeof patch.deleteProfileId === 'string' && patch.deleteProfileId.trim()) {
    const targetId = patch.deleteProfileId.trim().toLowerCase();
    cfg.profiles = cfg.profiles.filter((p) => p.id !== targetId);
    writes.push(() => setProfileKey(credentials, { id: targetId }, '').catch(() => {})); // best effort
    if (cfg.activeProfileId === targetId) {
      cfg.activeProfileId = cfg.profiles[0]?.id ?? null;
      if (!cfg.activeProfileId && cfg.modelMode === 'custom') cfg.modelMode = 'session';
    }
  }

  if (patch.activeProfileId !== undefined) {
    if (patch.activeProfileId === null) {
      cfg.activeProfileId = null;
    } else {
      const id = String(patch.activeProfileId).trim().toLowerCase();
      if (!cfg.profiles.some((p) => p.id === id)) throw new LearningError('not-found', `unknown research profile ${id}`);
      cfg.activeProfileId = id;
    }
  }

  if (patch.searchApiKey && typeof patch.searchApiKey === 'object') {
    const provider = String(patch.searchApiKey.provider ?? '').trim().toLowerCase();
    const ref = searchKeyRef(provider);
    if (patch.searchApiKey.clear === true) writes.push(() => storeSecret(credentials, ref, ''));
    else if (typeof patch.searchApiKey.apiKey === 'string') writes.push(() => storeSecret(credentials, ref, patch.searchApiKey.apiKey));
  }

  const recovery = quarantined.get(cfg);
  if (recovery) {
    const replaced = [patch.upsertProfile?.id, patch.deleteProfileId]
      .filter((id) => typeof id === 'string').map((id) => id.trim().toLowerCase());
    recovery.rejected = recovery.rejected.filter((item) => !replaced.includes(item?.id?.toLowerCase?.()));
    if (patch.activeProfileId !== undefined || (patch.upsertProfile && patch.activate !== false)) recovery.invalidActive = false;
  }
  if (!db.isOpen || credentialWrites.has(db) || configRevisions.get(db) !== snapshot.revision
      || storedConfig(store) !== snapshot.value) throw configConflict();
  // Validate the entire patch before touching the separate credential store.
  const lock = writes.length ? Promise.withResolvers() : null;
  if (lock) {
    credentialWrites.set(db, lock.promise);
    pendingCatalogs.delete(db);
  }
  try {
    for (const write of writes) await write();
    if (!db.isOpen || configRevisions.get(db) !== snapshot.revision) throw configConflict();
    writeResearchConfig(store, cfg, snapshot);
  } finally {
    if (lock) {
      credentialWrites.delete(db);
      lock.resolve();
    }
  }
  return describeResearchConfig(store, credentials);
}

// ---------------------------------------------------------------------------
// Endpoint URL builders

function openAIEndpoint(baseURL, suffix) {
  const clean = baseURL.replace(/\/+$/, '');
  const parsed = new URL(clean);
  const path = parsed.pathname.replace(/\/+$/, '');
  if (path.endsWith(`/${suffix}`)) return clean;
  if (!path || path === '/') return `${clean}/v1/${suffix}`;
  return `${clean}/${suffix}`;
}

function anthropicRoot(baseURL) {
  const clean = baseURL.replace(/\/+$/, '');
  const path = new URL(clean).pathname.replace(/\/+$/, '');
  if (path.endsWith('/messages')) return clean.slice(0, -'/messages'.length);
  if (path.endsWith('/v1')) return clean;
  return `${clean}/v1`;
}

function geminiRoot(baseURL) {
  const clean = baseURL.replace(/\/+$/, '');
  const path = new URL(clean).pathname.replace(/\/+$/, '');
  if (/\/v1(beta|alpha)?$/i.test(path)) return clean;
  return `${clean}/v1beta`;
}

// Relay diagnostics may echo headers, credentials or query strings. Preserve the
// status and recognized recovery categories, never raw upstream text.
function errorMessageOf(text, status) {
  const lower = String(text ?? '').slice(0, 2048).toLowerCase();
  const reason = ['gift_api_limited', 'system_cpu_overloaded', 'no usable account for realm',
    'invalid_api_key', 'insufficient_quota', 'context_length_exceeded'].find((name) => lower.includes(name));
  return reason ? `HTTP ${status}: ${reason}` : `HTTP ${status}`;
}

function buildAbortSignal(signal, timeoutMs) {
  const timeout = AbortSignal.timeout(timeoutMs);
  return signal ? AbortSignal.any([signal, timeout]) : timeout;
}

// ---------------------------------------------------------------------------
// Fetch follows 307/308 with the original request body and custom key headers.
// Only the selected origin can receive a research prompt or a stored secret.
async function fetchProfile(fetchImpl, url, init) {
  const origin = new URL(url).origin;
  for (let hop = 0; ; hop++) {
    const response = await fetchImpl(url, { ...init, redirect: 'manual' });
    if (![301, 302, 303, 307, 308].includes(response.status)) return response;
    const location = response.headers.get('location');
    await response.body?.cancel();
    if (!location || hop >= 5 || !URL.canParse(location, url)) throw new LearningError('invalid', 'Invalid model endpoint redirect');
    const next = new URL(location, url);
    if (next.origin !== origin || next.username || next.password) {
      throw new LearningError('invalid', 'Cross-origin model redirect blocked. Configure the destination explicitly.');
    }
    if (init.method === 'POST' && response.status < 307) {
      throw new LearningError('invalid', 'Model endpoint redirected POST to GET. Configure the final API URL.');
    }
    url = next.href;
  }
}

// Fetching remote model list (`/models`)

// Match the original secret case-sensitively; the Authorization scheme is
// case-insensitive. Avoid treating short local placeholders as substrings.
function echoesCredential(id, key) {
  return Boolean(key && (id === key || id.replace(/^bearer[ \t]+/i, '') === key
    || (key.length >= 8 && id.includes(key))));
}

export async function fetchApiModels({ api = 'openai-completions', baseURL, apiKey, signal, fetchImpl = fetch }) {
  const cleanBase = cleanHttpUrl(baseURL);
  if (!RESEARCH_APIS.includes(api)) throw new LearningError('invalid', `unsupported api: ${api}`);
  const key = typeof apiKey === 'string' ? apiKey.trim() : '';

  const candidates = [];
  if (api === 'anthropic-messages') {
    const headers = { accept: 'application/json', 'anthropic-version': '2023-06-01' };
    if (key) { headers['x-api-key'] = key; headers.authorization = `Bearer ${key}`; }
    candidates.push({ url: `${anthropicRoot(cleanBase)}/models`, headers });
  } else if (api === 'google-generative-ai') {
    const headers = { accept: 'application/json' };
    if (key) headers['x-goog-api-key'] = key;
    candidates.push({ url: `${geminiRoot(cleanBase)}/models?pageSize=200`, headers });
  } else {
    const headers = { accept: 'application/json' };
    if (key) headers.authorization = `Bearer ${key}`;
    const primary = openAIEndpoint(cleanBase, 'models');
    candidates.push({ url: primary, headers });
    const rawDirect = `${cleanBase}/models`;
    if (rawDirect !== primary) candidates.push({ url: rawDirect, headers });
    const withV1 = `${cleanBase}/v1/models`;
    if (!cleanBase.endsWith('/v1') && withV1 !== primary) candidates.push({ url: withV1, headers });
  }

  let lastError;
  for (const candidate of candidates) {
    let response;
    let text;
    try {
      response = await fetchProfile(fetchImpl, candidate.url, {
        method: 'GET',
        headers: candidate.headers,
        signal: buildAbortSignal(signal, 20_000),
      });
      text = await response.text();
    } catch (error) {
      if (error instanceof LearningError) throw error;
      lastError = new LearningError('unavailable', '无法连接模型接口，请核对地址和网络。');
      continue;
    }
    if (!response.ok) {
      lastError = new LearningError('unavailable', errorMessageOf(text, response.status));
      if (response.status === 404) continue;
      throw lastError;
    }
    let body;
    try { body = JSON.parse(text); } catch {
      throw new LearningError('unavailable', '接口返回的不是有效的 JSON');
    }
    const models = extractModelIds(body, api).filter((id) => !echoesCredential(id, key));
    return { models, endpoint: candidate.url };
  }
  throw lastError ?? new LearningError('unavailable', '未能读取模型列表');
}

function extractModelIds(body, api) {
  const list = Array.isArray(body?.data) ? body.data
    : Array.isArray(body?.models) ? body.models
    : Array.isArray(body) ? body
    : null;
  if (!list || body?.error) throw new LearningError('unavailable', '接口未返回有效的模型列表。');
  const ids = [];
  for (const item of list) {
    if (typeof item === 'string') { ids.push(item.trim()); continue; }
    if (!item || typeof item !== 'object') continue;
    if (api === 'google-generative-ai') {
      if (Array.isArray(item.supportedGenerationMethods) && !item.supportedGenerationMethods.includes('generateContent')) continue;
      const raw = String(item.name ?? item.id ?? '').trim();
      if (raw) ids.push(raw.replace(/^models\//, ''));
      continue;
    }
    const id = String(item.id ?? item.name ?? '').trim();
    if (id) ids.push(id);
  }
  return [...new Set(ids.filter(Boolean))].sort((a, b) => a.localeCompare(b)).slice(0, 500);
}

// ---------------------------------------------------------------------------
// Token usage extraction & CNY cost estimation (including DeepSeek off-peak)

/** Rough token estimate when a provider omits `usage` (CJK ~1.4 chars/tok, Latin ~4 chars/tok). */
export function estimateTokens(text) {
  const s = String(text ?? '');
  if (!s) return 0;
  let cjk = 0;
  for (const ch of s) if (/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u.test(ch)) cjk += 1;
  const rest = s.length - cjk;
  return Math.max(1, Math.ceil(cjk * 0.75 + rest / 4));
}

/**
 * Estimate CNY cost for one LLM call using Beijing time-of-day off-peak discounts for DeepSeek
 * (00:30–08:30 GMT+8: 50% off chat, 75% off reasoner) and standard per-million-token rates.
 */
export function estimateResearchCostCny({ provider = '', model = '', inputTokens = 0, outputTokens = 0, cacheReadTokens = 0, atMs = Date.now() }) {
  const m = `${provider} ${model}`.toLowerCase();
  const official = provider.toLowerCase() === 'deepseek';
  const flash = /^deepseek-(?:flash|v4(?:\.1)?-flash)(?:-|$)/i.test(model);
  // A relay's model name does not tell us what the relay charges.
  if (provider.startsWith('custom:') || (flash && !official)) return null;
  // Beijing time (UTC+8) in minutes since midnight for DeepSeek off-peak pricing (00:30–08:30).
  const bj = new Date(atMs + 8 * 3600_000);
  const mins = bj.getUTCHours() * 60 + bj.getUTCMinutes();
  const deepseekOffPeak = mins >= 30 && mins < 510;

  let inPerM = 2.0;      // CNY per 1M uncached input tokens
  let cachePerM = 0.5;   // CNY per 1M cache-hit input tokens
  let outPerM = 8.0;     // CNY per 1M output tokens

  if (flash) {
    // Official weekday peak windows, Beijing time. Holidays can be billed lower.
    const peak = bj.getUTCDay() >= 1 && bj.getUTCDay() <= 5
      && ((mins >= 540 && mins < 720) || (mins >= 840 && mins < 1080));
    inPerM = peak ? 2 : 1;
    cachePerM = peak ? 0.04 : 0.02;
    outPerM = peak ? 8 : 4;
  } else if (m.includes('deepseek') && (m.includes('reasoner') || m.includes('r1'))) {
    inPerM = deepseekOffPeak ? 1.0 : 4.0;
    cachePerM = deepseekOffPeak ? 0.25 : 1.0;
    outPerM = deepseekOffPeak ? 4.0 : 16.0;
  } else if (m.includes('deepseek')) {
    inPerM = deepseekOffPeak ? 1.0 : 2.0;
    cachePerM = deepseekOffPeak ? 0.25 : 0.5;
    outPerM = deepseekOffPeak ? 4.0 : 8.0;
  } else if (m.includes('claude') && m.includes('opus')) {
    inPerM = 108; cachePerM = 10.8; outPerM = 540;
  } else if (m.includes('claude') && m.includes('haiku')) {
    inPerM = 5.8; cachePerM = 0.58; outPerM = 29;
  } else if (m.includes('claude')) {
    inPerM = 21.6; cachePerM = 2.16; outPerM = 108;
  } else if (m.includes('gemini') && m.includes('flash')) {
    inPerM = 1.1; cachePerM = 0.28; outPerM = 4.4;
  } else if (m.includes('gemini')) {
    inPerM = 9.0; cachePerM = 2.25; outPerM = 72;
  } else if (m.includes('gpt-4o-mini') || m.includes('gpt-4.1-mini') || m.includes('gpt-5-mini')) {
    inPerM = 1.1; cachePerM = 0.28; outPerM = 4.4;
  } else if (m.includes('gpt-') || m.includes('o1') || m.includes('o3') || m.includes('o4')) {
    inPerM = 18; cachePerM = 4.5; outPerM = 72;
  } else if (m.includes('qwen')) {
    inPerM = 2.0; cachePerM = 0.4; outPerM = 6.0;
  } else {
    return null;
  }

  const cached = Math.min(Math.max(0, Number(cacheReadTokens) || 0), Math.max(0, Number(inputTokens) || 0));
  const uncached = Math.max(0, (Number(inputTokens) || 0) - cached);
  const out = Math.max(0, Number(outputTokens) || 0);
  return (uncached * inPerM + cached * cachePerM + out * outPerM) / 1_000_000;
}

function extractModelUsage(body, api) {
  if (!body || typeof body !== 'object') return null;
  if (api === 'anthropic-messages' && body.usage) {
    const cacheRead = Number(body.usage.cache_read_input_tokens) || 0;
    const cacheWrite = Number(body.usage.cache_creation_input_tokens) || 0;
    const input = (Number(body.usage.input_tokens) || 0) + cacheRead + cacheWrite;
    const output = Number(body.usage.output_tokens) || 0;
    if (input || output) return { inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite, estimated: false };
  }
  if (api === 'google-generative-ai' && body.usageMetadata) {
    const input = Number(body.usageMetadata.promptTokenCount) || 0;
    const output = Number(body.usageMetadata.candidatesTokenCount) || 0;
    const cacheRead = Number(body.usageMetadata.cachedContentTokenCount) || 0;
    if (input || output) return { inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead, cacheWriteTokens: 0, estimated: false };
  }
  if (body.usage) {
    const input = Number(body.usage.prompt_tokens ?? body.usage.input_tokens) || 0;
    const output = Number(body.usage.completion_tokens ?? body.usage.output_tokens) || 0;
    const cacheRead = Number(
      body.usage.prompt_cache_hit_tokens
      ?? body.usage.prompt_tokens_details?.cached_tokens
      ?? body.usage.input_tokens_details?.cached_tokens
      ?? 0,
    ) || 0;
    const cacheWrite = Number(body.usage.cache_creation_input_tokens ?? 0) || 0;
    if (input || output) return { inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite, estimated: false };
  }
  return null;
}

// ---------------------------------------------------------------------------
// Direct HTTP model invocation for custom research profiles

export async function callCustomModel(profile, apiKey, { system, user, maxTokens = 1_500 }, signal, fetchImpl = fetch, { onUsage } = {}) {
  const cleanBase = cleanHttpUrl(profile.baseURL);
  const model = String(profile.model ?? '').trim();
  if (!model) throw new LearningError('invalid', '请先选择或填写研究模型名称');
  const key = typeof apiKey === 'string' ? apiKey.trim() : '';

  let url;
  let headers;
  let payload;
  if (profile.api === 'anthropic-messages') {
    url = `${anthropicRoot(cleanBase)}/messages`;
    headers = {
      'content-type': 'application/json',
      accept: 'application/json',
      'anthropic-version': '2023-06-01',
      ...(key ? { 'x-api-key': key, authorization: `Bearer ${key}` } : {}),
    };
    payload = {
      model,
      max_tokens: maxTokens,
      ...(system ? { system } : {}),
      messages: [{ role: 'user', content: user }],
    };
  } else if (profile.api === 'google-generative-ai') {
    url = `${geminiRoot(cleanBase)}/models/${encodeURIComponent(model)}:generateContent`;
    headers = {
      'content-type': 'application/json',
      accept: 'application/json',
      ...(key ? { 'x-goog-api-key': key } : {}),
    };
    payload = {
      ...(system ? { systemInstruction: { parts: [{ text: system }] } } : {}),
      contents: [{ role: 'user', parts: [{ text: user }] }],
      generationConfig: { maxOutputTokens: maxTokens },
    };
  } else if (profile.api === 'openai-responses') {
    url = openAIEndpoint(cleanBase, 'responses');
    headers = {
      'content-type': 'application/json',
      accept: 'application/json',
      ...(key ? { authorization: `Bearer ${key}` } : {}),
    };
    payload = {
      model,
      ...(system ? { instructions: system } : {}),
      input: user,
      max_output_tokens: maxTokens,
    };
  } else {
    url = openAIEndpoint(cleanBase, 'chat/completions');
    headers = {
      'content-type': 'application/json',
      accept: 'application/json',
      ...(key ? { authorization: `Bearer ${key}` } : {}),
    };
    const messages = [];
    if (system) messages.push({ role: 'system', content: system });
    messages.push({ role: 'user', content: user });
    payload = { model, messages, max_tokens: maxTokens, stream: false };
  }

  let response;
  let text;
  try {
    response = await fetchProfile(fetchImpl, url, {
      method: 'POST',
      headers,
      body: JSON.stringify(payload),
      signal: buildAbortSignal(signal, maxTokens >= 70_000 ? 480_000 : maxTokens >= 8_192 ? 240_000 : 90_000),
    });
    text = await response.text();
  } catch (error) {
    if (signal?.aborted || error instanceof LearningError) throw error;
    throw Object.assign(new Error('model request failed'), { code: 'TRANSPORT' });
  }

  if (!response.ok) {
    const retryAfter = response.headers?.get('retry-after');
    const retryAfterMs = retryAfter && (/^\d+$/.test(retryAfter) ? Number(retryAfter) * 1000 : Date.parse(retryAfter) - Date.now());
    throw Object.assign(new Error(errorMessageOf(text, response.status)), {
      status: response.status, ...(retryAfterMs > 0 ? { providerRetryAfterMs: retryAfterMs } : {}),
    });
  }

  let body;
  try { body = JSON.parse(text); } catch {
    throw Object.assign(new Error('model returned non-JSON response'), { code: 'TRANSPORT' });
  }
  // Usage includes intermediary text, even when it cannot become a research result.
  const aggregate = extractModelReply(body, profile.api);
  const actualUsage = extractModelUsage(body, profile.api);
  if (typeof onUsage === 'function') {
    const usage = actualUsage ?? {
      inputTokens: estimateTokens(`${system ?? ''}\n${user ?? ''}`),
      outputTokens: estimateTokens(aggregate),
      cacheReadTokens: 0,
      cacheWriteTokens: 0,
      estimated: true,
    };
    if (actualUsage || aggregate.trim()) onUsage({
      provider: `custom:${profile.id ?? profile.name ?? 'custom'}`, model, ...usage,
      ...(new URL(cleanBase).origin === 'https://api.deepseek.com' ? { pricingProvider: 'deepseek' } : {}),
    });
  }
  const messages = profile.api === 'openai-responses'
    ? (Array.isArray(body?.output) ? body.output.filter(item => item?.type === 'message') : []) : null;
  const reply = messages ? finalResponseText(messages, aggregate) : aggregate;
  const reason = body?.incomplete_details?.reason;
  const stopped = body?.choices?.[0]?.finish_reason ?? body?.stop_reason ?? body?.candidates?.[0]?.finishReason;
  // The Responses SDK allows an incomplete result with no reason. Preserve
  // the existing same-route token retry only when its usage supports it.
  const inferred = !reply.trim() && actualUsage?.outputTokens >= maxTokens && (!messages || (reason == null && stopped == null));
  const limited = ['length', 'max_tokens', 'MAX_TOKENS'].includes(stopped) || reason === 'max_output_tokens' || inferred;
  if (messages) {
    if (messages.some(item => Array.isArray(item.content) && item.content.some(part => part?.type === 'refusal'))) {
      throw Object.assign(new Error('the model declined the research request'), { code: 'MODEL_REFUSAL' });
    }
    const unfinished = item => item?.status != null && item.status !== 'completed' && !(limited && item.status === 'incomplete');
    if (body?.error || (reason != null && reason !== 'max_output_tokens') || (body?.incomplete_details && !limited)
      || unfinished(body) || messages.some(unfinished)) {
      throw Object.assign(new Error('the model did not complete its response'), { code: 'INCOMPLETE_RESPONSE' });
    }
  }
  if (limited) {
    throw Object.assign(new Error('model reached its output token limit'), { code: 'OUTPUT_LIMIT' });
  }
  if (!reply.trim()) throw Object.assign(new Error('the model returned no text'), { code: 'EMPTY_RESPONSE' });
  return reply;
}

// Responses output_text can concatenate commentary and final messages. Preserve
// legacy extraction unless the response itself uses a recognized phase.
function finalResponseText(messages, aggregate) {
  if (!messages.some(item => item.phase === 'commentary' || item.phase === 'final_answer')) return aggregate;
  const chunks = [];
  for (const item of messages) {
    if (item.phase !== 'final_answer' || !Array.isArray(item.content)) continue;
    for (const part of item.content) {
      if (part?.type === 'output_text' && typeof part.text === 'string') chunks.push(part.text);
    }
  }
  return chunks.join('');
}

function extractModelReply(body, api) {
  if (api === 'anthropic-messages') {
    const blocks = Array.isArray(body?.content) ? body.content : [];
    return blocks.filter((b) => b?.type === 'text' && typeof b.text === 'string').map((b) => b.text).join('');
  }
  if (api === 'google-generative-ai') {
    const parts = body?.candidates?.[0]?.content?.parts;
    if (!Array.isArray(parts)) return '';
    return parts.filter((p) => !p?.thought && typeof p?.text === 'string').map((p) => p.text).join('');
  }
  if (api === 'openai-responses') {
    if (typeof body?.output_text === 'string' && body.output_text.trim()) return body.output_text;
    const output = Array.isArray(body?.output) ? body.output : [];
    const chunks = [];
    for (const item of output) {
      if (item?.type !== 'message' || !Array.isArray(item.content)) continue;
      for (const part of item.content) {
        if (typeof part?.text === 'string') chunks.push(part.text);
      }
    }
    return chunks.join('');
  }
  const content = body?.choices?.[0]?.message?.content;
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) {
    return content.filter((p) => typeof p?.text === 'string').map((p) => p.text).join('');
  }
  return '';
}

async function profileRequestKey(existing, params, baseURL, credentials) {
  if (typeof params?.apiKey === 'string' && params.apiKey.trim()) return params.apiKey.trim();
  if (!existing && params?.profileId) throw recheckProfile();
  if (!existing) return '';
  if (profileEndpoint(baseURL) !== profileEndpoint(existing.baseURL)) throw recheckProfile();
  return savedProfileKey(credentials, existing);
}

export async function testCustomProfile({ store, credentials, params, signal, fetchImpl = fetch }) {
  const cfg = readResearchConfig(store);
  const existing = params?.profileId ? cfg.profiles.find((p) => p.id === String(params.profileId).toLowerCase()) : null;
  const api = params?.api ?? existing?.api ?? 'openai-completions';
  const baseURL = params?.baseURL ?? existing?.baseURL;
  const model = params?.model ?? existing?.model;
  const apiKey = await profileRequestKey(existing, params, baseURL, credentials);
  const started = Date.now();
  const reply = await callCustomModel({ api, baseURL, model }, apiKey, {
    system: 'Reply concisely with OK.',
    user: 'Ping',
    maxTokens: 24,
  }, signal, profileFetch(fetchImpl, baseURL));
  // This is a settings probe, not a chat completion. Do not echo arbitrary relay output.
  return { ok: true, latencyMs: Date.now() - started, reply: /^OK[.!]?$/i.test(reply.trim()) ? reply.trim() : '模型已响应' };
}

export async function listProfileModels({ store, credentials, params, signal, fetchImpl = fetch }) {
  const before = storedConfig(store);
  const cfg = decodeResearchConfig(before);
  const existing = params?.profileId ? cfg.profiles.find((p) => p.id === String(params.profileId).toLowerCase()) : null;
  const api = params?.api ?? existing?.api ?? 'openai-completions';
  const baseURL = params?.baseURL ?? existing?.baseURL;
  const fetchModels = async () => {
    const apiKey = await profileRequestKey(existing, params, baseURL, credentials);
    // Anthropic also accepts the full /messages endpoint; its model list is a sibling.
    const scope = api === 'anthropic-messages' && cleanHttpUrl(baseURL).endsWith('/messages')
      ? anthropicRoot(cleanHttpUrl(baseURL)) + '/models' : baseURL;
    return fetchApiModels({ api, baseURL, apiKey, signal, fetchImpl: profileFetch(fetchImpl, scope) });
  };
  // The sheet can preview an unsaved API, account or endpoint. Only a lookup
  // made using the saved profile can change its persisted suggestions.
  if (!existing || api !== existing.api || cleanHttpUrl(baseURL) !== existing.baseURL
      || (typeof params?.apiKey === 'string' && params.apiKey.trim())) return fetchModels();

  const db = store.db;
  if (credentialWrites.has(db)) throw configConflict();
  const current = pendingCatalogs.get(db) ?? new Map();
  pendingCatalogs.set(db, current);
  const token = Symbol();
  current.set(existing.id, token);
  try {
    const result = await fetchModels();
    signal?.throwIfAborted();
    existing.models = result.models;
    // A late response cannot undo a deletion, account change, newer refresh
    // or an edit via another SQLite connection. Do not return stale choices.
    if (!db.isOpen || pendingCatalogs.get(db) !== current || current.get(existing.id) !== token ||
        !db.prepare('UPDATE meta SET value = ? WHERE key = ? AND value = ?')
          .run(encodeResearchConfig(cfg), META_KEY, before).changes) {
      throw configConflict();
    }
    configRevisions.set(db, Symbol());
    return result;
  } finally {
    if (current.get(existing.id) === token) current.delete(existing.id);
  }
}

// ---------------------------------------------------------------------------
// Deep Research Web Search Pipeline

function queryTokens(query) {
  const tokens = new Set();
  for (const run of String(query ?? '').toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []) {
    if (CJK_RE.test(run)) {
      const han = run.replace(/[的之与和及了在是有为关于怎么什么如何多少哪些]/gu, '');
      for (let i = 0; i + 1 < han.length; i += 1) tokens.add(han.slice(i, i + 2));
      if (han.length === 1) tokens.add(han);
    } else if (run.length >= 2) {
      tokens.add(run);
    }
  }
  return [...tokens];
}

/** Reject obvious anti-bot decoy pages whose results share zero keywords with the query. */
export function filterRelevantSources(query, sources) {
  if (!Array.isArray(sources) || !sources.length) return [];
  const tokens = queryTokens(query);
  if (!tokens.length) return sources;
  const scored = sources.map((source) => {
    const hay = `${source.title ?? ''} ${source.snippet ?? ''} ${source.url ?? ''}`.toLowerCase();
    const hits = tokens.filter((t) => hay.includes(t)).length;
    return { source, hits };
  });
  const matched = scored.filter((item) => item.hits > 0).sort((a, b) => b.hits - a.hits).map((item) => item.source);
  return matched;
}

async function searchDedicatedApi(provider, apiKey, query, maxResults, signal, fetchImpl) {
  if (!apiKey) throw new Error(`尚未配置 ${provider} 搜索 API Key，请在「设置 → 学习 → 深度研究 → 研究搜索方式」中填写。`);
  const count = Math.max(1, Math.min(10, Number(maxResults) || 5));
  let url;
  let init;
  if (provider === 'bocha') {
    url = 'https://api.bochaai.com/v1/web-search';
    init = {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${apiKey}` },
      body: JSON.stringify({ query, count, summary: true }),
    };
  } else if (provider === 'tavily') {
    url = 'https://api.tavily.com/search';
    init = {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ api_key: apiKey, query, max_results: count, search_depth: 'basic' }),
    };
  } else if (provider === 'brave') {
    url = `https://api.search.brave.com/res/v1/web/search?q=${encodeURIComponent(query)}&count=${count}`;
    init = {
      method: 'GET',
      headers: { accept: 'application/json', 'x-subscription-token': apiKey },
    };
  } else if (provider === 'exa') {
    url = 'https://api.exa.ai/search';
    init = {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-api-key': apiKey },
      body: JSON.stringify({ query, numResults: count, contents: { text: { maxCharacters: 500 } } }),
    };
  } else {
    throw new Error(`Unsupported search provider: ${provider}`);
  }
  const response = await fetchImpl(url, { ...init, signal: buildAbortSignal(signal, 25_000) });
  const text = await response.text();
  if (!response.ok) throw new Error(`${provider} search failed (${errorMessageOf(text, response.status)})`);
  const body = JSON.parse(text);
  let rows = [];
  if (provider === 'bocha') {
    rows = (body?.data?.webPages?.value ?? body?.webPages?.value ?? []).map((item) => ({
      title: item.name || item.url,
      url: item.url,
      snippet: item.summary || item.snippet || '',
    }));
  } else if (provider === 'tavily') {
    rows = (body?.results ?? []).map((item) => ({
      title: item.title || item.url,
      url: item.url,
      snippet: item.content || '',
    }));
  } else if (provider === 'brave') {
    rows = (body?.web?.results ?? []).map((item) => ({
      title: item.title || item.url,
      url: item.url,
      snippet: item.description || '',
    }));
  } else if (provider === 'exa') {
    rows = (body?.results ?? []).map((item) => ({
      title: item.title || item.url,
      url: item.url,
      snippet: item.text || item.summary || '',
    }));
  }
  return rows.filter((r) => typeof r.url === 'string' && /^https?:\/\//i.test(r.url)).slice(0, count);
}

async function tryNativeSearchOnProfile(profile, apiKey, query, maxResults, signal, fetchImpl, cache) {
  if (!profile?.baseURL || !apiKey) return null;
  const plan = planNative({
    provider: profile.name || profile.id,
    model: profile.model,
    api: profile.api,
    baseURL: profile.baseURL,
  });
  for (const candidate of plan.candidates) {
    const cacheKey = `${profile.id}:${candidate.url}:${candidate.model ?? ''}`;
    if (cache.get(cacheKey) === false) continue;
    const call = candidate.request({ query, maxResults });
    try {
      const response = await fetchImpl(candidate.url, {
        method: 'POST',
        redirect: 'error',
        headers: {
          'content-type': 'application/json',
          accept: 'application/json',
          ...call.headers,
          ...candidate.auth(apiKey),
        },
        body: JSON.stringify(call.body),
        signal: buildAbortSignal(signal, 35_000),
      });
      const text = await response.text();
      if (!response.ok) {
        if ([400, 401, 402, 403, 404, 405, 415, 422, 501, 503].includes(response.status)) cache.set(cacheKey, false);
        continue;
      }
      const body = JSON.parse(text);
      const read = candidate.read(body);
      if (read.sources?.length > 0) {
        cache.set(cacheKey, true);
        return read.sources.slice(0, maxResults).map((s) => ({
          title: s.title ?? s.url,
          url: s.url,
          snippet: s.snippet ?? '',
        }));
      }
      if (!read.ran && !read.cut) cache.set(cacheKey, false);
    } catch (error) {
      if (signal?.aborted || error instanceof LearningError) throw error;
      continue;
    }
  }
  return null;
}

async function keylessFallbackSearch(query, maxResults, signal, fetchImpl) {
  const isCjk = CJK_RE.test(query);
  const attempts = isCjk
    ? [
        { name: 'cn.bing.com', url: `https://cn.bing.com/search?q=${encodeURIComponent(query)}&setlang=zh-Hans&ensearch=0`, parse: parseBing, lang: 'zh-CN,zh;q=0.9,en;q=0.8' },
        { name: 'www.bing.com', url: `https://www.bing.com/search?q=${encodeURIComponent(query)}&mkt=zh-CN&setlang=zh-Hans`, parse: parseBing, lang: 'zh-CN,zh;q=0.9,en;q=0.8' },
        { name: 'html.duckduckgo.com', url: `https://html.duckduckgo.com/html/?q=${encodeURIComponent(query)}&kl=cn-zh`, parse: parseDuckDuckGo, lang: 'zh-CN,zh;q=0.9,en;q=0.8' },
      ]
    : [
        { name: 'www.bing.com', url: `https://www.bing.com/search?q=${encodeURIComponent(query)}`, parse: parseBing, lang: 'en-US,en;q=0.9' },
        { name: 'html.duckduckgo.com', url: `https://html.duckduckgo.com/html/?q=${encodeURIComponent(query)}`, parse: parseDuckDuckGo, lang: 'en-US,en;q=0.9' },
      ];
  const reasons = [];
  for (const engine of attempts) {
    try {
      const response = await fetchImpl(engine.url, {
        method: 'GET',
        headers: {
          'user-agent': BROWSER_UA,
          accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'accept-language': engine.lang,
        },
        signal: buildAbortSignal(signal, 12_000),
      });
      if (!response.ok) { reasons.push(`${engine.name}: HTTP ${response.status}`); continue; }
      const html = await response.text();
      const parsed = engine.parse(html);
      if (parsed.error) { reasons.push(`${engine.name}: ${parsed.error}`); continue; }
      const relevant = filterRelevantSources(query, parsed.sources);
      if (relevant.length > 0) {
        return relevant.slice(0, maxResults).map((s) => ({
          title: s.title ?? s.url,
          url: s.url,
          snippet: s.snippet ?? '',
        }));
      }
      reasons.push(`${engine.name}: returned unrelated or empty results`);
    } catch (error) {
      if (signal?.aborted) throw error;
      reasons.push(`${engine.name}: ${error?.message ?? error}`);
    }
  }
  throw new Error(
    `Web search failed (${reasons.join('; ')}). 请在「设置 → 学习 → 深度研究 → 研究搜索方式」配置博查/Tavily/Brave/Exa，或在「设置 → 插件 → 网页搜索与获取」切换 DeepSeek 搜索 API。`,
  );
}

// Keep a temporary cooldown per route for this job. Later steps try the primary again
// once it recovers; open requests can finish and checkpoint independently.
function withFallbackModels(candidates, signal, now) {
  const cooldowns = new Map();
  return async (prompt, meta) => {
    let firstError;
    let firstTemporary;
    let retryAt = Infinity;
    for (const candidate of candidates) {
      signal?.throwIfAborted();
      const cooling = cooldowns.get(candidate.key);
      if (cooling && cooling.until > now()) {
        firstError ??= cooling.error;
        if (cooling.temporary) {
          firstTemporary ??= cooling.error;
          retryAt = Math.min(retryAt, cooling.until);
        }
        continue;
      }
      try {
        const result = await candidate.call(prompt, meta);
        cooldowns.delete(candidate.key);
        return result;
      } catch (error) {
        signal?.throwIfAborted();
        const status = Number(error?.status ?? error?.statusCode
          ?? /^(?:HTTP\s+)?(\d{3})\b/i.exec(error?.message ?? '')?.[1]);
        const temporary = transientModelError(error) && error?.code !== 'EMPTY_RESPONSE';
        if (!temporary && ![401, 403, 404].includes(status) && !/no usable account for realm/i.test(error?.message ?? '')) throw error;
        firstError ??= error;
        const until = now() + Math.max(30_000, Number(error.providerRetryAfterMs) || 0);
        if (temporary) {
          firstTemporary ??= error;
          retryAt = Math.min(retryAt, until);
        }
        cooldowns.set(candidate.key, { error, until, temporary });
      }
    }
    if (Number.isFinite(retryAt)) {
      throw Object.assign(new Error(firstTemporary.message), {
        code: firstTemporary.code,
        status: firstTemporary.status ?? firstTemporary.statusCode,
        providerRetryAfterMs: Math.max(0, retryAt - now()),
      });
    }
    throw firstError;
  };
}

/** The provider and model a session's agent uses, or undefined. */
export function sessionTarget(agent) {
  const header = agent?.session?.requestHeader?.()?.config;
  if (header?.provider && header?.model) return { provider: header.provider, model: header.model };
  const options = agent?.options;
  if (options?.provider && options?.model) return { provider: options.provider, model: options.model };
  return undefined;
}

// The same synchronous route preflight protects job creation, confirmation,
// resumption and runtime. A partial agent is not necessarily a live session.
export function requireResearchSelection(cfg, { agent, job, get }) {
  if (cfg.modelMode === 'app-provider' && !cfg.appProvider) {
    throw new LearningError('unavailable', '请先在「设置 → 学习 → 深度研究」中选择提供商和模型。');
  }
  const live = cfg.modelMode === 'session' ? sessionTarget(agent) : undefined;
  const saved = cfg.modelMode === 'session' && !live && typeof job?.target?.provider === 'string'
    && job.target.provider.startsWith('custom:');
  if (cfg.modelMode === 'custom' || saved) {
    const id = saved ? job.target.provider.slice('custom:'.length) : cfg.activeProfileId;
    const profile = cfg.profiles.find(p => p.id === id);
    if (!profile || (!saved && quarantined.get(cfg)?.invalidActive)) {
      throw new LearningError('unavailable', 'Select a valid custom research profile before continuing.');
    }
    if (!profile.model) throw new LearningError('invalid', `deep_research: 深度研究自定义 API「${profile.name}」尚未选择模型`);
    return { profile, target: { provider: `custom:${profile.id}`, model: profile.model } };
  }
  const target = cfg.modelMode === 'app-provider' ? cfg.appProvider : live ?? job?.target;
  const llm = get?.('llm');
  if (!llm || !target?.provider || !target.model) {
    throw new LearningError('unavailable', 'deep_research: no model is available for research in this session');
  }
  return { target: { provider: target.provider, model: target.model }, llm };
}

/**
 * Resolve the active LLM runner + search function for one Deep Research run.
 * Reads the live configuration so switching API/model/search in settings applies immediately.
 */
export async function resolveResearchRuntime({ store, credentials, get, agent, job, defaultCall, signal, fetchImpl = fetch, onUsage, now = Date.now }) {
  const cfg = readResearchConfig(store);
  const { profile, target, llm } = requireResearchSelection(cfg, { agent, job, get });
  let llmCall;
  const callProfile = (profile) => async (prompt, meta = {}) => {
    const key = await savedProfileKey(credentials, profile);
    return callCustomModel(profile, key, prompt, signal, profileFetch(fetchImpl, profile.baseURL), { onUsage: wrapUsage(meta) });
  };

  const wrapUsage = (meta) => (usage) => {
    if (typeof onUsage === 'function') onUsage({ ...meta, ...usage });
  };

  if (profile) {
    await savedProfileKey(credentials, profile);
    llmCall = callProfile(profile);
  } else {
    llmCall = (prompt, meta = {}) => defaultCall(llm, target, prompt, signal, { onUsage: wrapUsage(meta) });
  }

  const candidates = [{ key: JSON.stringify([target.provider, target.model]), call: llmCall }];
  const fallbackLlm = cfg.fallbackModels.length ? get('llm') : null;
  for (const { provider, model } of cfg.fallbackModels) {
    const profile = provider.startsWith('custom:') ? cfg.profiles.find((p) => provider === `custom:${p.id}`) : null;
    const route = { provider, model: profile?.model ?? model };
    const key = JSON.stringify([route.provider, route.model]);
    if (!route.model || candidates.some((candidate) => candidate.key === key)) continue;
    if (profile) {
      candidates.push({ key, call: callProfile(profile) });
    } else if (fallbackLlm) {
      candidates.push({ key, call: (prompt, meta = {}) => defaultCall(fallbackLlm, route, prompt, signal, { onUsage: wrapUsage(meta) }) });
    }
  }
  if (candidates.length > 1) llmCall = withFallbackModels(candidates, signal, now);

  // A stored key is not consent to send the query there. Only auto may try other providers.
  const selected = SEARCH_API_PROVIDERS.includes(cfg.searchMode) ? cfg.searchMode : null;
  const configuredSearchKeys = {};
  for (const provider of SEARCH_API_PROVIDERS) {
    if (cfg.searchMode !== 'auto' && provider !== selected) continue;
    const k = await resolveSecret(credentials, searchKeyRef(provider));
    if (k) configuredSearchKeys[provider] = k;
  }

  const orderedDedicatedProviders = (query) => {
    const isCjk = CJK_RE.test(query);
    const base = isCjk ? ['bocha', 'tavily', 'exa', 'brave'] : ['exa', 'tavily', 'brave', 'bocha'];
    return base.filter((p) => Boolean(configuredSearchKeys[p]));
  };

  // Resuming with an old model does not re-enable that profile for native web search.
  const customProfile = cfg.modelMode === 'custom' ? profile : null;
  const nativeCache = new Map();
  const web = selected ? null : get('web');
  const search = async (query) => {
    if (selected) {
      signal?.throwIfAborted();
      // Keep the query and key on the selected origin, including across HTTP redirects.
      const rows = await searchDedicatedApi(selected, configuredSearchKeys[selected], query, 5, signal,
        (url, init) => fetchProfile(fetchImpl, url, init));
      return { results: rows };
    }
    if (cfg.searchMode === 'app-web') {
      if (!web) throw new Error('web search service is unavailable');
      const result = await web.search({ query, maxResults: 5 }, signal);
      return { results: (result?.sources ?? []).map((s) => ({ title: s.title ?? s.url, url: s.url, snippet: s.snippet ?? s.summary ?? '' })) };
    }
    // `auto`: 1) any configured dedicated search APIs (multi-provider fallback: CJK prefers Bocha, Latin prefers Exa/Tavily)
    for (const provider of orderedDedicatedProviders(query)) {
      try {
        const rows = await searchDedicatedApi(provider, configuredSearchKeys[provider], query, 5, signal, fetchImpl);
        if (rows.length) return { results: rows };
      } catch (err) {
        if (signal?.aborted) throw err;
      }
    }
    // 2) native search on the research custom API profile, if active
    if (customProfile) {
      const customKey = await savedProfileKey(credentials, customProfile);
      const native = await tryNativeSearchOnProfile(customProfile, customKey, query, 5, signal,
        profileFetch(fetchImpl, customProfile.baseURL), nativeCache);
      if (native?.length) return { results: native };
    }
    // 3) If global search provider is explicitly configured (not ds-bot's `auto`), prefer it
    let globalId;
    try { globalId = web?.selectSearchProvider?.()?.id; } catch { globalId = undefined; }
    if (web && globalId && globalId !== 'auto') {
      const result = await web.search({ query, maxResults: 5 }, signal);
      return { results: (result?.sources ?? []).map((s) => ({ title: s.title ?? s.url, url: s.url, snippet: s.snippet ?? s.summary ?? '' })) };
    }
    // 4) If running with a live session (not custom profile), try global `auto` native search first,
    //    rejecting unrelated Bing decoy pages before falling through to our improved fallback.
    if (web && !customProfile) {
      try {
        const result = await web.search({ query, maxResults: 5 }, signal);
        const raw = (result?.sources ?? []).map((s) => ({ title: s.title ?? s.url, url: s.url, snippet: s.snippet ?? s.summary ?? '' }));
        const relevant = filterRelevantSources(query, raw);
        if (relevant.length) return { results: relevant };
      } catch { /* fall through to improved keyless fallback */ }
    }
    // 5) Improved keyless fallback with localized headers + anti-decoy relevance check
    return { results: await keylessFallbackSearch(query, 5, signal, fetchImpl) };
  };

  return { target, llmCall, search, config: cfg };
}
