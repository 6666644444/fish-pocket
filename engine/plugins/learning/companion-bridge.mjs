// Companion coordination & iOS lifecycle bridge for bundled @ssamurias/dsh-fish
// and @kanadego/dsh-heartbeat plugins:
// - Identifies fish rooms and heartbeat engine-room sessions so chat-plugin-policy
//   isolates mood/tone/memewiki cleanly and never double-fires on internal sessions.
// - Arbitrates dual proactive wakes via dsh-fish's `dsh-fish/busy` bail event.
// - Routes genuine proactive replies (ignoring silent turns / "本轮沉默") to iOS
//   local notifications (`ctx.iosNative.invoke('notify', 'schedule', ...)`) when
//   the app is in the background, carrying sessionId / botId for tap-to-open.
// - Exposes read-only access to Heartbeat's markdown books on iOS where desktop
//   file-open (`open` / `explorer`) is unavailable.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { FISH_BINDING_FILE, fishRootDir, readBindingInput, recoverFishBinding, saveFishBinding } from '../../runtime/fish-binding-store.mjs';
import { chatPluginStatus } from '../../runtime/chat-plugin-install.mjs';
import { activeHeartbeatGrant } from '../../runtime/heartbeat-authorization.mjs';

const SILENT_RE = /^\s*(?:本轮沉默[。.!！]?|\[silent\]|\(silent\))\s*$/i;
const PROACTIVE_TTL_MS = 10 * 60_000;
const COMPANION_CONTEXT_SOURCES = new Set([
  'ds-bot-own-memory', 'ds-bot-group-memory', 'ds-bot-group-memory-review',
  'ds-bot-memory-update', 'ds-bot-memory-recall',
]);
const HEARTBEAT_BOOKS = {
  ledger: 'ledger.md',
  'ledger-done': 'ledger-done.md',
  corrections: 'corrections.md',
  'corrections-done': 'corrections-done.md',
  excerpts: 'excerpts.md',
};

function heartbeatDataDir() {
  if (process.env.HEARTBEAT_DATA_DIR) return process.env.HEARTBEAT_DATA_DIR;
  const dshHome = process.env.DSH_HOME || path.join(os.homedir(), '.dsh');
  return path.join(dshHome, 'heartbeat-data');
}

function readJsonSafe(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

const fishPackage = '@ssamurias/dsh-fish';

function liveFishPackage() {
  const override = process.env.DSH_FISH_PKG_DIR;
  const status = chatPluginStatus.get(fishPackage);
  if (!override && ['missing', 'disabled', 'removed', 'user-version', 'repair-failed'].includes(status)) {
    return { reason: status };
  }
  const profile = path.join(process.env.DSH_HOME || path.join(os.homedir(), '.dsh'), 'profiles', 'web');
  const link = path.join(profile, 'node_modules', fishPackage);
  try {
    const dir = fs.realpathSync(override || link);
    if (!override) {
      const target = fs.realpathSync(path.join(profile, '.firefly-chat', 'node_modules', fishPackage));
      if (dir !== target || !status) return { reason: 'unverified-link' };
    }
    const pkg = readJsonSafe(path.join(dir, 'package.json'));
    if (pkg?.name !== fishPackage || pkg.version !== '1.1.7') return { reason: 'user-version' };
    return { dir };
  } catch { return { reason: 'missing' }; }
}

function heartbeatDelivery(sessionId) {
  const status = chatPluginStatus.get('@kanadego/dsh-heartbeat');
  if (['disabled', 'removed', 'missing', 'repair-failed'].includes(status)) return null;
  const data = readJsonSafe(path.join(heartbeatDataDir(), 'settings', 'bindings.json'));
  return activeHeartbeatGrant(data?.bindings, sessionId, 'deliver');
}

function extractText(data) {
  if (!data) return '';
  if (typeof data === 'string') return data;
  // DSH assistant settlements store content inside data.message, not data.
  const content = data.message?.content ?? data.content ?? data.parts ?? data.message;
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) {
    return content
      .map((part) => {
        if (typeof part === 'string') return part;
        if (part && part.type === 'text' && typeof part.text === 'string') return part.text;
        return '';
      })
      .join('');
  }
  return typeof data.text === 'string' ? data.text : '';
}

