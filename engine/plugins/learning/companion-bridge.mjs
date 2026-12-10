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

const SILENT_RE = /^\s*(?:本轮沉默[。.!！]?|\[silent\]|\(silent\))\s*$/i;
const PROACTIVE_TTL_MS = 10 * 60_000;
const COMPANION_CONTEXT_SOURCES = new Set([
  'ds-bot-own-memory', 'ds-bot-group-memory', 'ds-bot-group-memory-review',
  'ds-bot-memory-update', 'ds-bot-memory-recall',
]);
const FISH_BINDING_FILE = 'firefly-bot-binding.json';
const HEARTBEAT_BOOKS = {
  ledger: 'ledger.md',
  'ledger-done': 'ledger-done.md',
  corrections: 'corrections.md',
  'corrections-done': 'corrections-done.md',
  excerpts: 'excerpts.md',
};

function fishRootDir() {
  if (process.env.DSH_FISH_HOME) return process.env.DSH_FISH_HOME;
  return path.join(os.homedir(), '.dsh-fish');
}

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

function readBindingInput(file) {
  try {
    const value = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new TypeError('expected an object');
    return value;
  } catch (error) {
    if (error?.code === 'ENOENT') return null;
    throw new Error(`Cannot bind fish: ${path.basename(file)} could not be read as a JSON object.`, { cause: error });
  }
}

