import { conversationOnly, LAYOUT_GUIDE } from './layout-guide.mjs';
import { learningOwner } from './dsbot.mjs';
import { LearningError } from './store.mjs';
import { onCall } from '../ios-call/index.mjs';
import { isBotContext } from '../../runtime/bot-compatibility.mjs';
import { clearClaimedTurnMessage, recordClaimedTurnMessage, registerMoodLearningGate } from '../../runtime/chat-plugin-support.mjs';

const TONE_TOOLS = new Set(['fish_tone', 'fish_grammar', 'fish_judge', 'fish_flavor', 'fish_meme']);
const TONE_SKILL = 'fish-sense';
const TONE_VOICE = 'fish-tone:voice';
const TONE_FLAVOR = 'fish-tone:flavor';
const BOT_TEAM_RULES = 'bot-team-rules';
const PERSONA_PREFIX = 'deployment:persona-prefix';
const MEME_LOOKUP = 'search_meme_wiki';
const MEME_FEEDBACK = 'feedback_meme_wiki';
const BOT_MEMORY_WRITES = new Set(['bot_remember', 'bot_forget']);
const OPTIONS = ['memePrefetch', 'toneOriginal', 'intelligentLayout'];
// The capability is available in ordinary local chat by default. An explicit
// `0` in the learning database continues to win, so existing users who turned
// it off are not silently opted back in.
const OPTION_DEFAULTS = { memePrefetch: true, toneOriginal: true, intelligentLayout: true };

// SessionModel.prompt sends a UUID; DSH preserves it as source.rpcId.
// IM, API, handoffs and Mini Apps can also arrive as role=user.
const COMPOSER_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function softenBotPersonaPrefix(text) {
  if (typeof text !== 'string' || !text) return text;
  return text.replace(
    /^You are a coding agent powered by the (\{\{model\}\}) model\.(?=\n|$)/,
    'You are a personal AI assistant powered by the $1 model.',
  );
}

const TONE_PROMPT = [
  'Use the bot’s established voice and the user’s language. Make ordinary chat natural and conversational.',
  'Keep technical or formal answers clear and accurate as the task requires.',
  'Use fish_tone, fish_grammar, fish_judge, or the fish-sense skill only if the user explicitly requests a rewrite or style review.',
].join(' ');
const VOICE_PRIORITY_PROMPT = [
  '按用户设定保持自己的表达习惯。语气和风味用来选择怎么说；心情是当前表达的背景，不改变对用户的关心或处理任务的认真程度。',
  '闲聊接住对方提到的具体事，可以自然分享相关看法，有分歧就说依据。共同经历以可核对的记录为准。做正事仍用同一个声音，按任务需要给出证据、结构和完整交付。',
].join('\n');
const MEME_PROMPT = '用户问梗，或不理解某个用语确实影响回应时，可用 search_meme_wiki 核实。词条按语境使用，需要解释时再解释。';
const MOOD_EVIDENCE = '\n额外判断规则：语气词、停顿、口头禅、标点、表情符号、句子长短和口语化写法都不单独作为情绪变化的证据。根据对话中明确的事件、持续反应和实际含义判定；证据不足时维持原状态。学习模式提示、工具输出和其他插件的格式提示不计入判断。';

function toneKey({ kind, id }) {
  if ((kind !== 'bot' && kind !== 'room') || typeof id !== 'string' || !id.trim() || id.length > 512) {
    throw new LearningError('invalid', 'choose a Bot or group chat');
  }
  return `chat_plugin_tone:${kind}:${id}`;
}

export function tonePreference(store, target) {
  const row = store.db.prepare('SELECT value FROM meta WHERE key = ?').get(toneKey(target));
  return { enabled: row ? row.value === '1' : process.env.FIREFLY_DEFAULT_BOT_TONE === '1' };
}

export function setTonePreference(store, target) {
  const key = toneKey(target);
  if (typeof target.enabled !== 'boolean') throw new LearningError('invalid', 'enabled must be a boolean');
  store.db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run(key, target.enabled ? '1' : '0');
  return { enabled: target.enabled };
}

