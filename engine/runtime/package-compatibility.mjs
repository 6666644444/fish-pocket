import { createHash } from 'node:crypto';

const support = JSON.stringify(new URL('./chat-plugin-support.mjs', import.meta.url).href);

function replace(source, before, after) {
  const start = source.indexOf(before);
  if (start < 0 || source.indexOf(before, start + before.length) >= 0) {
    throw new Error('expected one match for ' + before.slice(0, 90));
  }
  return source.slice(0, start) + after + source.slice(start + before.length);
}

function patchMood(source) {
  source = 'import { moodPaused, MoodJudgeQueue, roomUserText } from ' + support + ';\n' + source;
  source = replace(source, 'readdirSync, existsSync }', 'readdirSync, existsSync, statSync }');
  source = replace(source, 'function loadState(key) {', [
    'let summaryStore',
    'let summaryStat',
    'function readSummaryStore() {',
    '  try {',
    '    const stat = statSync(STATE_PATH)',
    "    const signature = [stat.ino, stat.mtimeMs, stat.ctimeMs, stat.size].join(':')",
    '    if (signature === summaryStat) return summaryStore',
    "    const raw = JSON.parse(readFileSync(STATE_PATH, 'utf8'))",
    "    const store = !raw || typeof raw !== 'object' ? {} : raw.moods ? raw : {",
    '      moods: { [第一份键 || 兜底键]: raw }, lastActive: 第一份键 || 兜底键,',
    '    }',
    '    const moods = Object.fromEntries(Object.entries(store.moods ?? {}).map(([key, mood]) => [key, {',
    '      ...mood, timeline: Array.isArray(mood?.timeline) ? mood.timeline.slice(-10) : [],',
    '    }]))',
    '    summaryStore = { moods, lastActive: store.lastActive }',
    '    summaryStat = signature',
    '    return summaryStore',
    '  } catch {',
    '    summaryStat = undefined',
    '    summaryStore = undefined',
    '    return {}',
    '  }',
    '}',
    '',
    'function loadState(key) {',
  ].join('\n'));
  source = replace(source, '    renameSync(tmp, STATE_PATH)', '    renameSync(tmp, STATE_PATH)\n    summaryStat = undefined');
  source = replace(source, 'function decay(s, base, now, halfHours)', 'function decay(s, base, now, halfHours, record = true)');
  source = replace(source, 'if (Math.abs(s.mood - s.lastNotedMood) >= 3) noteDecay(s, base)',
    'if (record && Math.abs(s.mood - s.lastNotedMood) >= 3) noteDecay(s, base)');
  source = replace(source, "'system', 'time-sampled'])", [
    "'system', 'time-sampled', 'learning-context',",
    "  'ds-bot-time-context', 'ds-bot-memory-recall', 'ds-bot-memory-update', 'ds-bot-group-memory',",
    '])',
  ].join('\n'));
  source = replace(source, "      if ((e && (e.type || e.kind)) !== 'user/message') continue", [
    '      const type = e?.type || e?.kind',
    "      if (type === 'turn/end') break",
    "      if (type !== 'user/message') continue",
  ].join('\n'));
  source = replace(source, [
    '      const txt = stripBridgePrefix(fullTextOf(p)).slice(0, 1600)',
    '      if (!txt) continue',
    "      const src = p && p.source && p.source.kind ? String(p.source.kind) : ''",
  ].join('\n'), [
    "      const src = p?.source?.kind || ''",
    '      if (注入上下文.has(src)) continue',
    '      const full = fullTextOf(p)',
    "      if (src === 'bot') return { text: roomUserText(p.source, full).slice(0, 1600), sourceKind: 'user' }",
    '      const txt = stripBridgePrefix(full).slice(0, 1600)',
    '      if (!txt) continue',
  ].join('\n'));
  source = replace(source, '      if (注入上下文.has(src)) continue          // 宿主注入的上下文：跳过\n', '');
  source = replace(source, '      temperature: 0.2,', '      temperature: 0.2,\n      signal: AbortSignal.timeout(35_000),');
  source = replace(source, '  let judgeChain = Promise.resolve() // 判断串行，避免多轮堆积互相覆盖',
    "  const judgeQueue = new MoodJudgeQueue((error) => diag('判断失败：' + error?.message))");
  source = replace(source, "      offs.push(agent.ctx.on('agent/turn-stopping', () => {",
    "      offs.push(agent.ctx.on('agent/turn-stopping', () => {\n        if (moodPaused(agent.session.id)) return");
  source = replace(source, '          return { text: lastText, sourceKind: lastSrc }', [
    "          if (lastSrc === 'bot') return null",
    '          return { text: lastText, sourceKind: lastSrc }',
  ].join('\n'));
  source = replace(source, '        const info = lastUserTurnOf(agent.session, 对方, 对方别名) || (lastText ? 缓存这条() : null)', [
    "        const info = typeof agent.session.snapshotEvents === 'function'",
    '          ? lastUserTurnOf(agent.session, 对方, 对方别名)',
    '          : (lastText ? 缓存这条() : null)',
    "        lastText = ''",
    "        lastSrc = ''",
  ].join('\n'));
  source = replace(source, '        const valid = () => stillBound() && version === judgeVersion && resetVersion === resetVersions.get(key)\n        judgeChain = judgeChain.then(async () => {',
    '        const valid = () => !moodPaused(agent.session.id) && stillBound()\n          && version === judgeVersion && resetVersion === resetVersions.get(key)\n        judgeQueue.add(key, async () => {');
  source = replace(source, "        }).catch((e) => { diag('判断失败：' + (e && e.message)) })", '        })');
  source = replace(source, "          const 请求键 = (() => { try { return new URL(req.url, 'http://x').searchParams.get('key') || '' } catch { return '' } })()\n          const 最近 = readStore().lastActive", [
    "          const params = new URL(req.url, 'http://x').searchParams",
    "          const 请求键 = params.get('key') || ''",
    "          const summary = params.get('summary') === '1'",
    '          const snapshot = summary ? readSummaryStore() : readStore()',
    '          const 最近 = snapshot.lastActive',
  ].join('\n'));
  return replace(source, '          const s = getState(这份, cfg.moodBase, { persist: true, halfHours: cfg.decayHalfHours })', [
    '          if (summary) {',
    '            const s = normState(snapshot.moods?.[这份])',
    '            decay(s, cfg.moodBase, Date.now(), cfg.decayHalfHours, false)',
    '            const mood = Math.round(s.mood)',
    "            res.writeHead(200, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })",
    '            res.end(JSON.stringify({',
    '              ok: true, key: 这份, slots: 份列表, mood, moodLabel: moodLabel(mood), emoji: moodEmoji(mood),',
    '              dims: DIMS.map(([k, label]) => ({ key: k, label, value: Math.round(s.dims[k]) })),',
    '              lastReason: s.lastReason, timeline: s.timeline,',
    '            }))',
    '            return',
    '          }',
    '          const s = getState(这份, cfg.moodBase, { persist: true, halfHours: cfg.decayHalfHours })',
  ].join('\n'));
}