function writeJsonAtomic(file, data) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify(data, null, 2)}\n`, 'utf8');
  fs.renameSync(tmp, file);
}

function findFishPackageDir() {
  const candidates = [];
  if (process.env.DSH_FISH_PKG_DIR) candidates.push(process.env.DSH_FISH_PKG_DIR);
  const dshHome = process.env.DSH_HOME || path.join(os.homedir(), '.dsh');
  candidates.push(
    path.join(dshHome, 'profiles', 'web', '.firefly-chat', 'node_modules', '@ssamurias', 'dsh-fish'),
    path.join(dshHome, 'profiles', 'web', 'node_modules', '@ssamurias', 'dsh-fish'),
    path.join(dshHome, '.firefly-chat', 'node_modules', '@ssamurias', 'dsh-fish'),
    path.join(dshHome, 'node_modules', '@ssamurias', 'dsh-fish'),
  );
  for (const dir of candidates) {
    if (!dir) continue;
    try {
      const real = fs.realpathSync(dir);
      if (fs.existsSync(path.join(real, 'lib', 'restrict.js'))) return real;
    } catch {
      // Candidate does not exist.
    }
  }
  return null;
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

  function decodeFishBinding(raw) {
    if (!raw || typeof raw !== 'object') return null;
    return {
      botId: typeof raw.botId === 'string' && raw.botId ? raw.botId : null,
      botName: typeof raw.botName === 'string' ? raw.botName : '',
      sessionId: typeof raw.sessionId === 'string' && raw.sessionId ? raw.sessionId : null,
      standaloneSessionId: typeof raw.standaloneSessionId === 'string' && raw.standaloneSessionId ? raw.standaloneSessionId : null,
      standaloneWorkspaceId: typeof raw.standaloneWorkspaceId === 'string' && raw.standaloneWorkspaceId ? raw.standaloneWorkspaceId : null,
      updatedAt: Number(raw.updatedAt ?? 0) || 0,
    };
  }

  function readFishBinding() {
    return decodeFishBinding(readJsonSafe(path.join(fishRootDir(), FISH_BINDING_FILE)));
  }

  function loadFishSessions() {
    const now = Date.now();
    if (now - fishCache.at < 1_000) return fishCache;
    const root = fishRootDir();
    const ids = new Set();
    let homeId = '';
    let wsId = '';
    const home = readJsonSafe(path.join(root, 'home.json'));
    if (home?.sessionId) {
      homeId = String(home.sessionId);
      ids.add(homeId);
    }
    if (home?.wsId) wsId = String(home.wsId);
    const binding = readFishBinding();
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

  async function syncLiveFishModules({ addSessionId = '', removeSessionIds = [] } = {}) {
    const pkgDir = findFishPackageDir();
    if (!pkgDir) return { loaded: false, equipped: false };
    const root = fishRootDir();
    const herDir = path.join(root, 'home');
    try {
      const [restrictMod, claimMod, identityMod] = await Promise.all([
        import(pathToFileURL(path.join(pkgDir, 'lib', 'restrict.js')).href),
        import(pathToFileURL(path.join(pkgDir, 'lib', 'claim.js')).href),
        import(pathToFileURL(path.join(pkgDir, 'lib', 'identity.js')).href),
      ]);
      const scopeChanged = restrictMod.syncFireflyBotToolScope?.(root);
      for (const oldId of removeSessionIds) {
        if (!oldId || oldId === addSessionId) continue;
        try { restrictMod.forgetHerSession?.(oldId, herDir); } catch { /* ignore */ }
        try { identityMod.detachOutside?.(oldId); } catch { /* ignore */ }
      }
      let equipped = false;
      if (addSessionId) {
        try { restrictMod.rememberHerSession?.(addSessionId, herDir); } catch { /* ignore */ }
        try { equipped = Boolean(claimMod.equipClaimed?.(addSessionId)); } catch { /* ignore */ }
      }
      if (scopeChanged) {
        // The next turn also reads the derived identity from disk. Regenerate it
        // when binding/unbinding, so the old tool list cannot contradict the host.
        const { refreshSelfDoc } = await import(pathToFileURL(path.join(pkgDir, 'lib', 'selfdoc.js')).href);
        const doc = await refreshSelfDoc(root);
        if (!doc.ok) logger?.debug?.('companion-bridge: dsh-fish identity refresh skipped', doc.why);
      }
      return { loaded: true, equipped };
    } catch (err) {
      logger?.debug?.(`companion-bridge: live dsh-fish sync skipped: ${err?.message ?? err}`);
      return { loaded: false, equipped: false };
    }
  }

  function bindFishBot(input) {
    const binding = pendingFishBinding.then(() => applyFishBinding(input));
    pendingFishBinding = binding.catch(() => {});
    return binding;
  }

  async function applyFishBinding({ botId = '', sessionId = '', botName = '', previousSessionIds = [] } = {}) {
    const cleanBotId = typeof botId === 'string' ? botId.trim() : '';
    const cleanSid = typeof sessionId === 'string' ? sessionId.trim() : '';
    const cleanName = typeof botName === 'string' ? botName.trim() : '';
    if (Boolean(cleanBotId) !== Boolean(cleanSid)) throw new Error('Cannot bind fish: both Bot and session are required.');
    if (cleanBotId) {
      const owner = team?.ownerOf?.(cleanSid);
      if (owner?.kind !== 'bot' || owner.botId !== cleanBotId) {
        throw new Error('Cannot bind fish: the session does not belong to the selected Bot.');
      }
    }
    const root = fishRootDir();
    fs.mkdirSync(root, { recursive: true });
    const homeFile = path.join(root, 'home.json');
    const cfgFile = path.join(root, 'config.json');
    const bindingFile = path.join(root, FISH_BINDING_FILE);
    // Read every file this operation can replace before the first write. Missing
    // files are valid on first use; malformed or inaccessible files are not.
    const home = readBindingInput(homeFile) ?? {};
    const prev = decodeFishBinding(readBindingInput(bindingFile));
    const cfg = cleanBotId && cleanSid ? readBindingInput(cfgFile) ?? {} : {};

    const isBotOwned = (sid) => {
      if (!sid) return false;
      try { return team?.ownerOf?.(sid)?.kind === 'bot'; } catch { return false; }
    };

    let standaloneSessionId = prev?.standaloneSessionId || null;
    if (home?.sessionId && String(home.sessionId) !== cleanSid && !isBotOwned(String(home.sessionId))) {
      standaloneSessionId = String(home.sessionId);
    }
    let standaloneWorkspaceId = prev?.standaloneWorkspaceId || null;
    if (home?.wsId && String(home.wsId) !== team?.workspaceId) {
      standaloneWorkspaceId = String(home.wsId);
    }

    if (!cleanBotId || !cleanSid) {
      const toRemove = [prev?.sessionId, ...(Array.isArray(previousSessionIds) ? previousSessionIds : [])].filter(Boolean);
      const nextBinding = {
        botId: null,
        botName: '',
        sessionId: null,
        standaloneSessionId,
        standaloneWorkspaceId,
        updatedAt: Date.now(),
      };
      writeJsonAtomic(bindingFile, nextBinding);
      if (standaloneSessionId) {
        const restoredHome = { ...home, sessionId: standaloneSessionId };
        delete restoredHome.boundBotId;
        delete restoredHome.boundBotName;
        writeJsonAtomic(homeFile, restoredHome);
      }
      await syncLiveFishModules({ addSessionId: standaloneSessionId || '', removeSessionIds: toRemove });
      invalidateFishCache();
      return { ok: true, bound: false, botId: null, botName: '', sessionId: null };
    }

    // Bind dsh-fish directly to the selected Bot's live session:
    // - Preserve `title: '跟大肥鱼说话'` in home.json so upstream ensureTalkSessionOnce does
    //   not attempt to rename the Bot's underlying DSH session on boot.
    // - Synchronize the Fish tool scope for this Bot without changing the stored
    //   standalone whitelist settings.
    // - Disable upstream 40-turn room rotation (`chat.rotateAfter = 0`) because ds-bot manages
    //   Bot segment rotation and FishBotBindings follows every new segment automatically.
    const nextHome = {
      ...home,
      sessionId: cleanSid,
      title: '跟大肥鱼说话',
      adoptedAt: new Date().toISOString(),
      boundBotId: cleanBotId,
      boundBotName: cleanName,
    };
    delete nextHome.status;
    delete nextHome.archivedAt;
    writeJsonAtomic(homeFile, nextHome);

    if (cfg?.chat?.rotateAfter !== 0) {
      const nextCfg = {
        ...cfg,
        chat: { ...(cfg.chat && typeof cfg.chat === 'object' ? cfg.chat : {}), rotateAfter: 0 },
      };
      writeJsonAtomic(cfgFile, nextCfg);
    }

    const nextBinding = {
      botId: cleanBotId,
      botName: cleanName,
      sessionId: cleanSid,
      standaloneSessionId,
      standaloneWorkspaceId,
      updatedAt: Date.now(),
    };
    writeJsonAtomic(bindingFile, nextBinding);

    const toRemove = [
      prev?.sessionId,
      standaloneSessionId,
      ...(Array.isArray(previousSessionIds) ? previousSessionIds : []),
    ].filter((id) => id && id !== cleanSid);
    const live = await syncLiveFishModules({ addSessionId: cleanSid, removeSessionIds: toRemove });
    invalidateFishCache();
    return {
      ok: true,
      bound: true,
      botId: cleanBotId,
      botName: cleanName,
      sessionId: cleanSid,
      liveLoaded: live.loaded,
      liveEquipped: live.equipped,
    };
  }

  function fishBinding() {
    const binding = loadFishSessions().binding;
    if (!binding?.botId || !binding?.sessionId) {
      return { bound: false, botId: null, botName: '', sessionId: null };
    }
    return {
      bound: true,
      botId: binding.botId,
      botName: binding.botName,
      sessionId: binding.sessionId,
      updatedAt: binding.updatedAt,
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
      return active?.kind === 'heartbeat' ? true : undefined;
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
        const wsToHide = binding.standaloneWorkspaceId || fish.wsId;
        if (wsToHide && wsToHide !== team?.workspaceId) {
          hiddenFishWorkspaceIds.push(wsToHide);
        }
      }
      return {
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