function chatOption(store, key) {
  const row = store.db.prepare('SELECT value FROM meta WHERE key = ?').get(`chat_plugin_option:${key}`);
  return row ? row.value === '1' : Boolean(OPTION_DEFAULTS[key]);
}

export function chatPluginPreferences(store) {
  return Object.fromEntries(OPTIONS.map((key) => [key, chatOption(store, key)]));
}

export function setChatPluginPreference(store, { key, enabled }) {
  if (!OPTIONS.includes(key) || typeof enabled !== 'boolean') {
    throw new LearningError('invalid', 'choose a chat plugin setting and a boolean value');
  }
  const record = `chat_plugin_option:${key}`;
  store.db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run(record, enabled ? '1' : '0');
  return chatPluginPreferences(store);
}

function pausedForLearning(store, team, owner) {
  if (owner.kind === 'unknown') return true;
  if (owner.kind === 'session') return Boolean(store.getSessionMode({ sessionId: owner.id }));
  if (owner.kind === 'bot') return Boolean(store.getOwnerMode(owner));
  if (owner.kind === 'task') return false;
  return Boolean(team.room(owner.id)?.admin && store.getOwnerMode({ kind: 'room', id: owner.id }));
}

async function* pausedMoodStream() {
  yield { type: 'finish', reason: { kind: 'aborted', failure: {
    code: 'ABORTED', message: 'Learning mode pauses mood judgement.',
  } } };
}