function patchTone(source) {
  // Reuse the pinned tool pipeline for the native preview, including its checks
  // for protected lines, micro marks, grammar and templates.
  const start = source.indexOf('        const strength = LEVELS[args?.strength]');
  const end = source.indexOf("        if (args?.format === 'json') {", start);
  if (start < 0 || end < 0) throw new Error('Fish Tone pipeline was not found');
  const body = source.slice(start, end);
  const pipeline = body.replace(/^ {8}/gm, '  ').replace('if (live.grammar &&',
    "if ((typeof args?.grammar === 'boolean' ? args.grammar : live.grammar) &&");
  source = replace(source, 'export function apply(root, config = {}) {',
    'function toneOutput(src, args) {\n' + pipeline
    + '  return { text: outText, stats, grammar, micro, structures }\n}\n\nexport function apply(root, config = {}) {');
  source = replace(source, body, '        const { text: outText, stats, grammar, micro, structures } = toneOutput(src, { ...args, grammar: live.grammar })\n');
  const previewStart = source.indexOf('        const strength = LEVELS[body?.strength]');
  const previewEnd = source.indexOf('\n      }', previewStart);
  if (previewStart < 0 || previewEnd < 0) throw new Error('Fish Tone preview was not found');
  return replace(source, source.slice(previewStart, previewEnd),
    '        return sendJson(res, 200, { ok: true, ...toneOutput(src, body), original: src })');
}

