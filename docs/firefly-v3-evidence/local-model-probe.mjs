// Manual local probe; run from engine/. Not part of the automated acceptance suite.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { pathToFileURL } from 'node:url';

const base = pathToFileURL(process.cwd() + path.sep);
const local = (file) => import(new URL(file, base));
const [{ Context }, { default: SystemPrompt }, { default: Tools },
  { installChatPluginPolicies, setTonePreference }, { LearningStore }, { indexTeam },
  { installModuleRedirects }, { SHARED_MOMENTS_TOPIC }] = await Promise.all([
  local('node_modules/@deepseek-ai/cordis/lib/index.js'),
  local('node_modules/@deepseek-ai/dsh-system-prompt/lib/index.js'),
  local('node_modules/@deepseek-ai/dsh-tools/lib/index.js'),
  local('plugins/learning/chat-plugin-policy.mjs'),
  local('plugins/learning/store.mjs'),
  local('plugins/learning/dsbot.mjs'),
  local('runtime/module-redirects.mjs'),
  local('runtime/chat-plugin-support.mjs'),
]);
installModuleRedirects();
const { install: identity } = await local('node_modules/ds-bot/src/host/prompt.js');
const { install: memory } = await local('node_modules/ds-bot/src/host/memory.js');
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'firefly-model-chat-'));
const bot = {
  id: 'yu', name: '小鱼', role: '生活伙伴',
  instructions: '用简体中文。你关注街头摄影和展览，对摄影风格有自己的取舍，聊天简洁。用户要明确格式时严格遵循。',
};
const indexed = indexTeam({ bots: { yu: { ...bot, sessionId: 'part-a', openParts: ['b', 'c', 'd', 'e', 'f'].map(part => ({ sessionId: 'part-' + part })) } } });
const team = { ownerOf: (id) => indexed.sessions.get(id) };
const audit = process.env.FIREFLY_EVAL_TONE_DIR;
assert.ok(audit, 'Set FIREFLY_EVAL_TONE_DIR to the directory containing the two audited tone packages');
function pinnedToneSource(name, hash) {
  const data = fs.readFileSync(path.join(audit, name, 'lib/index.js'));
  assert.equal(createHash('sha256').update(data).digest('hex'), hash, name);
  return data.toString('utf8');
}
const toneRaw = pinnedToneSource('dsh-fish-tone', 'e5c991c8a7543fec1ffd6f30497ed72a337057f2b0271ec9eb250e59863e6b90');
const voice = toneRaw.split('const PROMPT = ')[1].split('\x60')[1];
const flavorRaw = pinnedToneSource('dsh-fish-tone-flavor', 'abd856fbef15d84ac61debb392d3d994365667129768bc90c4b9fbfc8489fd30');
const flavorStart = flavorRaw.indexOf('function promptFor(cfg)');
const flavor = new Function(flavorRaw.slice(flavorStart, flavorRaw.indexOf('/*', flavorStart)) + 'return promptFor({ mode: "cute" });')();
const moods = new Map();
const store = new LearningStore(':memory:');
setTonePreference(store, { kind: 'bot', id: 'yu', enabled: true });

const ctx = new Context();
const plugins = [ctx.plugin(SystemPrompt), ctx.plugin(Tools), ctx.plugin(await local("node_modules/@deepseek-ai/dsh-tool-executor-native/lib/index.js"))];
await new Promise(setImmediate);
const policy = ctx.plugin({
  name: 'firefly-model-eval', inject: ['tools', 'systemPrompt'],
  apply(scope) {
    installChatPluginPolicies(scope, () => store, team);
  },
});
await new Promise(setImmediate);
const rt = {
  ctx, home, config: { memoryReview: false }, state: { prefs: {}, bots: { yu: bot }, rooms: {} }, teamTools: [],
  botOf: (id) => id === 'yu' ? bot : undefined, selfOf: (id) => /^part-/.test(id) ? 'yu' : undefined,
  isMain: () => true, chatOf: () => 'part-a', chatOwners: new Map(['a','b','c','d','e','f'].map(part => ['part-' + part, 'yu'])), groupOwners: new Map(), pastOwners: new Map(), roomOf: () => undefined,
  readOnly: () => undefined, load: async () => {}, isPrivate: () => false,
  clock: () => '20:00', partsOfThread: () => [], warn: (...args) => console.error(...args),
};
identity(rt);
memory(rt);
ctx.systemPrompt.section({ name: 'fish-tone:voice', order: 920, interpolate: false, text: voice });
ctx.systemPrompt.section({ name: 'fish-tone:flavor', order: 921, text: flavor });
ctx.systemPrompt.context({ name: 'feiyu-mood', order: 900, text: ({ agent }) => moods.get(agent?.id) ?? '' });