export function installChatPluginPolicies(ctx, open, team, companion = null, proposals = null) {
  const moodScopes = new WeakMap();
  const delegated = (agent) => agent?.session?.header?.origin === 'subagent'
    || agent?.session?.header?.delegationDepth > 0;
  const option = (key) => {
    try { return chatOption(open(), key); } catch { return false; }
  };
  const isHeartbeatEngine = (agentOrId) => {
    try { return Boolean(companion?.isHeartbeatEngineSession?.(agentOrId)); } catch { return false; }
  };
  const isFish = (sessionId) => {
    try { return Boolean(companion?.isFishSession?.(sessionId)); } catch { return false; }
  };
  const isStandaloneFish = (sessionId) => {
    if (!isFish(sessionId)) return false;
    try { return learningOwner(team, sessionId).kind !== 'bot'; } catch { return true; }
  };
  const learning = (sessionId) => {
    if (!sessionId) return false;
    try { return pausedForLearning(open(), team, learningOwner(team, sessionId)); } catch { return false; }
  };
  const moodBlocked = (sessionId, agent) => delegated(agent) || learning(sessionId) || isHeartbeatEngine(agent ?? sessionId) || isStandaloneFish(sessionId);
  const moodOwner = (sessionId) => {
    try {
      const { kind, id, botId } = learningOwner(team, sessionId);
      if (kind === 'unknown') return undefined;
      return JSON.stringify([kind, id, botId]);
    } catch { return undefined; }
  };
  const tone = (agent) => {
    const sessionId = agent?.session?.id;
    if (!sessionId || delegated(agent)) return false;
    if (isHeartbeatEngine(agent) || isStandaloneFish(sessionId)) return false;
    try {
      const owner = learningOwner(team, sessionId);
      if (owner.kind !== 'bot' && owner.kind !== 'room') return false;
      const store = open();
      return tonePreference(store, owner).enabled && !pausedForLearning(store, team, owner);
    } catch {
      return false;
    }
  };
  const memePrefetch = (agent) => {
    const session = agent?.session;
    return Boolean(session?.id && !delegated(agent)
      && !isHeartbeatEngine(agent)
      && option('memePrefetch') && !learning(session.id));
  };

  // DSH claims input before assembly and appends user/message afterwards.
  // Retain only routing flags, never the text. A mixed delivery is not a private
  // composer turn, even if one of the messages came from the local user.
  const layoutTurns = new WeakMap();
  const clearLayout = (session, turn) => {
    if (turn === undefined || layoutTurns.get(session)?.turn === turn) layoutTurns.delete(session);
  };
  const layoutAllowed = (agent) => {
    const session = agent?.session;
    const claim = layoutTurns.get(session);
    if (!claim?.direct || !claim.enabled || claim.conversational || claim.agent !== agent || delegated(agent)) return false;
    try {
      const { id, header } = session;
      if (!header?.cwd || /^\/home\/dsh\/apps(?:\/|$)/.test(header.cwd)
        || onCall(id) || companion?.isHeartbeatEngineSession?.(agent)) return false;
      const { known, owner } = team.resolveOwner(id);
      if (!known) return false;
      if (!owner) return !companion?.isFishSession?.(id);
      return owner.kind === 'bot' && (team.currentBotSession(owner.botId) ?? owner.botId) === id;
    } catch { return false; }
  };

  ctx.on('agent/inbox/claimed', ({ agent, message, turn } = {}) => {
    recordClaimedTurnMessage(agent?.session?.id ?? agent?.id, message, turn);
    const session = agent?.session;
    if (!session?.id || !Number.isSafeInteger(turn)) return;
    const previous = layoutTurns.get(session);
    if (previous && previous.turn !== turn) layoutTurns.delete(session);
    const source = message?.source;
    if (message?.role !== 'user' || isBotContext(source)) return;
    const direct = source?.kind === 'user' && source.principal === undefined && source.imOrigin === undefined
      && !source.handoff && typeof source.rpcId === 'string' && COMPOSER_ID.test(source.rpcId)
      && (previous?.turn !== turn || previous.direct);
    // Preference changes take effect on the next direct turn, not between successive
    // requests in the same tool chain. Other routing/ownership checks stay live.
    const enabled = direct && (previous?.turn === turn ? previous.enabled : option('intelligentLayout'));
    // Coalesced messages may include both a social turn and a task. Suppress
    // the guide only if every admitted user message is conversational.
    const conversational = direct && enabled && (previous?.turn !== turn || previous.conversational)
      && conversationOnly(message, name => {
        try {
          const owner = team.ownerOf(session.id);
          return owner?.kind === 'bot' && team.bot(owner.botId)?.name?.normalize('NFKC') === name;
        } catch { return false; }
      });
    layoutTurns.set(session, { turn, agent, direct, enabled, conversational });
  });
  ctx.on('agent/turn-stopping', ({ agent, turn } = {}) => {
    clearClaimedTurnMessage(agent?.session?.id ?? agent?.id, turn);
    clearLayout(agent?.session, turn);
  });
  // Aborted and failed turns can bypass agent/turn-stopping entirely.
  ctx.on('session/event', (session, event) => {
    if (event.type === 'turn/end' && Number.isSafeInteger(event.data?.turn)) {
      clearClaimedTurnMessage(session.id, event.data.turn);
      clearLayout(session, event.data.turn);
    }
  });
  ctx.on('agent/disposed', ({ agent } = {}) => {
    clearClaimedTurnMessage(agent?.session?.id ?? agent?.id);
    clearLayout(agent?.session);
  });

  ctx.on('system-prompt/assemble', async (_assembly, context, next) => {
    const accepted = await next();
    const agent = context.agent;
    const voice = accepted.sections.some((section) => section.name === TONE_VOICE);
    const flavor = accepted.sections.some((section) => section.name === TONE_FLAVOR);
    // The DS Bot group relay has an identity section, but it is not a participant.
    const botParticipant = accepted.sections.some((section) => section.name === BOT_TEAM_RULES && section.text);
    const moodContext = accepted.contexts.some((entry) => entry.name === 'feiyu-mood');
    const prefetch = accepted.contexts.some((entry) => entry.name === 'memewiki:prefetch');
    const meme = ctx.tools.get(MEME_LOOKUP, agent, context.toolSet);
    if (!voice && !flavor && !botParticipant && !moodContext && !prefetch && !meme) return accepted;
    const allowTone = (voice || flavor) && tone(agent);
    const inLearning = learning(agent?.session?.id);
    const toneSections = [];
    const sections = accepted.sections.flatMap((section) => {
      if (botParticipant && section.name === PERSONA_PREFIX) {
        return [{ ...section, text: softenBotPersonaPrefix(section.text) }];
      }
      if (section.name !== TONE_VOICE && section.name !== TONE_FLAVOR) return [section];
      if (!allowTone) return [];
      if (section.name === TONE_FLAVOR || option('toneOriginal')) {
        toneSections.push(section);
        return [];
      }
      toneSections.push({ ...section, text: TONE_PROMPT, interpolate: false });
      return [];
    });
    if (toneSections.length) {
      sections.push(...toneSections, { name: 'firefly:chat-voice-priority', text: VOICE_PRIORITY_PROMPT, interpolate: false });
    }
    if (meme && !inLearning && !delegated(agent) && !isHeartbeatEngine(agent)) sections.push({ name: 'firefly:memewiki', text: MEME_PROMPT, interpolate: false });
    const sessionId = agent?.session?.id;
    const liveMoodOwner = moodContext && sessionId ? moodOwner(sessionId) : undefined;
    const pauseMood = moodContext && (!liveMoodOwner || moodBlocked(sessionId, agent));
    const contexts = accepted.contexts.filter((entry) => (entry.name !== 'memewiki:prefetch' || memePrefetch(agent))
      && !(pauseMood && entry.name === 'feiyu-mood'));
    const mood = contexts.find((entry) => entry.name === 'feiyu-mood' && entry.text?.trim());
    if (mood && liveMoodOwner) {
      moodScopes.set(mood, { agent, sessionId, recipient: liveMoodOwner, scope: context.scope, signal: context.signal });
    }
    return { ...accepted, sections, contexts };
  });

  // Inner waterfall hook: publish the optional format before the outer hook
  // finalizes voice/flavor. Layout never reads or rewrites persona or mood.
  ctx.on('system-prompt/assemble', async (_assembly, context, next) => {
    const accepted = await next();
    if (context.signal?.aborted || !layoutAllowed(context.agent)) return accepted;
    const layout = { name: 'firefly:intelligent-layout', text: LAYOUT_GUIDE, interpolate: false };
    return { ...accepted, sections: [...accepted.sections, layout] };
  });

  ctx.effect(() => registerMoodLearningGate((sessionId) => moodBlocked(sessionId)), 'Firefly mood judgement gate');

  // The original providers can query the dictionary or debit a mood injection
  // before the assembly waterfall, and DSH 0.2.2 refreshes contexts a second
  // time right before request admission — preserve a one-shot mood note emitted
  // during pre-step assembly so it is not swallowed on refreshContext().
  ctx.inject(['systemPrompt'], (scope) => {
    scope.effect(() => {
      const prompt = scope.systemPrompt;
      const original = prompt.context;
      const originalRefresh = prompt.refreshContext;
      prompt.context = function (entry) {
        if (entry.name !== 'memewiki:prefetch' && entry.name !== 'feiyu-mood') return original.call(this, entry);
        const source = entry.text;
        return original.call(this, { ...entry, text: function (context) {
          const allowed = entry.name === 'feiyu-mood'
            ? Boolean(context.agent?.session?.id && !context.signal?.aborted && moodOwner(context.agent.session.id)
              && !moodBlocked(context.agent.session.id, context.agent))
            : memePrefetch(context.agent);
          if (!allowed) return '';
          return typeof source === 'function' ? source.call(this, context) : source;
        } });
      };
      if (typeof originalRefresh === 'function') {
        prompt.refreshContext = function (assembly, context = {}) {
          const prevMood = assembly?.contexts?.find((entry) => entry.name === 'feiyu-mood' && entry.text?.trim());
          if (!prevMood) return originalRefresh.call(this, assembly, context);
          const owner = moodScopes.get(prevMood);
          const agent = context.agent;
          const withoutMood = () => originalRefresh.call(this, {
            ...assembly, contexts: assembly.contexts.filter((entry) => entry.name !== 'feiyu-mood'),
          }, context);
          if (!owner || owner.agent !== agent || owner.sessionId !== agent?.session?.id || owner.scope !== context.scope
            || owner.signal !== context.signal) return withoutMood();
          if (context.signal?.aborted || moodOwner(owner.sessionId) !== owner.recipient || moodBlocked(owner.sessionId, agent)) {
            // Once the live request observes a different recipient or a pause, the
            // old one-shot value cannot return when the previous settings return.
            moodScopes.delete(prevMood);
            return withoutMood();
          }
          const refreshed = originalRefresh.call(this, assembly, context);
          // A missing slot means the host suppressed runtime context. Restore only an empty slot.
          const empty = refreshed.contexts.find((entry) => entry.name === 'feiyu-mood' && !entry.text?.trim());
          if (!empty) return refreshed;
          return { ...refreshed, contexts: refreshed.contexts.map((entry) => entry === empty ? prevMood : entry) };
        };
      }
      return () => {
        prompt.context = original;
        if (typeof originalRefresh === 'function') prompt.refreshContext = originalRefresh;
      };
    }, 'Firefly chat context gates');
  });

  ctx.on('llm/stream', (options, next) => {
    const source = options.messages?.length === 1 && options.messages[0]?.source;
    if (source?.kind !== 'plugin' || source.plugin !== 'dsh-feiyu-mood') return next();
    if (moodBlocked(options.sessionId)) return pausedMoodStream();
    // Feiyu Mood sends its own mutable request; normal chat inputs are immutable.
    if (typeof options.system === 'string') Reflect.set(options, 'system', options.system + MOOD_EVIDENCE);
    return next();
  });

  // Keep the shared registrations intact. Filter the step's admission, which is
  // used by both native tool schemas and programmatic tool calling.
  ctx.effect(() => {
    const tools = ctx.tools;
    const original = tools.resolve;
    tools.resolve = async function (context) {
      const admission = await original.call(this, context);
      const visible = admission.view(context.agent);
      const hideTone = [...TONE_TOOLS].some((name) => visible.has(name)) && !tone(context.agent);
      // Select the model-facing contract once per step. Keep the live execution
      // checks: a preference can be revoked while the model is answering.
      const proposal = proposals && visible.get(proposals.tool.name) === proposals.tool && proposals.forAgent(context.agent);
      if (!hideTone && !visible.has(MEME_FEEDBACK) && !proposal) return admission;
      return Object.freeze({
        ...admission,
        view(scope) {
          const filtered = new Map(admission.view(scope));
          if (hideTone) for (const name of TONE_TOOLS) filtered.delete(name);
          if (proposal && filtered.get(proposal.name) === proposals.tool) filtered.set(proposal.name, proposal);
          filtered.delete(MEME_FEEDBACK);
          return filtered;
        },
      });
    };
    return () => { tools.resolve = original; };
  }, 'Firefly chat plugin tool admission');

  ctx.effect(() => ctx.tools.guard((execution) => {
    const { name, agent } = execution;
    if (BOT_MEMORY_WRITES.has(name)) {
      const scope = execution.arguments?.scope;
      if (scope != null && scope !== '') {
        const owner = learningOwner(team, agent?.session?.id);
        // The model cannot authorize a write outside this conversation's memory.
        // Omit scope to use DS Bot's own channel routing. Explicit cross-channel
        // changes belong to DS Bot's explicit memory-management operations.
        if (!(owner.kind === 'bot' && scope === 'own') && !(owner.kind === 'room' && scope === 'group')) {
          return 'This tool only changes the current conversation’s memory. Omit scope to retry within this conversation; cross-conversation memory changes require a separate user action.';
        }
      }
    }
    if (name === MEME_FEEDBACK) return 'Firefly only uses MemeWiki for lookup.';
    if ((TONE_TOOLS.has(name) || (name === 'skill' && execution.arguments?.name === TONE_SKILL)) && !tone(agent)) {
      return 'Fish Tone is unavailable for this chat or paused during learning.';
    }
    return undefined;
  }), 'Firefly chat plugin tool guard');

  ctx.inject(['skills'], (scope) => {
    scope.effect(() => {
      const skills = scope.skills;
      const original = skills.snapshot;
      skills.snapshot = async function (options) {
        const snapshot = await original.call(this, options);
        const agent = options?.scope;
        if (!agent?.session?.id || !snapshot.skills.some((skill) => skill.name === TONE_SKILL) || tone(agent)) return snapshot;
        return { ...snapshot, skills: snapshot.skills.filter((skill) => skill.name !== TONE_SKILL) };
      };
      return () => { skills.snapshot = original; };
    }, 'Firefly chat plugin skill catalog');
  });
}
