// Read-only DS Bot state adapter. DS Bot 0.3.x stores openParts; 0.4.x folds
// them into segments and tracks background tasks separately. Firefly never
// rewrites state.json and lets the DS Bot host run its own migrations.
import fs from 'node:fs';
import path from 'node:path';

/** The team file under a DSH home. */
export const teamFile = (home) => path.join(home, 'bot', 'state.json');

const sessionIdOf = (value) => {
  if (typeof value === 'string' && value) return value;
  if (value && typeof value === 'object' && typeof value.id === 'string' && value.id) return value.id;
  return undefined;
};

/**
 * Index a saved team. Returns lookups by Session id:
 * - { kind: 'bot', botId }              a Bot's own chat (any part)
 * - { kind: 'member', botId, roomId }   a member's group Session (any part)
 * - { kind: 'room', roomId }            a group's own Session (any part)
 * - { kind: 'task', botId, roomId? }    work spawned outside the foreground chat
 * and the Bots and rooms themselves (names, admin, members, mode).
 */
export function indexTeam(state) {
  const sessions = new Map();
  const bots = new Map();
  const rooms = new Map();
  const put = (id, owner) => { const sid = sessionIdOf(id); if (sid && !sessions.has(sid)) sessions.set(sid, owner); };
  const segmentsOf = (list) => (Array.isArray(list) ? list : []).map((s) => s?.sessionId ?? s);
  const tasks = [];
  for (const [key, bot] of Object.entries(state?.bots ?? {})) {
    if (!bot || typeof bot !== 'object') continue;
    const botId = sessionIdOf(bot.id) ?? key;
    bots.set(botId, { id: botId, name: typeof bot.name === 'string' ? bot.name : botId });
    const owner = { kind: 'bot', botId };
    put(bot.sessionId ?? botId, owner);
    put(botId, owner);
    if (Array.isArray(bot.tasks)) for (const task of bot.tasks) tasks.push({ botId, task });
    for (const s of segmentsOf(bot.segments)) put(s, owner);
    for (const part of Array.isArray(bot.openParts) ? bot.openParts : []) {
      put(part?.sessionId, owner);
      for (const s of segmentsOf(part?.segments)) put(s, owner);
    }
  }
  for (const [key, room] of Object.entries(state?.rooms ?? {})) {
    if (!room || typeof room !== 'object') continue;
    const roomId = sessionIdOf(room.id) ?? key;
    const members = (Array.isArray(room.members) ? room.members : []).map((m) => sessionIdOf(m)).filter(Boolean);
    const admin = sessionIdOf(room.admin);
    rooms.set(roomId, {
      id: roomId,
      name: typeof room.name === 'string' ? room.name : roomId,
      members,
      admin: admin && members.includes(admin) ? admin : undefined,
      mode: admin ? (room.mode === 'everyone' ? 'everyone' : 'admin') : 'everyone',
    });
    for (const [botId, sid] of Object.entries(room.sessions ?? {})) put(sid, { kind: 'member', botId, roomId });
    for (const [botId, list] of Object.entries(room.segments ?? {})) for (const s of segmentsOf(list)) put(s, { kind: 'member', botId, roomId });
    const own = { kind: 'room', roomId };
    put(room.sessionId ?? roomId, own);
    for (const s of segmentsOf(room.parts)) put(s, own);
  }
  // Foreground owners have precedence over stale or partially migrated task IDs.
  for (const { botId, task } of tasks) {
    if (!task || typeof task !== 'object') continue;
    const roomId = sessionIdOf(task.roomId);
    const owner = { kind: 'task', botId, ...(roomId ? { roomId } : {}) };
    put(task.sessionId, owner);
    for (const s of segmentsOf(task.segments)) put(s, owner);
  }
  return { sessions, bots, rooms };
}

const EMPTY = Object.freeze({ sessions: new Map(), bots: new Map(), rooms: new Map() });
const isRecord = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const hasReadableOwnerTables = (state) => isRecord(state) && ['bots', 'rooms'].every((key) =>
  !Object.hasOwn(state, key) || (isRecord(state[key]) && Object.values(state[key]).every(isRecord)));

/** The team as it is now, re-read only when the file changed. */
export class TeamIndex {
  /** @param {() => string} file */
  constructor(file) {
    this.file = file;
    this.stamp = '';
    this.index = EMPTY;
    this.readable = true;
  }

  current() {
    let stat;
    try { stat = fs.statSync(this.file()); } catch (error) {
      this.stamp = '';
      this.index = EMPTY;
      this.readable = error?.code === 'ENOENT';
      return this.index;
    }
    const stamp = `${stat.ino}:${stat.ctimeMs}:${stat.mtimeMs}:${stat.size}`;
    if (stamp === this.stamp) return this.index;
    try {
      const state = JSON.parse(fs.readFileSync(this.file(), 'utf8'));
      // DS Bot's own loader may normalize damaged tables later. Until then,
      // a syntactically readable file is not proof that a chat has no owner.
      this.readable = hasReadableOwnerTables(state);
      this.index = this.readable ? indexTeam(state) : EMPTY;
      if (this.readable) {
        this.index.workspaceId = typeof state.workspaceId === 'string' ? state.workspaceId : undefined;
        this.index.currentSessions = new Map(Object.entries(state.bots ?? {}).map(([key, bot]) =>
          [sessionIdOf(bot.id) ?? key, sessionIdOf(bot.sessionId)]));
      }
    } catch {
      this.index = EMPTY;
      this.readable = false;
    }
    this.stamp = stamp;
    return this.index;
  }

  /** What `sessionId` is in the team, or undefined for a plain conversation. */
  ownerOf(sessionId) {
    return typeof sessionId === 'string' ? this.current().sessions.get(sessionId) : undefined;
  }

  /** Consumers that change a request must not mistake an unreadable team for an ordinary chat. */
  resolveOwner(sessionId) {
    const owner = this.ownerOf(sessionId);
    return { known: typeof sessionId === 'string' && this.readable, owner };
  }

  currentBotSession(id) { return this.current().currentSessions?.get(id); }
  get workspaceId() { return this.current().workspaceId; }
  bot(botId) { return this.current().bots.get(botId); }
  room(roomId) { return this.current().rooms.get(roomId); }
}

// The 0.4.x delivery contract marks snapshots, host notices and separate
// memory material as user-shaped messages for serialization, not user turns.
const contextKinds = new Set([
  'working-directory', 'runtime-context', 'time-context', 'ds-bot-time-context',
  'bot-memory', 'skill-catalog', 'compact-checkpoint', 'snapshot', 'ds-bot-forwarded',
  'ds-bot-own-memory', 'ds-bot-group-memory', 'ds-bot-group-memory-review',
  'ds-bot-memory-update', 'ds-bot-memory-recall', 'btw-context',
]);
const silentBotRoles = new Set(['note', 'cancelled', 'stopped']);

export function isBotContext(source) {
  return source?.form === 'snapshot' || contextKinds.has(source?.kind)
    || (source?.kind === 'bot' && (source.silent === true || silentBotRoles.has(source.role)));
}

/** DS Bot encloses the current round separately from quoted history and recalled memory. */
export function roomUserText(source, text) {
  if (source?.kind !== 'bot' || source.form !== 'relay' || source.role !== 'room'
    || source.askedBy || source.resumed || source.deferred || source.retried) return '';
  const current = text.match(/(?:^|\n\n)This round so far[^\n]*\(oldest first\):\n(.*?)(?=\n\n|$)/s)?.[1];
  return current?.match(/^User: .+/gm)?.at(-1)?.slice('User: '.length).trim() ?? '';
}