function patchFlavor(source) {
  source = replace(source, 'export function searchMemes(opts = {}) {', 'function matchingMemes(opts) {');
  source = replace(source, '  const limit = Math.max(1, Math.min(30, Number(opts.limit) || 8))\n', '');
  source = replace(source, '  return list.slice(0, limit)\n}', [
    '  return list',
    '}',
    '',
    'export function searchMemes(opts = {}) {',
    '  const limit = Math.max(1, Math.min(30, Number(opts.limit) || 8))',
    '  return matchingMemes(opts).slice(0, limit)',
    '}',
  ].join('\n'));
  source = replace(source, '  const pool = searchMemes({ ...opts, limit: 999 })', '  const pool = matchingMemes(opts)');
  source = replace(source, "  const cute = cfg.mode === 'cute'\n", [
    "  const cute = cfg.mode === 'cute'",
    "  const frequency = { low: '少量使用（低）', normal: '遇到合适的句子可以用（标准）', high: '在合适的闲聊里可以更常用（高）' }",
    '  const density = frequency[cfg.rate] ?? frequency.low',
    '',
  ].join('\n'));
  source = replace(source, '密度很低，低到对方不一定说得出来哪句怪。', '当前密度：${density}。');
  source = replace(source, '        const list = searchMemes({ query: q, vibe, limit: Number(url.searchParams.get(\'limit\')) || 8 })', [
    "        const limit = Number(url.searchParams.get('limit')) || 8",
    "        const kind = url.searchParams.get('kind')",
    "        if (url.searchParams.get('random') === '1') {",
    '          const item = randomMeme(Math.floor(Math.random() * 2 ** 32), { query: q, vibe, kind })',
    '          return sendJson(res, 200, { ok: true, count: item ? 1 : 0, memes: item ? [item] : [] })',
    '        }',
    '        const list = searchMemes({ query: q, vibe, kind, limit })',
  ].join('\n'));
  return source;
}

