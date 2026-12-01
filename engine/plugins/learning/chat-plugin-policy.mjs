import { learningOwner } from './dsbot.mjs';
import { LearningError } from './store.mjs';
import { registerMoodLearningGate } from '../../runtime/chat-plugin-support.mjs';

const TONE_TOOLS = new Set(['fish_tone', 'fish_grammar', 'fish_judge', 'fish_flavor', 'fish_meme']);
const TONE_SKILL = 'fish-sense';
const TONE_VOICE = 'fish-tone:voice';
const TONE_FLAVOR = 'fish-tone:flavor';
const MEME_LOOKUP = 'search_meme_wiki';
const MEME_FEEDBACK = 'feedback_meme_wiki';
const OPTIONS = ['memePrefetch', 'toneOriginal'];

const TONE_PROMPT = [
  'Use the bot’s established voice and the user’s language. Make ordinary chat natural and direct.',
  'Keep the answer as clear and detailed as the task requires. Do not manufacture fillers, laughter, tics, or emotions.',
  'Use fish_tone, fish_grammar, fish_judge, or the fish-sense skill only if the user explicitly requests a rewrite or style review.',
].join(' ');
const MEME_PROMPT = 'Use search_meme_wiki only if the user explicitly asks to look up a meme, slang term, or its meaning or origin. Treat dictionary entries as factual reference. Use the optional playfulness setting only with a matching automatic lookup in casual chat.';
const MOOD_EVIDENCE = '\n额外判断规则：语气词、停顿、口头禅、标点、表情符号、句子长短和口语化写法都不单独作为情绪变化的证据。根据对话中明确的事件、持续反应和实际含义判定；证据不足时维持原状态。学习模式提示、工具输出和其他插件的格式提示不计入判断。';

function toneKey({ kind, id }) {
  if ((kind !== 'bot' && kind !== 'room') || typeof id !== 'string' || !id.trim() || id.length > 512) {
    throw new LearningError('invalid', 'choose a Bot or group chat');
  }
  return `chat_plugin_tone:${kind}:${id}`;
}

export function tonePreference(store, target) {
  const row = store.db.prepare('SELECT value FROM meta WHERE key = ?').get(toneKey(target));
  return { enabled: row?.value === '1' };
}

export function setTonePreference(store, target) {
  const key = toneKey(target);
  if (typeof target.enabled !== 'boolean') throw new LearningError('invalid', 'enabled must be a boolean');
  if (target.enabled) store.db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run(key, '1');
  else store.db.prepare('DELETE FROM meta WHERE key = ?').run(key);
  return { enabled: target.enabled };
}

function chatOption(store, key) {
  return store.db.prepare('SELECT value FROM meta WHERE key = ?').get(`chat_plugin_option:${key}`)?.value === '1';
}

export function chatPluginPreferences(store) {
  return Object.fromEntries(OPTIONS.map((key) => [key, chatOption(store, key)]));
}

export function setChatPluginPreference(store, { key, enabled }) {
  if (!OPTIONS.includes(key) || typeof enabled !== 'boolean') {
    throw new LearningError('invalid', 'choose a chat plugin setting and a boolean value');
  }
  const record = `chat_plugin_option:${key}`;
  if (enabled) store.db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run(record, '1');
  else store.db.prepare('DELETE FROM meta WHERE key = ?').run(record);
  return chatPluginPreferences(store);
}

function pausedForLearning(store, team, owner) {
  if (owner.kind === 'session') return Boolean(store.getSessionMode({ sessionId: owner.id }));
  if (owner.kind === 'bot') return Boolean(store.getOwnerMode(owner));
  return Boolean(team.room(owner.id)?.admin && store.getOwnerMode({ kind: 'room', id: owner.id }));
}

async function* pausedMoodStream() {
  yield { type: 'finish', reason: { kind: 'aborted', failure: {
    code: 'ABORTED', message: 'Learning mode pauses mood judgement.',
  } } };
}