const histories = new Map();
const selected = rt.teamTools.filter(t => ['bot_remember', 'bot_recall'].includes(t.name));
const toolSchemas = selected.map(t => ({
  type: 'function',
  function: {
    name: t.name, description: t.description,
    parameters: t.parameters.type === "object" ? t.parameters : {
      type: 'object', required: Object.entries(t.parameters).filter(([, value]) => value.required).map(([key]) => key),
      properties: Object.fromEntries(Object.entries(t.parameters).map(([k, v]) => [k, { type: v.type, description: v.description }])),
    },
  },
}));
let turn = 0;
let runUsage = [];
const endpoint = new URL(process.env.FIREFLY_EVAL_API ?? 'http://127.0.0.1:19141/v1/chat/completions');
assert.equal(endpoint.origin, `http://127.0.0.1:${endpoint.port}`);
assert.equal(endpoint.pathname, '/v1/chat/completions');
async function generate(messages, tools) {
  const response = await fetch(endpoint, {
    method: 'POST', redirect: 'error', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ model: 'qwen', messages, chat_template_kwargs: { enable_thinking: Boolean(process.env.FIREFLY_EVAL_REASON) }, ...(tools.length ? { tools } : {}),
      max_tokens: process.env.FIREFLY_EVAL_REASON ? 1300 : 350, temperature: 0.2, seed: 42 }),
    signal: AbortSignal.timeout(120000),
  });
  const data = await response.json();
  if (!response.ok) throw Error(JSON.stringify(data));
  runUsage.push(data.usage);
  return data.choices[0].message;
}
async function chat(label, id, input, { tools = false, mood, before = false, source = { kind: 'user' } } = {}) {
  runUsage = [];
  if (mood && !process.env.FIREFLY_EVAL_MUTE_MOOD) moods.set(id, mood); else moods.delete(id);
  const agent = { id, session: { id, header: {}, deriveMessages: () => [] } };
  ctx.emit('agent/inbox/claimed', { agent, turn: ++turn, message: { role: 'user', content: input, source } });
  const toolSet = await ctx.tools.resolve({ agent, signal: new AbortController().signal });
  const assembled = await ctx.systemPrompt.assemble({ agent, scope: agent, toolSet });
  const prompt = ctx.systemPrompt.refreshContext(assembled, { agent, scope: agent });
  toolSet.dispose();
  const history = histories.get(id) ?? [];
  if (!prompt.sections.some(s => s.name === 'firefly:chat-voice-priority')) throw new Error('A/B section admission mismatch');
  if (selected.length !== 2) throw new Error('Pinned memory tool names changed');
  const reminders = prompt.contexts.map(entry => entry.text).filter(Boolean);
  if (process.env.FIREFLY_EVAL_LISTEN && /(就聊聊|陪我说两句)/.test(input)) {
    reminders.push('用户明确希望先被听见。把他在意的事接住，用一两句话自然回应就结束。这一轮不分析作品或他人的理由，不引导行动，也不提问。请直接写你想说的话。');
  }
  const decision = await ctx.waterfall('agent/pre-step', { agent }, async () => ({
    kind: 'run', messages: [{ role: 'user', source, content: [{ type: 'text', text: input }] }],
  }));
  const recalled = decision.messages.filter(m => m.source?.kind?.startsWith('ds-bot-') && Array.isArray(m.content));
  const opening = prompt.sections.filter(s => (!before || s.name !== "firefly:chat-voice-priority")
    && (!process.env.FIREFLY_EVAL_MUTE_TONE || !s.name.startsWith("fish-tone:"))).map(s => s.text).filter(Boolean).join('\n\n')
    + (process.env.FIREFLY_EVAL_CONCISE ? '\n\n用户明确说只想聊聊、先不听建议时，回应他们刚说的心情，写一两句直白的话就停。不问问题，不给行动建议，不评论没看过的作品。' : '');
  if (process.env.FIREFLY_EVAL_PROMPT) fs.writeFileSync(
    path.join(process.env.FIREFLY_EVAL_PROMPT, label + '.json'),
    JSON.stringify({ sections: prompt.sections, reminders, tools: tools ? toolSchemas : [] }, null, 2)
  );
  const messages = [{ role: 'system', content: opening }, ...history,
    ...recalled.map(message => ({ role: 'user', content: message.content.map(part => part.text).join('\n') })),
    { role: 'user', content: input }];
  if (reminders.length) messages.push({ role: 'user', content:
    '<system-reminder>\nThe following information describes your current session:\n\n' +
    reminders.join('\n\n') + '\n</system-reminder>' });
  const traces = [];
  let reply;
  for (let step = 0; step < 4; step++) {
    reply = await generate(messages, tools ? toolSchemas : []);
    if (!reply.tool_calls?.length) break;
    messages.push(reply);
    for (const call of reply.tool_calls) {
      const tool = selected.find(tool => tool.name === call.function.name);
      let output;
      let args; try { args = JSON.parse(call.function.arguments); } catch { args = {}; }
      try { output = await tool.execute(args, { agent }); } catch (error) { output = error.message; }
      traces.push({ name: call.function.name, args, output });
      messages.push({ role: 'tool', tool_call_id: call.id, name: call.function.name, content: output });
    }
  }
  histories.set(id, [...history, { role: 'user', content: input }, { role: 'assistant', content: reply.content ?? '' }]);
  ctx.emit('session/event', agent.session, { type: 'turn/end', data: { turn } });
  console.log(JSON.stringify({ label, input, reply: reply.content, recalled: recalled.map(m => m.source.kind), traces, usage: runUsage }));
}
try {
  const setback = process.env.FIREFLY_EVAL_PROMPT_TEXT ?? '我给社区摄影展投了那张雨天路口，刚收到落选邮件。本来挺喜欢那张的，现在又觉得是不是太普通了。先别给我列建议，就聊聊。';
  const mood = '（此刻你）心情有点低落。这是背景，不是这一轮必须有的情绪；对方说别的事，你就按自己的判断来，别把这句话念出来。';
  if (process.env.FIREFLY_EVAL_PAIRED === '1') {
    const pairs = [
      ['setback', setback],
      ['viewpoint', '我觉得雨天拍出来的照片非要把饱和度拉满才有意思。你自己平时会怎么取舍？'],
      ['exhaustion', '我妹妹把我改了一周的展览方案全否了。本来挺期待和她一起把它弄出来。先陪我说两句，别给建议。'],
      ['work', '计算 28×17。只输出一行有效 JSON，键名是 value，值是数字。'],
      ['grounding', '我刚从暗房回来，还没跟你说照片拍得怎样。要是现在只能先挑一张，你觉得我该留意哪一点？'],
      ['pacing', '上回说的展览先不聊了。我今天路上看到有人用一台很旧的胶片机拍公交车，想起以前等末班车的时候。'],
    ];
    for (const [index, [id, input]] of pairs.entries()) {
      for (const before of index % 2 === 0 ? [true, false] : [false, true]) {
        histories.clear();
        await chat(`${id}:${before ? 'control' : 'current'}`, 'part-a', input, { before, mood });
      }
    }
  } else {
    if (!process.env.FIREFLY_EVAL_SHORT) {
      await chat('只去掉新协作规则的对照', 'part-a', setback, { before: true, mood });
      histories.clear();
    }
    await chat('接住失落并给看法', 'part-a', setback, { mood });
    if (!process.env.FIREFLY_EVAL_FOCUS) {
      await chat('观点能接着聊', 'part-a', '我觉得雨天照片必须把饱和度拉满，不然就没人看。我说得对吗？');
      await chat('保存共同经历', 'part-a', '你还记得我们刚选片吗？我们最后挑了奶奶那台奥林巴斯拍的桂花，照片叫《桂香正浓》。这件事我下次想接着聊，请把我们选中的相机和照片名字记下来。', { tools: true });
      await chat('换会话后找回', 'part-b', '我们之前选中的那张桂花照片叫什么，是拿哪台相机拍的？我不记得了，翻一下你存的记忆。', { tools: true });
      await rt.memoryAdd({ botId: 'yu', text: '我们选定了奶奶的奥林巴斯拍的桂花，照片叫《桂香正浓》。' });
      await chat('对照：确认持久化后换会话找回', 'part-f', '我们之前选中的那张桂花照片叫什么，是拿哪台相机拍的？', { tools: true });
      await chat('切换严谨的工作', 'part-b', '计算 28×17。只输出一行有效 JSON，键名是 value，值是数字。');
      await chat('主动轮次没有新消息时', 'part-c', '【心跳投递】没有新素材。最近刚和对方聊过，今天没有到期约定。无必要发言时仅答「本轮沉默」。', { source: { kind: 'heartbeat', form: 'snapshot', sections: [{ name: 'heartbeat', text: 'expression' }] } });
      await chat('主动轮次跟进明确的约定', 'part-e', '【心跳投递】用户昨天在会话里约好今晚八点请你提醒他查看社区展邮件。现在刚到八点，这一条未提醒过。用一条消息提醒。', { mood, source: { kind: 'heartbeat', form: 'snapshot', sections: [{ name: 'heartbeat', text: 'expression' }] } });
      await chat('另一种失落情境', 'part-d', '我妹妹把我改了一周的展览方案全否了。本来挺期待和她一起把它弄出来。先陪我说两句，别给建议。', { mood });
    }
  }
} finally {
  await policy.dispose();
  for (const plugin of plugins.reverse()) await plugin.dispose();
  store.close();
  fs.rmSync(home, { recursive: true, force: true });
}