function patchMemeWiki(source) {
  source = 'import { roomUserText } from ' + support + ';\n' + source;
  source = replace(source, [
    "      if (kind !== 'user/message') continue",
    '      const payload = e.payload !== undefined ? e.payload : e.data',
    '      // 跳过宿主/其它插件注入的上下文',
    "      const src = payload && payload.source && payload.source.kind ? String(payload.source.kind) : ''",
    "      if (src && src !== 'user') continue",
    '      const txt = 取文本(payload)',
    '      if (txt) return txt',
  ].join('\n'), [
    "      if (kind === 'turn/end') break",
    "      if (kind !== 'user/message') continue",
    '      const payload = e.payload !== undefined ? e.payload : e.data',
    '      const src = payload?.source',
    "      if (src?.kind === 'bot') return roomUserText(src, 取文本(payload))",
    "      if (src?.kind && src.kind !== 'user') continue",
    '      const txt = 取文本(payload)',
    '      if (txt) return txt',
  ].join('\n'));
  const rules = source.indexOf('const 接梗规则 =');
  const style = source.indexOf('function 串子文案()', rules);
  if (rules < 0 || style < 0) throw new Error('MemeWiki chat rules were not found');
  source = replace(source, source.slice(rules, style), '');
  source = replace(source, [
    '          // 用户主动讲了一个梗的来历：先接住、再问要不要反馈',
    '          const 教梗 = 提取教梗(文本)',
    '          if (教梗) {',
    "            日志('教梗命中：' + 教梗.slice(0, 40))",
    '            return 教梗提示(教梗)',
    '          }',
    '          const q = 提取查询(文本)',
  ].join('\n'), '          const q = 提取查询(文本)');
  source = replace(source, "\n        return 接梗规则 + '\\n' + 串子文案() + '\\n' + 词条文本(row)", '\n        return 词条文本(row)');
  source = replace(source, "\n          return 接梗规则 + '\\n' + 串子文案() + '\\n' + 词条文本(row)", "\n          return [词条文本(row), 串子文案()].filter(Boolean).join('\\n\\n')");
  source = replace(source, "      description: '查网络梗、缩写、黑话的意思。内置 6792 条词库，本地毫秒级返回。\\n'\n        + '⚠️ 看到没有十足把握的新词/梗/缩写，先查它，别硬猜、别编。',",
    "      description: '应用户请求，查网络梗、缩写和黑话的含义、用法与出处。',");
  source = replace(source, '。别硬解释——说不知道，或者反问一句「这什么梗」。', '。');
  return source;
}

function patchAnthropicCompat(source) {
  return replace(source, '\tconst configured = {};\n\tfor (const [field, value] of configuredCompatEntries(route)) {', [
    '\tconst configured = {};',
    '\tif (!base && api === "anthropic-messages") {',
    '\t\tconst official = catalogModels("anthropic").get(entry.id);',
    '\t\tfor (const field of ["forceAdaptiveThinking", "supportsTemperature"]) {',
    '\t\t\tconst value = official?.api === api ? official.compat?.[field] : undefined;',
    '\t\t\tif (typeof value === "boolean") configured[field] = value;',
    '\t\t}',
    '\t}',
    '\tfor (const [field, value] of configuredCompatEntries(route)) {',
  ].join('\n'));
}

// Match the exact upstream files, leaving newer or independently modified
// packages in control of their own behavior. The source files on disk stay intact.
const patches = {
  'dsh-feiyu-mood': ['45324807c2df31da3c8d68144c2123b594ddaf3b4b37bb222b0ac486f9b6d42e', patchMood],
  'dsh-fish-tone': ['e5c991c8a7543fec1ffd6f30497ed72a337057f2b0271ec9eb250e59863e6b90', patchTone],
  'dsh-fish-tone-flavor': ['abd856fbef15d84ac61debb392d3d994365667129768bc90c4b9fbfc8489fd30', patchFlavor],
  'dsh-memewiki': ['4d5aa8e8326a0e1833c9492a0c66f1d44af2e9c16897a2f86a8f7d756a83466a', patchMemeWiki],
  '@deepseek-ai/dsh-llm-pi-ai': ['e956da3d7300e1426e13e14f47e6f981dd1ca345633a406568ee5058ad93e9d8', patchAnthropicCompat],
};

export function patchInstalledModule(url, result) {
  if (result.format !== 'module' || !url.startsWith('file:')) return result;
  const name = new URL(url).pathname.match(/\/node_modules\/((?:@[^/]+\/)?[^/]+)\/lib\/index\.js$/)?.[1];
  if (!Object.hasOwn(patches, name) || result.source == null) return result;
  const [expected, apply] = patches[name];
  const bytes = typeof result.source === 'string' ? result.source : Buffer.from(result.source);
  const source = bytes.toString().replace(/\r\n/g, '\n');
  if (createHash('sha256').update(source).digest('hex') !== expected) return result;
  try {
    return { ...result, source: apply(source) };
  } catch (error) {
    console.warn('[firefly] Unable to apply compatibility fix for ' + name + ': ' + error.message);
    return result;
  }
}