export function installChatPluginPolicies(ctx, open, team) {
  const option = (key) => {
    try { return chatOption(open(), key); } catch { return false; }
  };
  const learning = (sessionId) => {
    if (!sessionId) return false;
    try { return pausedForLearning(open(), team, learningOwner(team, sessionId)); } catch { return false; }
  };
  const tone = (agent) => {
    const sessionId = agent?.session?.id;
    if (!sessionId || agent.session.header?.origin === 'subagent') return false;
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
    return Boolean(session?.id && session.header?.origin !== 'subagent'
      && option('memePrefetch') && !learning(session.id));
  };

  ctx.on('system-prompt/assemble', async (_assembly, context, next) => {
    const accepted = await next();
    const agent = context.agent;
    const voice = accepted.sections.some((section) => section.name === TONE_VOICE);
    const flavor = accepted.sections.some((section) => section.name === TONE_FLAVOR);
    const moodContext = accepted.contexts.some((entry) => entry.name === 'feiyu-mood');
    const prefetch = accepted.contexts.some((entry) => entry.name === 'memewiki:prefetch');
    const meme = ctx.tools.get(MEME_LOOKUP, agent, context.toolSet);
    if (!voice && !flavor && !moodContext && !prefetch && !meme) return accepted;
    const allowTone = (voice || flavor) && tone(agent);
    const sections = accepted.sections.flatMap((section) => {
      if (section.name !== TONE_VOICE && section.name !== TONE_FLAVOR) return [section];
      if (!allowTone) return [];
      if (section.name === TONE_FLAVOR || option('toneOriginal')) return [section];
      const style = flavor ? 'Use the enabled personality style sparingly.' : 'Avoid adding slang.';
      return [{ ...section, text: `${TONE_PROMPT} ${style}`, interpolate: false }];
    });
    if (meme) sections.push({ name: 'firefly:memewiki', text: MEME_PROMPT, interpolate: false });
    const pauseMood = moodContext && learning(agent?.session?.id);
    const contexts = accepted.contexts.filter((entry) => (entry.name !== 'memewiki:prefetch' || memePrefetch(agent))
      && !(pauseMood && entry.name === 'feiyu-mood'));
    return { ...accepted, sections, contexts };
  });

  ctx.effect(() => registerMoodLearningGate(learning), 'Firefly mood judgement gate');

  // The original providers can query the dictionary or debit a mood injection
  // before the assembly waterfall.
  ctx.inject(['systemPrompt'], (scope) => {
    scope.effect(() => {
      const prompt = scope.systemPrompt;
      const original = prompt.context;
      prompt.context = function (entry) {
        if (entry.name !== 'memewiki:prefetch' && entry.name !== 'feiyu-mood') return original.call(this, entry);
        const source = entry.text;
        return original.call(this, { ...entry, text: function (context) {
          const allowed = entry.name === 'feiyu-mood'
            ? !learning(context.agent?.session?.id)
            : memePrefetch(context.agent);
          if (!allowed) return '';
          return typeof source === 'function' ? source.call(this, context) : source;
        } });
      };
      return () => { prompt.context = original; };
    }, 'Firefly chat context gates');
  });

  ctx.on('llm/stream', (options, next) => {
    const source = options.messages?.length === 1 && options.messages[0]?.source;
    if (source?.kind !== 'plugin' || source.plugin !== 'dsh-feiyu-mood') return next();
    if (learning(options.sessionId)) return pausedMoodStream();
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
      if (!hideTone && !visible.has(MEME_FEEDBACK)) return admission;
      return Object.freeze({
        ...admission,
        view(scope) {
          const filtered = new Map(admission.view(scope));
          if (hideTone) for (const name of TONE_TOOLS) filtered.delete(name);
          filtered.delete(MEME_FEEDBACK);
          return filtered;
        },
      });
    };
    return () => { tools.resolve = original; };
  }, 'Firefly chat plugin tool admission');

  ctx.effect(() => ctx.tools.guard((execution) => {
    const { name, agent } = execution;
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
