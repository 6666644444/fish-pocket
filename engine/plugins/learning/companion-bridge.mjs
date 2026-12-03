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

const SILENT_RE = /^\s*(?:本轮沉默[。.!！]?|\[silent\]|\(silent\))\s*$/i;
const PROACTIVE_TTL_MS = 10 * 60_000;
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

function extractText(data) {
  if (!data) return '';
  if (typeof data === 'string') return data;
  const content = data.content ?? data.parts ?? data.message;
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

export function createCompanionBridge(ctx, { team, logger } = {}) {
  const heartbeatEngineIds = new Set();
  const activeProactive = new Map();
  let appState = 'foreground';
  let fishCache = { at: 0, homeId: '', ids: new Set() };

  function loadFishSessions() {
    const now = Date.now();
    if (now - fishCache.at < 1_000) return fishCache;
    const root = fishRootDir();
    const ids = new Set();
    let homeId = '';
    const home = readJsonSafe(path.join(root, 'home.json'));
    if (home?.sessionId) {
      homeId = String(home.sessionId);
      ids.add(homeId);
    }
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
    fishCache = { at: now, homeId, ids };
    return fishCache;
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
            const preset = ev.data?.presetId ?? ev.payload?.presetId ?? ev.data?.id;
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

  function notificationTitle(sessionId, kind) {
    try {
      const owner = team?.ownerOf?.(sessionId);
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

  function notifyProactive(sessionId, kind, text) {
    if (appState !== 'background') return;
    if (heartbeatEngineIds.has(sessionId)) return;
    const cleaned = String(text ?? '').replace(/\s+/g, ' ').trim();
    if (!isSubstantiveReply(cleaned)) return;
    const iosNative = (() => { try { return ctx.get?.('iosNative'); } catch { return undefined; } })();
    if (!iosNative?.invoke) return;
    let botId;
    try {
      const owner = team?.ownerOf?.(sessionId);
      if (owner?.kind === 'bot') botId = owner.botId ?? owner.id;
    } catch { /* ignore */ }
    const title = notificationTitle(sessionId, kind);
    const body = cleaned.length > 140 ? `${cleaned.slice(0, 139)}…` : cleaned;
    void iosNative.invoke('notify', 'schedule', {
      title,
      body,
      afterSeconds: 1,
      sessionId,
      ...(botId ? { botId } : {}),
    }).catch((err) => {
      logger?.debug?.(`companion-bridge: notify skipped: ${err?.message ?? err}`);
    });
  }

  const disposers = [];

  if (typeof ctx.on === 'function') {
    const offBusy = ctx.on('dsh-fish/busy', (sessionId) => {
      pruneStaleProactive();
      const active = activeProactive.get(sessionId);
      return active?.kind === 'heartbeat' ? true : undefined;
    });
    if (typeof offBusy === 'function') disposers.push(offBusy);

    const offEvent = ctx.on('session/event', (session, event) => {
      const sessionId = session?.header?.id ?? session?.id;
      if (!sessionId || !event) return;
      const type = event.type ?? event.kind;
      const data = event.data ?? event.payload;
      if (type === 'agent-preset/selected') {
        const preset = data?.presetId ?? data?.id;
        if (preset === 'heartbeat') heartbeatEngineIds.add(sessionId);
        return;
      }
      if (type === 'user/message') {
        const src = data?.source;
        if (src?.kind === 'heartbeat' && src?.form !== 'snapshot') {
          activeProactive.set(sessionId, { kind: 'heartbeat', text: '', startedAt: Date.now() });
        } else if (src?.kind === 'fish-wake') {
          activeProactive.set(sessionId, { kind: 'fish', text: '', startedAt: Date.now() });
        }
        return;
      }
      const active = activeProactive.get(sessionId);
      if (!active) return;
      if (type === 'assistant/message' || type === 'message/end') {
        const chunk = extractText(data).trim();
        if (chunk) active.text = active.text ? `${active.text}\n${chunk}` : chunk;
        return;
      }
      if (type === 'turn/end') {
        activeProactive.delete(sessionId);
        const reasonKind = data?.reason?.kind ?? data?.kind ?? 'completed';
        if (reasonKind !== 'completed') return;
        let reply = active.text;
        if (!reply && typeof session?.snapshotEvents === 'function') {
          try {
            const evs = session.snapshotEvents();
            for (let i = evs.length - 1; i >= 0; i -= 1) {
              const t = evs[i]?.type ?? evs[i]?.kind;
              if (t === 'user/message') break;
              if (t === 'assistant/message') {
                const txt = extractText(evs[i]?.data ?? evs[i]?.payload).trim();
                if (txt) { reply = txt; break; }
              }
            }
          } catch { /* ignore */ }
        }
        notifyProactive(sessionId, active.kind, reply);
      }
    });
    if (typeof offEvent === 'function') disposers.push(offEvent);
  }

  return {
    isFishSession,
    isHeartbeatEngineSession,
    setLifecycle({ state } = {}) {
      if (state === 'foreground' || state === 'background') appState = state;
      return { state: appState };
    },
    meta() {
      const fish = loadFishSessions();
      return {
        fishHomeSessionId: fish.homeId || null,
        fishSessionIds: [...fish.ids],
        heartbeatEngineIds: [...heartbeatEngineIds],
        appState,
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