function isSubstantiveReply(text) {
  const cleaned = String(text ?? '').trim();
  if (!cleaned) return false;
  if (SILENT_RE.test(cleaned)) return false;
  return true;
}

function selectedPreset(event) {
  const data = event.data ?? event.payload;
  return data?.agentPreset ?? data?.presetId ?? data?.id;
}

export function createCompanionBridge(ctx, { team, logger } = {}) {
  const heartbeatEngineIds = new Set();
  const activeProactive = new Map();
  const proactiveHighWater = new WeakMap();
  const disposedSessions = new WeakSet();
  // Process-local aggregates. Native enqueue is not evidence of presentation or reading.
  const notificationCounts = { requested: 0, scheduled: 0, failed: 0 };
  const notificationStatus = () => ({ ...notificationCounts, delivered: null, read: null });
  let appState = 'foreground';
  let fishCache = { at: 0, homeId: '', wsId: '', ids: new Set(), binding: null };
  let pendingFishBinding = Promise.resolve();
  let identityKey;
  let live = { runtimeState: 'pending', liveLoaded: false, liveEquipped: false };
  try { recoverFishBinding(); }
  catch {
    live = { ...live, runtimeState: 'degraded', reason: 'recovery-failed' };
    logger?.debug?.('companion-bridge: binding journal requires recovery');
  }

  function decodeFishBinding(raw) {
    if (!raw) return null;
    const absent = raw.botId === null && raw.sessionId === null;
    if (!absent && !(typeof raw.botId === 'string' && raw.botId.trim()
        && typeof raw.sessionId === 'string' && raw.sessionId.trim())) {
      throw new TypeError('Cannot bind fish: incomplete Bot identity.');
    }
    return {
      botId: typeof raw.botId === 'string' && raw.botId ? raw.botId : null,
      botName: typeof raw.botName === 'string' ? raw.botName : '',
      sessionId: typeof raw.sessionId === 'string' && raw.sessionId ? raw.sessionId : null,
      standaloneSessionId: typeof raw.standaloneSessionId === 'string' && raw.standaloneSessionId ? raw.standaloneSessionId : null,
      standaloneWorkspaceId: typeof raw.standaloneWorkspaceId === 'string' && raw.standaloneWorkspaceId ? raw.standaloneWorkspaceId : null,
      updatedAt: Number(raw.updatedAt ?? 0) || 0,
      rotation: raw.rotation,
    };
  }

  // Older exports contain only home.json. The name is display text, never
  // identity. A broken binding must not look like a fresh install on iOS.
  function readFishBinding(root, home) {
    const binding = decodeFishBinding(readBindingInput(path.join(root, FISH_BINDING_FILE)));
    if (binding || !home?.boundBotId) return binding;
    const owner = team?.ownerOf?.(home.sessionId);
    if (team?.readable === false || owner?.kind !== 'bot' || owner.botId !== home.boundBotId) {
      throw new Error('Cannot bind fish: unknown legacy Bot owner.');
    }
    return decodeFishBinding({ botId: home.boundBotId, sessionId: home.sessionId, botName: home.boundBotName });
  }

  function loadFishSessions() {
    const now = Date.now();
    if (fishCache.at > 0 && now >= fishCache.at && now - fishCache.at < 1_000) return fishCache;
    const root = fishRootDir();
    const ids = new Set();
    if (live.reason === 'recovery-failed') return { at: now, homeId: '', wsId: '', ids, binding: null };
    let homeId = '';
    let wsId = '';
    let home, binding;
    try {
      home = readBindingInput(path.join(root, 'home.json'));
      binding = readFishBinding(root, home);
    } catch {
      return { at: now, homeId, wsId, ids, binding: null, unreadable: true };
    }
    if (home?.sessionId) {
      homeId = String(home.sessionId);
      ids.add(homeId);
    }
    if (home?.wsId) wsId = String(home.wsId);
    if (binding?.sessionId) ids.add(binding.sessionId);
    const channels = readJsonSafe(path.join(root, 'channels.json'));
    if (channels && typeof channels === 'object') {
      const list = Array.isArray(channels.channels) ? channels.channels : Object.values(channels);
      for (const item of list) {
        if (item?.sessionId) ids.add(String(item.sessionId));
      }
    }
    const bridge = readJsonSafe(path.join(root, 'bridge.json'));
    if (bridge && typeof bridge === 'object') {
      const list = Array.isArray(bridge.sessions) ? bridge.sessions : Object.keys(bridge.sessions ?? bridge);
      for (const item of list) {
        const sid = typeof item === 'string' ? item : item?.sessionId;
        if (sid && sid.startsWith('session-')) ids.add(sid);
      }
    }
    fishCache = { at: now, homeId, wsId, ids, binding };
    return fishCache;
  }

  function invalidateFishCache() {
    fishCache = { at: 0, homeId: '', wsId: '', ids: new Set(), binding: null };
  }

  async function syncLiveFishModules({ addSessionId, removeSessionIds, binding }) {
    const { dir, reason } = liveFishPackage();
    const pending = { liveLoaded: false, liveEquipped: false, runtimeState: 'pending' };
    if (!dir) return { ...pending, runtimeState: reason === 'missing' ? 'pending' : 'degraded', reason };
    const root = fishRootDir();
    const herDir = path.join(root, 'home');
    const load = (name) => import(pathToFileURL(path.join(dir, 'lib', name + '.js')).href);
    try {
      const [entry, restrict, claim, identity, selfdoc] = await Promise.all(
        ['index', 'restrict', 'claim', 'identity', 'selfdoc'].map(load));
      const ready = entry.fireflyReadiness === 'ready';
      if (!ready && !process.env.DSH_FISH_PKG_DIR) {
        const waiting = ['waiting', 'starting'].includes(entry.fireflyReadiness);
        return { ...pending, runtimeState: waiting ? 'pending' : 'degraded', reason: entry.fireflyReadiness ?? 'missing-patch' };
      }
      pending.liveLoaded = ready;
      restrict.syncFireflyBotToolScope(root);
      for (const oldId of removeSessionIds) {
        if (!oldId || oldId === addSessionId) continue;
        restrict.forgetHerSession(oldId, herDir);
        claim.forgetClaimed(oldId);
        const old = claim.agentFor(oldId) ?? identity.liveAgentOf(ctx, oldId);
        if (old && oldId !== binding.standaloneSessionId) identity.detachOutside(old);
      }
      if (addSessionId) {
        restrict.rememberHerSession(addSessionId, herDir);
        pending.liveEquipped = Boolean(claim.equipClaimed(addSessionId));
      }
      if (!restrict.fireflyScopeMatches(binding.sessionId)) throw new Error('scope-mismatch');
      const nextKey = JSON.stringify([binding.botId, addSessionId, binding.botName]);
      if (identityKey !== nextKey || !fs.existsSync(selfdoc.selfDocPath(root))) {
        identityKey = undefined;
        if (!(await selfdoc.refreshSelfDoc(root)).ok) throw new Error('identity-refresh');
        identityKey = nextKey;
      }
      if (addSessionId) {
        const agent = claim.agentFor(addSessionId) ?? identity.liveAgentOf(ctx, addSessionId);
        if (agent && !identity.hasFireflyIdentity(agent)) {
          if (!identity.attachIdentity(agent, root, { herDir }).ok) throw new Error('identity-attach');
        }
      }
      // equipClaimed consumes one-shot waiters. Zero also means already equipped
      // or no agent yet. In both cases the registered hook handles future agents.
      return { ...pending, runtimeState: ready ? 'active' : 'pending', identityReady: true, scopeReady: true };
    } catch (error) {
      const reason = ['scope-mismatch', 'identity-refresh', 'identity-attach'].includes(error.message)
        ? error.message : 'module-load-or-sync';
      logger?.debug?.('companion-bridge: live Fish sync failed', reason);
      return { ...pending, runtimeState: 'degraded', reason };
    }
  }

  function bindFishBot(input) {
    const binding = pendingFishBinding.then(async () => {
      // Serialize with upstream turn counters and wake bookkeeping as well.
      const { dir } = liveFishPackage();
      const home = dir && await import(pathToFileURL(path.join(dir, 'lib', 'home.js')).href).catch(() => null);
      const apply = () => applyFishBinding(input);
      for (const delay of [0, 20, 60, 150]) {
        if (delay) await new Promise((resolve) => setTimeout(resolve, delay));
        try { return await (home?.mutateHome ? home.mutateHome(apply) : apply()); }
        catch (error) {
          if (process.platform !== 'win32' || !['EPERM', 'EBUSY'].includes(error.code) || delay === 150) throw error;
        }
      }
    });
    pendingFishBinding = binding.catch(() => {});
    return binding;
  }

  async function applyFishBinding({ botId = '', sessionId = '', botName = '', previousSessionIds = [] } = {}) {
    const cleanBotId = typeof botId === 'string' ? botId.trim() : '';
    const cleanSid = typeof sessionId === 'string' ? sessionId.trim() : '';
    const cleanName = typeof botName === 'string' ? botName.trim() : '';
    if (Boolean(cleanBotId) !== Boolean(cleanSid)) throw new Error('Cannot bind fish: both Bot and session are required.');
    if (cleanBotId) {
      const current = team?.currentBotSession?.(cleanBotId);
      if (current && current !== cleanSid) throw new Error('Cannot bind fish: stale Bot segment.');
      const owner = team?.ownerOf?.(cleanSid);
      if (owner?.kind !== 'bot' || owner.botId !== cleanBotId) {
        throw new Error('Cannot bind fish: the session does not belong to the selected Bot.');
      }
    }
    const root = fishRootDir();
    fs.mkdirSync(root, { recursive: true });
    recoverFishBinding(root);
    const homeFile = path.join(root, 'home.json');
    const cfgFile = path.join(root, 'config.json');
    const bindingFile = path.join(root, FISH_BINDING_FILE);
    // Read every file this operation can replace before the first write. Missing
    // files are valid on first use; malformed or inaccessible files are not.
    const home = readBindingInput(homeFile) ?? {};
    const prev = decodeFishBinding(readBindingInput(bindingFile));
    const cfg = readBindingInput(cfgFile) ?? {};
    if (cfg.chat != null && (typeof cfg.chat !== 'object' || Array.isArray(cfg.chat))) {
      throw new TypeError('Cannot bind fish: invalid chat configuration.');
    }
    const owned = (sid) => Boolean(sid && team?.ownerOf?.(sid));
    const independent = team?.readable !== false && home.sessionId && !home.boundBotId && home.sessionId !== prev?.sessionId
      && !owned(home.sessionId) && home.sessionId !== cleanSid;
    let standaloneSessionId = independent ? home.sessionId : prev?.standaloneSessionId ?? null;
    if (owned(standaloneSessionId) || standaloneSessionId === cleanSid) standaloneSessionId = null;
    let standaloneWorkspaceId = prev?.standaloneWorkspaceId ?? null;
    if (independent && home.wsId) standaloneWorkspaceId = home.wsId;
    if (standaloneWorkspaceId === team?.workspaceId) standaloneWorkspaceId = null;

    const nextHome = { ...home };
    const binding = {
      botId: cleanBotId || null, botName: cleanBotId ? cleanName : '', sessionId: cleanSid || null,
      standaloneSessionId, standaloneWorkspaceId, updatedAt: Date.now(),
    };
    let nextConfig;
    if (cleanBotId) {
      Object.assign(nextHome, {
        title: '跟大肥鱼说话', sessionId: cleanSid, boundBotId: cleanBotId, boundBotName: cleanName,
        adoptedAt: prev?.sessionId === cleanSid && home.adoptedAt ? home.adoptedAt : new Date().toISOString(),
      });
      delete nextHome.status;
      delete nextHome.archivedAt;
      if (cfg.chat?.rotateAfter !== 0) {
        const chat = cfg.chat ?? {};
        binding.rotation = { hadChat: Object.hasOwn(cfg, 'chat'), present: Object.hasOwn(chat, 'rotateAfter'), value: chat.rotateAfter };
        nextConfig = { ...cfg, chat: { ...chat, rotateAfter: 0 } };
      } else if (prev?.rotation) binding.rotation = prev.rotation;
    } else {
      if (standaloneSessionId) nextHome.sessionId = standaloneSessionId;
      else if (home.boundBotId || home.sessionId === prev?.sessionId || owned(home.sessionId)) delete nextHome.sessionId;
      delete nextHome.boundBotId;
      delete nextHome.boundBotName;
      delete nextHome.adoptedAt;
      if (standaloneWorkspaceId) nextHome.wsId = standaloneWorkspaceId;
      else if (home.wsId === team?.workspaceId) delete nextHome.wsId;
      if (prev?.rotation && cfg.chat?.rotateAfter === 0) {
        nextConfig = { ...cfg, chat: { ...cfg.chat } };
        if (prev.rotation.present) nextConfig.chat.rotateAfter = prev.rotation.value;
        else delete nextConfig.chat.rotateAfter;
        if (!prev.rotation.hadChat && !Object.keys(nextConfig.chat).length) delete nextConfig.chat;
      }
    }

    const unchanged = prev && ['botId', 'sessionId', 'botName', 'standaloneSessionId', 'standaloneWorkspaceId']
      .every((key) => binding[key] === prev[key]) && !nextConfig && JSON.stringify(home) === JSON.stringify(nextHome);
    if (!unchanged) saveFishBinding(root, binding, nextHome, nextConfig);
    live = { runtimeState: 'pending', liveLoaded: false, liveEquipped: false };
    invalidateFishCache();
    const oldParts = Array.isArray(previousSessionIds) ? previousSessionIds.filter((id) => {
      const owner = team?.ownerOf?.(id);
      return owner?.kind === 'bot' && [prev?.botId, cleanBotId].includes(owner.botId);
    }) : [];
    live = await syncLiveFishModules({
      binding, addSessionId: cleanSid || standaloneSessionId,
      removeSessionIds: new Set([prev?.sessionId, home.boundBotId && home.sessionId, standaloneSessionId, ...oldParts]),
    });
    return { ok: true, persisted: true, bound: Boolean(cleanBotId), botId: binding.botId,
      botName: binding.botName, sessionId: binding.sessionId, ...live };
  }

  function fishBinding() {
    const { binding, unreadable } = loadFishSessions();
    if (unreadable || live.reason === 'recovery-failed') {
      return { bound: false, botId: null, botName: '', sessionId: null, persisted: false, unreadable: true,
        runtimeState: 'degraded', liveLoaded: false, liveEquipped: false, reason: live.reason === 'recovery-failed'
          ? live.reason : 'unreadable-binding' };
    }
    if (!binding?.botId || !binding?.sessionId) {
      return { bound: false, botId: null, botName: '', sessionId: null, persisted: Boolean(binding), ...live };
    }
    return {
      bound: true,
      botId: binding.botId,
      botName: binding.botName,
      sessionId: binding.sessionId,
      updatedAt: binding.updatedAt, persisted: true, ...live,
    };
  }

  function isFishSession(sessionId) {
    if (typeof sessionId !== 'string' || !sessionId) return false;
    return loadFishSessions().ids.has(sessionId);
  }

  function inspectPreset(session) {
    const id = session?.header?.id ?? session?.id;
    if (!id) return false;
    if (heartbeatEngineIds.has(id)) return true;
    try {
      const events = typeof session.snapshotEvents === 'function' ? session.snapshotEvents() : session.events;
      if (Array.isArray(events)) {
        for (let i = events.length - 1; i >= 0; i -= 1) {
          const ev = events[i];
          if (ev?.type === 'agent-preset/selected') {
            const preset = selectedPreset(ev);
            if (preset === 'heartbeat') {
              heartbeatEngineIds.add(id);
              return true;
            }
            return false;
          }
        }
      }
    } catch {
      // Ignore read errors on closed sessions.
    }
    return false;
  }

  function isHeartbeatEngineSession(agentOrSessionId) {
    if (!agentOrSessionId) return false;
    if (typeof agentOrSessionId === 'string') return heartbeatEngineIds.has(agentOrSessionId);
    const session = agentOrSessionId.session ?? agentOrSessionId;
    return inspectPreset(session);
  }

  function pruneStaleProactive() {
    const now = Date.now();
    for (const [sid, entry] of activeProactive) {
      if (now - entry.startedAt > PROACTIVE_TTL_MS) activeProactive.delete(sid);
    }
  }

  function notificationOwner(sessionId) {
    try {
      const resolved = team?.resolveOwner?.(sessionId);
      if (resolved && !resolved.known) return null;
      const owner = resolved ? resolved.owner : team?.ownerOf?.(sessionId);
      return { owner, key: JSON.stringify([owner?.kind, owner?.botId ?? owner?.id, owner?.roomId]) };
    } catch {
      return null;
    }
  }

  function notificationTitle(owner, kind) {
    try {
      if (owner?.kind === 'bot') {
        const bot = team?.bot?.(owner.botId ?? owner.id);
        if (bot?.name) return bot.name;
      } else if (owner?.kind === 'room' || owner?.kind === 'member') {
        const room = team?.room?.(owner.roomId ?? owner.id);
        if (room?.name) return room.name;
      }
    } catch {
      // Fallback below.
    }
    return kind === 'fish' ? '大肥鱼' : 'Firefly';
  }

  function notifyProactive(sessionId, owner, kind, text) {
    if (appState !== 'background') return;
    if (heartbeatEngineIds.has(sessionId)) return;
    const cleaned = String(text ?? '').replace(/\s+/g, ' ').trim();
    if (!isSubstantiveReply(cleaned)) return;
    const iosNative = (() => { try { return ctx.get?.('iosNative'); } catch { return undefined; } })();
    if (!iosNative?.invoke) return;
    const botId = owner?.kind === 'bot' ? owner.botId ?? owner.id : undefined;
    const title = notificationTitle(owner, kind);
    const body = cleaned.length > 140 ? `${cleaned.slice(0, 139)}…` : cleaned;
    notificationCounts.requested++;
    void (async () => {
      try {
        const result = await iosNative.invoke('notify', 'schedule', {
          title, body, afterSeconds: 1, sessionId, ...(botId ? { botId } : {}),
        });
        if (typeof result?.id !== 'string' || !result.id) throw new Error('schedule returned no notification ID');
        notificationCounts.scheduled++;
      } catch {
        notificationCounts.failed++;
        logger?.debug?.('companion-bridge: native notification was not scheduled');
      }
    })();
  }

  const disposers = [];

  if (typeof ctx.on === 'function') {
    const offBusy = ctx.on('dsh-fish/busy', (sessionId) => {
      pruneStaleProactive();
      const active = activeProactive.get(sessionId);
      return active?.kind === 'heartbeat' && !active.suppressed && active.grant === heartbeatDelivery(sessionId)
        ? true : undefined;
    });
    if (typeof offBusy === 'function') disposers.push(offBusy);

    const offDisposed = ctx.on('session/disposed', (session) => {
      const sessionId = session?.header?.id ?? session?.id;
      if (!sessionId) return;
      disposedSessions.add(session);
      if (activeProactive.get(sessionId)?.session === session) activeProactive.delete(sessionId);
    });
    if (typeof offDisposed === 'function') disposers.push(offDisposed);

    const offEvent = ctx.on('session/event', (session, event) => {
      const sessionId = session?.header?.id ?? session?.id;
      if (!sessionId || !event || disposedSessions.has(session)) return;
      const type = event.type ?? event.kind;
      const data = event.data ?? event.payload;
      if (type === 'agent-preset/selected') {
        const preset = selectedPreset(event);
        if (preset === 'heartbeat') heartbeatEngineIds.add(sessionId);
        else if (typeof preset === 'string') heartbeatEngineIds.delete(sessionId);
        return;
      }
      if (type === 'turn/start') {
        if (!Number.isSafeInteger(data?.turn) || data.turn <= 0) return;
        pruneStaleProactive();
        const current = activeProactive.get(sessionId);
        if (data.turn <= (proactiveHighWater.get(session) ?? 0)) return;
        proactiveHighWater.set(session, data.turn);
        if (!current || data.turn > current.turn) {
          const owner = notificationOwner(sessionId);
          activeProactive.set(sessionId, { session, turn: data.turn, ownerKey: owner?.key, kind: null,
            suppressed: false, text: '', step: 0, startedAt: Date.now() });
        }
        return;
      }
      const active = activeProactive.get(sessionId);
      if (!active || active.session !== session) return;
      // A suspended app may receive the rest of a turn without another busy
      // check. An expired wake must not post a stale lock-screen notification.
      if (Date.now() - active.startedAt > PROACTIVE_TTL_MS) {
        activeProactive.delete(sessionId);
        return;
      }
      const startsWake = type === 'user/message' && ['heartbeat', 'fish-wake'].includes(data?.source?.kind);
      const checkOwner = active.kind || startsWake;
      const owner = checkOwner ? notificationOwner(sessionId) : undefined;
      if (checkOwner && (!owner || owner.key !== active.ownerKey)) {
        activeProactive.delete(sessionId);
        return;
      }
      if (type === 'user/message') {
        const source = data?.source;
        // Bundled Heartbeat 2.3 delivers the voice turn as a snapshot as well;
        // the typed section identifies expression separately from time context.
        const heartbeatExpression = source?.kind === 'heartbeat' && source.plugin === 'heartbeat' &&
          Array.isArray(source.sections) && source.sections.some((section) => section?.name === 'heartbeat' && section.text === 'expression');
        if (source?.kind === 'runtime-context' || (source?.form === 'snapshot' && COMPANION_CONTEXT_SOURCES.has(source.kind)) ||
            (source?.kind === 'heartbeat' && source.form === 'snapshot' && !heartbeatExpression)) return;
        const kind = source?.kind === 'heartbeat' ? 'heartbeat' : source?.kind === 'fish-wake' ? 'fish' : null;
        // A normal message or two different wake sources makes the reply ambiguous.
        // Do not send that turn's text to the lock screen, even if more wakes arrive.
        if (!kind || (active.kind && active.kind !== kind)) active.suppressed = true;
        else if (!active.suppressed) active.kind = kind;
        if (kind === 'heartbeat' && !active.suppressed) {
          const grant = heartbeatDelivery(sessionId);
          if (!grant || ((grant.startsWith('2:') || source.fireflyDeliveryGrant !== undefined) && source.fireflyDeliveryGrant !== grant)
              || (active.grant && active.grant !== grant)) active.suppressed = true;
          else active.grant = grant;
        }
        if (active.suppressed) active.text = '';
        return;
      }
      if (type === 'assistant/message') {
        if (!active.kind || active.suppressed || data?.turn !== active.turn || data.interrupted ||
            !Number.isSafeInteger(data.step) || data.step <= active.step) return;
        active.step = data.step;
        // Use the last settled assistant message only; message/end can mirror it.
        active.text = extractText(data).trim();
        return;
      }
      if (type === 'turn/end' && data?.turn === active.turn) {
        activeProactive.delete(sessionId);
        if (data.reason?.kind !== 'completed' || !active.kind || active.suppressed) return;
        // Native notifications are independent of the plugin's desktop hint.
        if (active.kind === 'heartbeat' && active.grant !== heartbeatDelivery(sessionId)) return;
        notifyProactive(sessionId, owner?.owner, active.kind, active.text);
      }
    });
    if (typeof offEvent === 'function') disposers.push(offEvent);
  }

  return {
    isFishSession,
    isHeartbeatEngineSession,
    bindFishBot,
    fishBinding,
    setLifecycle({ state } = {}) {
      if (state === 'foreground') invalidateFishCache();
      if (state === 'foreground' || state === 'background') appState = state;
      return { state: appState };
    },
    meta() {
      const fish = loadFishSessions();
      const binding = fish.binding;
      const hiddenFishSessionIds = [];
      const hiddenFishWorkspaceIds = [];
      if (binding?.botId) {
        if (binding.standaloneSessionId && binding.standaloneSessionId !== binding.sessionId) {
          hiddenFishSessionIds.push(binding.standaloneSessionId);
        }
        const wsToHide = binding.standaloneWorkspaceId;
        if (wsToHide && wsToHide !== team?.workspaceId) {
          hiddenFishWorkspaceIds.push(wsToHide);
        }
      }
      return {
        fishRuntime: live,
        chatPlugins: Object.fromEntries(chatPluginStatus),
        fishHomeSessionId: fish.homeId || null,
        fishSessionIds: [...fish.ids],
        fishBoundBotId: binding?.botId || null,
        fishBoundBotName: binding?.botName || '',
        fishBoundSessionId: binding?.sessionId || null,
        hiddenFishSessionIds,
        hiddenFishWorkspaceIds,
        heartbeatEngineIds: [...heartbeatEngineIds],
        appState,
        proactiveNotifications: notificationStatus(),
      };
    },
    readHeartbeatBook({ name } = {}) {
      const fileName = HEARTBEAT_BOOKS[String(name ?? '')];
      if (!fileName) return { exists: false, name: String(name ?? ''), content: '' };
      const fullPath = path.join(heartbeatDataDir(), fileName);
      try {
        const stat = fs.statSync(fullPath);
        const content = fs.readFileSync(fullPath, 'utf8');
        return { exists: true, name: String(name), content, updatedAt: Math.round(stat.mtimeMs) };
      } catch {
        return { exists: false, name: String(name), content: '' };
      }
    },
    dispose() {
      activeProactive.clear();
      for (const off of disposers) {
        try { off(); } catch { /* ignore */ }
      }
    },
  };
}
