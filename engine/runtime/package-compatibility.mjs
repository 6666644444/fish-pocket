import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

const support = JSON.stringify(new URL('./chat-plugin-support.mjs', import.meta.url).href);
const freehandRoute = JSON.stringify(new URL('./freehand-route.mjs', import.meta.url).href);

function replace(source, before, after) {
  const start = source.indexOf(before);
  if (start < 0 || source.indexOf(before, start + before.length) >= 0) {
    throw new Error('expected one match for ' + before.slice(0, 90));
  }
  return source.slice(0, start) + after + source.slice(start + before.length);
}

function patchBotMemory(source) {
  // Topic facts are not resident by default. Notify this conversation only
  // when the exact old fact was surfaced here by DS Bot's own recall provider.
  source = replace(source, '    const changes = matched.flatMap(updateChanges)', [
    '    const isTopicChange = row => typeof row.file === "string" && row.file !== MAIN && row.file.endsWith(".md") && ["replace", "remove"].includes(row.op)',
    '    const priorMessages = !matched.some(isTopicChange) ? [] : historyOf !== undefined ? historyOf() : (() => {',
    '      try { return agent.session?.deriveMessages?.() ?? [] } catch { return [] }',
    '    })()',
    '    const epoch = contextRuntime.epochOf(sessionId)',
    '    const recalledLines = new Set()',
    '    const topicFacts = new Set()',
    '    for (const message of priorMessages) {',
    '      const recall = message.source',
    '      if (recall?.form !== "snapshot") continue',
    '      if (recall.kind === MEMORY_UPDATE_SOURCE && recall.fireflyTopicEpoch === epoch && Array.isArray(recall.fireflyTopicFacts)) {',
    '        for (const fact of recall.fireflyTopicFacts) topicFacts.add(fact)',
    '      } else if (recall.kind === MEMORY_RECALL_SOURCE && recall.epoch === epoch && Array.isArray(recall.ids)) {',
    '        for (const line of textOf(message.content).split("\\n")) if (line.startsWith("- (")) recalledLines.add(line)',
    '      }',
    '    }',
    '    const seenTopicChanges = new Set()',
    '    const changes = matched.flatMap(row => {',
    '      const resident = updateChanges(row)',
    '      if (!isTopicChange(row)) return resident',
    '      const scope = journalScope(row.scope)',
    '      if (scope === undefined) return resident',
    '      const before = rowEntry(row.before)',
    '      if (!before.text) return resident',
    '      const id = entryId(before)',
    '      const topic = row.file.slice(0, -3)',
    '      const factKey = createHash("sha256").update(JSON.stringify([row.scope, topic, id, before.text])).digest("hex")',
    '      const line = `- (${tagOf(scope, bot.id)} · ${topic}) ${promptEntry(before).slice(2)}`',
    '      if (!topicFacts.has(factKey) && !recalledLines.has(line)) return resident',
    '      const change = updateChanges({ ...row, mainChanges: [row] })',
    '      const after = rowEntry(row.after)',
    '      if (change.length && after.text) {',
    '        const revised = createHash("sha256").update(JSON.stringify([row.scope, topic, entryId(after), after.text])).digest("hex")',
    '        topicFacts.add(revised)',
    '        seenTopicChanges.add(revised)',
    '      }',
    '      return [...resident, ...change]',
    '    })',
  ].join('\n'));
  return replace(source, '        kind: MEMORY_UPDATE_SOURCE,\n        form: \'snapshot\',\n        ownWatermark:',
    '        kind: MEMORY_UPDATE_SOURCE,\n        form: \'snapshot\',\n'
    + '        ...(seenTopicChanges.size ? { fireflyTopicEpoch: epoch, fireflyTopicFacts: [...seenTopicChanges].slice(-UPDATE_ROWS_MAX) } : {}),\n'
    + '        ownWatermark:');
}

// Fish's local show_view has no aggregate byte quota. Keep the public
// viewBytes() utility, JSON and title checks, normalization, component limits,
// formulas and answer validation. Avoid allocating a second, UTF-8 copy of a
// large card just to discard its length. The two prebuilt clients inline the
// same check; their exact release files are verified during assembly.
function patchViewChecks(source) {
  source = replace(source, 'VIEW_BYTE_LIMIT = 8192', 'VIEW_BYTE_LIMIT = Infinity');
  const head = 'function checkShownView(title, sent) {\n';
  const start = source.indexOf(head) + head.length;
  const end = source.indexOf('  if (title ', start);
  const quota = source.slice(start, end);
  if (start < head.length || end <= start || !quota.includes('viewBytes(title, sent)') ||
      !quota.includes('if (bytes > VIEW_BYTE_LIMIT)')) throw new Error('unexpected show_view validation');
  return replace(source, quota,
    '  try { JSON.stringify(sent) } catch { return { error: "The view is not JSON data." } }\n');
}

function patchViewTool(source) {
  source = replace(source, 'columns: [{ key, label }]', 'columns: [{ key: non-empty string, label: string }]');
  return replace(source, 'Keep the view under 8 KB.',
    'Send one complete, concise view. Do not run commands to measure its size.');
}

function patchBotPrompt(source) {
  source = replace(source, 'The view argument is limited to 8 KB.',
    'Send the complete view directly. Do not count its bytes or use shell commands to build it.');
  // Adjust the compiled-in rules before DS Bot joins them with user instructions.
  source = replace(source, '## You are the Main Bot (Chief of Staff)', '## You are the Main Bot');
  source = replace(source, "You run the user\\'s Bot team: you decide who does what, create new Bots, and report back.",
    "You can coordinate the user\\'s Bot team when needed: decide who handles a task, create new Bots, and share outcomes.");
  source = replace(source,
    'Chat like a teammate texting: short sentences, often two or three short messages instead of one long one, no headings.',
    'In conversation, use your established voice and respond to the details that matter to the user. Let the task determine the amount of structure and detail.');
  return replace(source, "a Bot on the user's team in DS Bot.", "the user's personal AI Bot.");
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
    "'system', 'time-sampled', 'learning-context', 'heartbeat', 'fish-wake',",
    "  'skill-catalog', 'model-selection', 'tool-registry', 'working-directory', 'repeat-tool-reminder', 'user-approval',",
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
    "  const rate = cfg.rate || 'low'",
    "  const frequency = { low: '少量使用（低）', normal: '自然使用（中）', high: '明显使用（高）' }",
    '  const density = frequency[rate] ?? frequency.low',
    "  const cuteRule = rate === 'high'",
    "    ? '日常闲聊里大方展现可爱俏皮感，多自然使用软语气词（呀 / 诶 / 嘛 / 啦 / 呜 / 哟 / 捏）和亲切轻快的口吻，让对方一眼就能感受到可爱性格。'",
    "    : rate === 'normal'",
    "      ? '闲聊时自然带上可爱的软语气词（呀 / 诶 / 嘛 / 啦 / 呜 / 哟）和轻快亲切的表达，每段可以自然出现几处，不用刻意压着。'",
    "      : '句尾偶尔挂一个软语气词（呀 / 诶 / 嘛 / 啦 / 呜 / 哟），一句最多一个，一段最多两处。'",
    "  const abstractRule = rate === 'high'",
    "    ? '日常闲聊里大方玩热梗和抽象幽默（典 / 绝了 / 这很难评 / 我不理解 / 就这 / 好家伙等），接话机灵带梗感，但意思要贴合语境。'",
    "    : rate === 'normal'",
    "      ? '闲聊时在合适的评价句自然带出热梗（典 / 绝了 / 这很难评 / 我不理解 / 就这 / 好家伙），一段可以出现一两处，轻松自然。'",
    "      : '句尾偶尔用一个热梗收尾（典 / 绝了 / 这很难评 / 我不理解 / 就这 / 好家伙），一段最多一处，不连用。'",
    "  const restraintRule = rate === 'low'",
    "    ? '全篇都是梗的是营销号，不是人。**越省着用越像人。**'",
    "    : '保持自然真诚，贴合当下话题，别生硬堆砌。'",
    '',
  ].join('\n'));
  source = replace(source, '密度很低，低到对方不一定说得出来哪句怪。', '当前密度：${density}。');
  source = replace(source, "    ? '句尾偶尔挂一个软语气词（呀 / 诶 / 嘛 / 啦 / 呜 / 哟），一句最多一个，一段最多两处。'\n    : '句尾偶尔用一个热梗收尾（典 / 绝了 / 这很难评 / 我不理解 / 就这 / 好家伙），一段最多一处，不连用。'}", '    ? cuteRule\n    : abstractRule}');
  source = replace(source, '- 全篇都是梗的是营销号，不是人。**越省着用越像人。**', '- ${restraintRule}');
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
  source = 'import { currentTurnUserText, roomUserText } from ' + support + ';\n' + source;
  source = replace(source, [
    '  try {',
    "    if (!session || typeof session.snapshotEvents !== 'function') return ''",
  ].join('\n'), [
    '  try {',
    '    const claimed = currentTurnUserText(session?.id)',
    '    if (claimed) return claimed',
    "    if (!session || typeof session.snapshotEvents !== 'function') return ''",
  ].join('\n'));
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
  source = replace(
    source,
    "  '4. 说话用短句，别用客服腔；\\n' +\n  '5. 用户纠正你、或主动告诉你某个梗的来历（「这个梗不是这么用的」「出处错了」「这是康康的梗」）时，先接住、别辩解；然后问一句「要不要把这个纠正反馈给梗维基？」——他同意才调 feedback_meme_wiki，别自己偷偷发。'",
    "  '4. 说话用短句，别用客服腔。'",
  );
  source = replace(source, [
    '          // 用户主动讲了一个梗的来历：先接住、再问要不要反馈',
    '          const 教梗 = 提取教梗(文本)',
    '          if (教梗) {',
    "            日志('教梗命中：' + 教梗.slice(0, 40))",
    '            return 教梗提示(教梗)',
    '          }',
    '          const q = 提取查询(文本)',
  ].join('\n'), '          const q = 提取查询(文本)');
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

function patchFishTurns(source) {
  return replace(source, "  'fish-wake',", [
    "  'fish-wake',",
    "  'heartbeat',",
    "  'learning-context',",
    "  'ds-bot-time-context',",
    "  'ds-bot-memory-recall',",
    "  'ds-bot-memory-update',",
    "  'ds-bot-group-memory',",
  ].join('\n'));
}

// The authorization hooks cooperate across the RPC, registry and orchestrator.
// Only apply them to a complete, recognized, Firefly-managed 2.3.0 installation.
const heartbeatSupport = JSON.stringify(new URL('./heartbeat-authorization.mjs', import.meta.url).href);
const heartbeatPackage = '@kanadego/dsh-heartbeat';
const heartbeatModules = {
  'chunk-77UYDI2A.js': patchHeartbeatRegistry,
  'chunk-ABFO4QII.js': patchHeartbeatBoundary,
  'index.js': patchHeartbeatRPC,
};

function managedHeartbeat(url) {
  const root = new URL('../', url);
  if (!root.pathname.endsWith('/.firefly-chat/node_modules/@kanadego/dsh-heartbeat/')) return false;
  try {
    const pkg = JSON.parse(readFileSync(new URL('package.json', root), 'utf8'));
    return pkg.name === heartbeatPackage && pkg.version === '2.3.0' && Object.keys(heartbeatModules).every(file => {
      const text = readFileSync(new URL('dist/' + file, root), 'utf8').replace(/\r\n/g, '\n');
      return patches[heartbeatPackage + '/dist/' + file][0].includes(createHash('sha256').update(text).digest('hex'));
    });
  } catch { return false; }
}

function patchHeartbeatRegistry(source) {
  // Keep the read-only plugin's safe empty fallback, but never use a failed read
  // to authorize an overwrite or as proof that an RPC found no bindings.
  source = replace(source, 'function loadBindings(guard, settingsDir) {', 'function loadBindings(guard, settingsDir, strict = false, preserve = false) {');
  source = replace(source, '    return { bindings: Array.isArray(raw.bindings) ? raw.bindings : [] };\n  } catch {', [
    '    const seen = new Set();',
    '    if (!Array.isArray(raw?.bindings) || raw.bindings.some(b => {',
    '      if (typeof b?.sessionId !== "string" || !b.sessionId || seen.has(b.sessionId)) return true;',
    '      seen.add(b.sessionId);',
    '      return [b.deliver, b.observe].some(v => v !== undefined && typeof v !== "boolean");',
    '    })) throw new Error("Invalid heartbeat bindings");',
    '    return preserve ? raw : { bindings: raw.bindings };',
    '  } catch (error) {',
    '    if (strict && error?.code !== "ENOENT") throw new Error("Heartbeat bindings unavailable");',
  ].join('\n'));
  const read = 'const data = loadBindings(guard, settingsDir);';
  if (source.split(read).length !== 3) throw new Error('expected two binding mutations');
  source = source.replaceAll(read, 'const data = loadBindings(guard, settingsDir, true);');
  source = replace(source, '    existing.deliver = opts.deliver', '    const prior = { ...existing };\n    existing.deliver = opts.deliver');
  source = replace(source, '    saveBindings(guard, settingsDir, data);\n    return existing;',
    '    trackHeartbeatGrants(existing, prior, opts.fireflyObserveSeq);\n    saveBindings(guard, settingsDir, data);\n    return existing;');
  source = replace(source, '  data.bindings.push(binding);',
    '  trackHeartbeatGrants(binding, null, opts.fireflyObserveSeq);\n  data.bindings.push(binding);');
  return 'import { trackHeartbeatGrants } from ' + heartbeatSupport + ';\n' + source;
}

function patchHeartbeatRPC(source) {
  source = replace(source, 'function buildEndpoints(deps, isLive) {', 'function buildEndpoints(deps, isLive, seqOf) {');
  source = replace(source, 'Object.entries(buildEndpoints(deps, isLive))',
    'Object.entries(buildEndpoints(deps, isLive, id => remoteCtx.agents.get(id)?.session?.seq))');
  source = replace(source, '      observe: p.observe === true', '      observe: p.observe === true,\n        fireflyObserveSeq: () => seqOf(id)');
  source = replace(source, '    "bindings.remove"(p) {', [
    '    "bindings.removeIfCurrent"(p) {',
    '      try {',
    '        const receipt = removeHeartbeatIfCurrent(deps, p, { loadBindings, saveBindings, vault: fireflyVault });',
    '        return receipt ? ok({ removed: true, homeReset: false, receipt }) : err("conflict", "Heartbeat binding or home changed");',
    '      } catch { return err("unavailable", "Heartbeat removal not confirmed"); }',
    '    },',
    '    "bindings.remove"(p) {',
  ].join('\n'));
  source = 'import { removeHeartbeatIfCurrent } from ' + heartbeatSupport + ';\n' +
    'import * as fireflyVault from "./chunk-GOLMRQRW.js";\nimport { saveBindings } from "./chunk-77UYDI2A.js";\n' + source;
  return replace(source, '"bindings.get": () => ok(loadBindings(guard, paths.settingsDir))',
    '"bindings.get": () => ok(loadBindings(guard, paths.settingsDir, true))');
}

function patchHeartbeatBoundary(source) {
  const edit = (before, after) => { source = replace(source, before, after); };
  edit('async function autoRemoveBinding(deps, sessionId, reason) {', [
    'function fireflyStillBound(deps, row, permission) {',
    '  const data = loadBindings(deps.guard, deps.paths.settingsDir);',
    '  const grant = heartbeatGrant(row, permission);',
    '  return grant !== null && activeHeartbeatGrant(data.bindings, row.sessionId, permission) === grant;',
    '}',
    'async function autoRemoveBinding(deps, sessionId, reason, row) {',
  ].join('\n'));
  edit('    if (removeBinding(deps.guard, deps.paths.settingsDir, sessionId)) {', [
    '    const current = loadBindings(deps.guard, deps.paths.settingsDir).bindings.find(b => b.sessionId === sessionId);',
    '    if (!current || row?.sessionId !== sessionId || !row.addedAt || current.addedAt !== row.addedAt ||',
    '        ["deliver", "observe"].some(k => heartbeatGrant(current, k) !== heartbeatGrant(row, k))) return;',
    '    if (removeBinding(deps.guard, deps.paths.settingsDir, sessionId)) {',
  ].join('\n'));
  edit('function gateBoundTarget(deps, sessionId, session)', 'function gateBoundTarget(deps, sessionId, session, b)');
  edit('await autoRemoveBinding(deps, sessionId, verdict.reason);', 'await autoRemoveBinding(deps, sessionId, verdict.reason, b);');
  source = source.replaceAll('await autoRemoveBinding(deps, b.sessionId, verdict.reason);', 'await autoRemoveBinding(deps, b.sessionId, verdict.reason, b);');
  edit('await autoRemoveBinding(deps, b.sessionId, "unreachable");', 'await autoRemoveBinding(deps, b.sessionId, "unreachable", b);');

  edit('return { sessions, discardedLegacy: false };', 'return { sessions, epochs: raw.epochs, discardedLegacy: false };');
  edit('      if (!await gateBoundTarget(deps, b.sessionId, agent.session)) continue;\n      const cursor = Math.max(cursors[b.sessionId] ?? 0, 0);', [
    '      if (!fireflyStillBound(deps, b, "observe") || !await gateBoundTarget(deps, b.sessionId, agent.session, b)) continue;',
    '      throwIfAborted(bc.signal, "observe");',
    '      if (!fireflyStillBound(deps, b, "observe") || (agent.session?.id ?? agent.session?.header?.id) !== b.sessionId) continue;',
    '      const cursor = heartbeatCursor(loaded, b, sessionEventCount(agent.session));',
    '      if (cursor === null) continue;',
  ].join('\n'));
  edit('      if (seq > (cursors[b.sessionId] ?? 0)) {', [
    '      const saved = loaded.epochs?.[b.sessionId];',
    '      const epoch = b.fireflyObserveEpoch;',
    '      if (seq > (cursors[b.sessionId] ?? 0) || (epoch && (saved?.epoch !== epoch || saved?.seq !== seq))) {',
    '        if (epoch) loaded.epochs = { ...loaded.epochs, [b.sessionId]: { epoch, seq } };',
  ].join('\n'));
  edit('atomicWriteJsonSync(cursorFile, { version: 2, sessions: cursors });',
    'atomicWriteJsonSync(cursorFile, { version: 2, sessions: cursors, epochs: loaded.epochs });');
  edit('const cursors = loadCursors(path12.join(deps.paths.dataDir, "cursors.json")).sessions;',
    'const cursors = loadCursors(path12.join(deps.paths.dataDir, "cursors.json"));');
  edit('      const from = Math.max(cursors[b.sessionId] ?? 0, count - TOKEN_SAVER_ACTIVITY_SCAN);', [
    '      const cursor = heartbeatCursor(cursors, b, count);',
    '      if (cursor === null) continue;',
    '      const from = Math.max(cursor, count - TOKEN_SAVER_ACTIVITY_SCAN);',
  ].join('\n'));

  edit('async function hostUserMessage(text, label) {', 'async function hostUserMessage(text, label, grant) {');
  edit('the producer names its own kind.\n    source: { kind: "heartbeat", plugin: "heartbeat", form: "snapshot", sections: [{ name: "heartbeat", text: label }] }',
    'the producer names its own kind.\n    source: { kind: "heartbeat", plugin: "heartbeat", form: "snapshot", ...(grant ? { fireflyDeliveryGrant: grant } : {}), sections: [{ name: "heartbeat", text: label }] }');
  edit('async function agentTurn(deps, agent, prompt, label, idleWaitMs = IDLE_WAIT_TIMEOUT_MS, signal) {',
    'async function agentTurn(deps, agent, prompt, label, idleWaitMs = IDLE_WAIT_TIMEOUT_MS, signal, binding) {');
  edit('  agent.followup(await hostUserMessage(prompt, label));', [
    '  const message = await hostUserMessage(prompt, label, heartbeatGrant(binding, "deliver"));',
    '  throwIfAborted(signal, label);',
    '  if (binding && (!fireflyStillBound(deps, binding, "deliver") || (agent.session?.id ?? agent.session?.header?.id) !== binding.sessionId)) return null;',
    '  agent.followup(message);',
  ].join('\n'));
  edit('    const acquired = await acquireTargetAgent(deps, b.sessionId);', [
    '    if (!fireflyStillBound(deps, b, "deliver")) continue;',
    '    const acquired = await acquireTargetAgent(deps, b.sessionId);',
    '    if (!fireflyStillBound(deps, b, "deliver")) { acquired?.release(); continue; }',
  ].join('\n'));
  edit('liveTarget = { sessionId: b.sessionId, ...acquired };', 'liveTarget = { sessionId: b.sessionId, binding: b, ...acquired };');
  edit('  if (!liveTarget && candidates.length > 0) {', [
    '  if (!liveTarget && candidates.some(b => !fireflyStillBound(deps, b, "deliver"))) return;',
    '  if (!liveTarget && candidates.length > 0) {',
  ].join('\n'));
  edit('      spokenRaw = await agentTurn(bc.deps, voiceAgent, phrasePrompt, "expression", EXPRESSION_IDLE_WAIT_MS, bc.signal);', [
    '      spokenRaw = await agentTurn(bc.deps, voiceAgent, phrasePrompt, "expression", EXPRESSION_IDLE_WAIT_MS, bc.signal, liveTarget?.binding);',
    '      if (spokenRaw === null) return;',
  ].join('\n'));
  edit('      const late = spokeTextSince(voiceAgent.session, beforeSeq);',
    '      if (liveTarget && !fireflyStillBound(deps, liveTarget.binding, "deliver")) return;\n      const late = spokeTextSince(voiceAgent.session, beforeSeq);');
  edit('    const concludedThisTurn = wasConcludeRequested();',
    '    if (liveTarget && !fireflyStillBound(deps, liveTarget.binding, "deliver")) return;\n    const concludedThisTurn = wasConcludeRequested();');
  return 'import { activeHeartbeatGrant, heartbeatGrant, heartbeatCursor } from ' + heartbeatSupport + ';\n' + source;
}

function patchHeartbeatObserve(source) {
  const before = 'if (d?.source && (d.source.kind === "heartbeat" || d.source.kind === "plugin" || d.source.plugin === "heartbeat")) continue;';
  const after = 'if (d?.source && (d.source.kind === "heartbeat" || d.source.kind === "plugin" || d.source.kind === "fish-wake" || d.source.kind === "learning-context" || String(d.source.kind || "").startsWith("ds-bot-") || d.source.plugin === "heartbeat")) continue;';
  const parts = source.split(before);
  if (parts.length !== 3) throw new Error(`expected two matches for heartbeat observe filter, got ${parts.length - 1}`);
  return parts.join(after);
}

function patchHeartbeatTimeInject(source) {
  source = replace(
    source,
    [
      '      let text = renderTimeText({',
      '        now,',
      '        timeZone: opts.timeZone,',
      '        lastMessageTime: lastMessageTime(payload.agent.session)',
      '      });',
    ].join('\n'),
    [
      '      const hasHostTime = Array.isArray(decision.messages) && decision.messages.some((m) => {',
      '        const k = m?.source?.kind;',
      '        return k === "ds-bot-time-context" || k === "time-context" || k === "time-sampled";',
      '      });',
      '      let text = hasHostTime ? "" : renderTimeText({',
      '        now,',
      '        timeZone: opts.timeZone,',
      '        lastMessageTime: lastMessageTime(payload.agent.session)',
      '      });',
    ].join('\n'),
  );
  source = replace(
    source,
    '          if (statusLine) text += `\n${statusLine}`;',
    '          if (statusLine) text = text ? `${text}\n${statusLine}` : statusLine;',
  );
  return replace(
    source,
    '      const message = createUserMessage({\n        content: [{ type: "text", text }],',
    '      if (!text.trim()) return decision;\n      const message = createUserMessage({\n        content: [{ type: "text", text }],',
  );
}

function patchAgentContext(source) {
  const helper = JSON.stringify(new URL('./freehand-context.mjs', import.meta.url).href);
  const dispatch = replace(source,
    'const stream = preparedCall?.stream(request) ?? this.loopCtx.llm.stream(request);',
    'const stream = dispatchContextRequest(this.session, request, (input) => {\n'
      + '\t\t\t\t\tconst modelRequest = input === request ? request : markAgentLoopRequest(input);\n'
      + '\t\t\t\t\treturn preparedCall?.stream(modelRequest) ?? this.loopCtx.llm.stream(modelRequest);\n'
      + '\t\t\t\t}, { turn, step, route: preparedFreehandRoute(preparedCall) });');
  const measured = replace(dispatch,
    'const result = await this.loopCtx.tools.execute({',
    'const result = await measureContextToolBatch(this.session, signal, toolCalls.length, () => this.loopCtx.tools.execute({');
  return `import { preparedFreehandRoute } from ${freehandRoute};\nimport { dispatchContextRequest, markContextDispatchAvailable, measureContextToolBatch } from ${helper};\nmarkContextDispatchAvailable();\n` + replace(measured,
    'toolSet: decision.toolSet\n\t\t\t\t\t});',
    'toolSet: decision.toolSet\n\t\t\t\t\t}));');
}

function patchPreparedRoute(source) {
  const contract = JSON.stringify(new URL('./responses-contract.mjs', import.meta.url).href);
  const iterator = 'const iterator = toStreamChunks(snapshot.models.streamSimple(model, context, {';
  source = replace(source, iterator, 'const native = model.api === "openai-responses" ? createResponsesContract() : null;\n\t\t\t\t' + iterator);
  const profile = '...profileOptions(profile, reasoning, apiKey),';
  source = replace(source, profile, profile + '\n\t\t\t\t\t...(native ? { onProviderStreamEvent: native.observe } : {}),');
  source = replace(source, 'yield result.value;', 'if (native) yield* native.project(result.value); else yield result.value;');
  return `import { createResponsesContract } from ${contract};\nimport { bindFreehandRoute } from ${freehandRoute};\n` + replace(patchAnthropicCompat(source),
    'return Promise.resolve({\n\t\t\tmodel: this.modelInfo(snapshot, provider, model),\n\t\t\tstream: (options) => this.streamWithSnapshot(options, snapshot)\n\t\t});',
    'return Promise.resolve(bindFreehandRoute({\n\t\t\tmodel: this.modelInfo(snapshot, provider, model),\n\t\t\tstream: (options) => this.streamWithSnapshot(options, snapshot)\n\t\t}, snapshot, this.modelOf(snapshot, provider, model), "pi-ai:0.2.2-rc.5"));');
}

function patchCarryPreparedRoute(source) {
  const memory = JSON.stringify(new URL('./learning-memory.mjs', import.meta.url).href);
  source = replace(source, 'streamWithRegistration(options, prepared) {', [
    'streamWithRegistration(options, prepared) {',
    '\t\t\tconst projected = projectLearningMemory(options);',
    '\t\t\tif (projected !== options) options = isAgentLoopRequest(options) ? markAgentLoopRequest(projected) : projected;',
  ].join('\n'));
  const opening = 'let dispatched = false;\n\t\t\treturn Object.freeze({';
  const closing = 'dispatch: (options) => adapterCall.stream(options)\n\t\t\t\t\t});\n\t\t\t\t}\n\t\t\t});';
  return `import { projectLearningMemory } from ${memory};\nimport { carryFreehandRoute } from ${freehandRoute};\n` + replace(replace(source, opening,
    'let dispatched = false;\n\t\t\treturn carryFreehandRoute(Object.freeze({'), closing, closing.slice(0, -2) + '), adapterCall);');
}

// Use a new action kind so an old host rejects the request before mutating
// anything. Additional fields on the old edit action may be stripped by Zod.
function patchQueueSchemas(source, url) {
  source = patchObservations(source, url);
  for (const object of ['object', 'strictObject']) {
    const remove = `}), z.${object}({\n  'kind': z.literal("remove").readonly(),\n}), z.${object}({\n  'kind': z.literal("steer").readonly(),`;
    source = replace(source, remove, [
      `}), z.${object}({`,
      `  'kind': z.literal("edit-if-current").readonly(),`,
      `  'expectedLane': z.enum(["next-turn", "next-step"]).readonly(),`,
      `  'expectedText': z.array(z.string()).min(1).readonly(),`,
      `  'content': z.array(z.${object}({ 'type': z.literal("text"), 'text': z.string() })).readonly(),`,
      remove,
    ].join('\n'));
  }
  const start = source.indexOf("    'session/updateQueue': {");
  const end = source.indexOf("    'session/wait': {", start);
  if (start < 0 || end < start) throw new Error('queue schema metadata missing');
  let count = 0;
  const entry = source.slice(start, end).replace(/^( +jsonSchema: )(\{[^\n]+\}),$/gm, (line, prefix, json) => {
    const schema = JSON.parse(json);
    const union = schema.properties?.action?.oneOf;
    if (!union) return line;
    const original = union[0];
    if (original?.properties?.kind?.const !== 'edit') throw new Error('queue edit metadata mismatch');
    union.splice(1, 0, {
      ...original,
      properties: {
        ...original.properties,
        kind: { type: 'string', const: 'edit-if-current' },
        expectedLane: { type: 'string', enum: ['next-turn', 'next-step'] },
        expectedText: { type: 'array', items: { type: 'string' }, minItems: 1 },
      },
      required: [...original.required, 'expectedLane', 'expectedText'],
    });
    count++;
    return prefix + JSON.stringify(schema) + ',';
  });
  if (count !== 2) throw new Error('expected both queue request metadata variants');
  return source.slice(0, start) + entry + source.slice(end);
}

// Both halves must be pinned. An unpatched controller could otherwise ignore
// an extra positional argument even if the generated codec accepted it.
function patchObservations(source, url) {
  const controller = readFileSync(new URL('index.js', url), 'utf8').replace(/\r\n/g, '\n');
  const [hashes] = patches['@deepseek-ai/dsh-api-session-controller/lib/index.js'];
  if (!hashes.includes(createHash('sha256').update(controller).digest('hex'))) return source;
  patchQueueController(controller); // validate all pinned replacements before exposing the argument
  for (const method of ['cancel', 'prompt', 'updateQueue']) {
    const start = source.indexOf("    'session/" + method + "': {");
    const end = source.indexOf('\n      ],', start);
    if (start < 0 || end < start) throw new Error('missing session command metadata: ' + method);
    source = source.slice(0, end) + "\n        observationParameter('" + method + "', z)," + source.slice(end);
  }
  return 'import { observationParameter } from ' + sessionObservation + ';\n' + source;
}

const sessionObservation = JSON.stringify(new URL('./session-observation.mjs', import.meta.url).href);
function patchSessionActions(source) {
  // Retain the sessionId/authorization, existing admission and same-request
  // deduplication paths. Check each observation at the last synchronous mutation.
  source = replace(source, 'cancel(request) {\n\t\t\treturn this.commands.cancel(request);',
    'cancel(request, observed) {\n\t\t\treturn this.commands.cancel(request, observed);');
  source = replace(source, 'cancel(request) {\n\t\tconst agent =', 'cancel(request, observed) {\n\t\tconst agent =');
  source = replace(source, 'agent.cancel({ kind: "user" }, { keepInbox: true });',
    'if (observed !== undefined) checkOpenTurn(this.ctx, agent, observed);\n\t\tagent.cancel({ kind: "user" }, { keepInbox: true });');
  source = replace(source, 'updateQueue(request) {\n\t\t\treturn this.commands.updateQueue(request);',
    'updateQueue(request, observed) {\n\t\t\treturn this.commands.updateQueue(request, observed);');
  source = replace(source, 'async updateQueue(request) {', 'async updateQueue(request, observed) {');
  source = replace(source, 'const { target, message } = located;',
    'const { target, message } = located;\n\t\tcheckQueueRow(this.ctx, agent, request, target, message, observed);');
  source = replace(source, 'async prompt(request, signal) {',
    'async prompt(request, observed, signal) {\n\t\t\tif (signal === undefined) { signal = observed; observed = undefined; }');
  source = replace(source, 'return this.commands.prompt(request, source);',
    'return this.commands.prompt(request, source, observed);');
  source = replace(source, 'async prompt(request, source) {', 'async prompt(request, source, observed) {');
  source = replace(source, 'if (request.mode !== "queue" || this.continuation.stateOf(agent.session).ending === null', [
    'const ending = this.continuation.stateOf(agent.session).ending;',
    '\t\t\t\tcheckRetry(this.ctx, agent, observed, ending);',
    '\t\t\t\tif (request.mode !== "queue" || ending === null',
  ].join('\n'));
  // Do not even start attachment admission for a stale steer. Recheck at
  // mutation too: model/attachment admission may itself outlive the turn.
  source = replace(source, 'const admission = resolvePromptFileReceipts(request.content,',
    'if (observed !== undefined) checkOpenTurn(this.ctx, agent, observed);\n\t\tconst admission = resolvePromptFileReceipts(request.content,');
  source = replace(source, 'if (request.mode === "steer") agent.steer(message);',
    'if (observed !== undefined) checkOpenTurn(this.ctx, agent, observed);\n\t\t\t\t\tif (request.mode === "steer") agent.steer(message);');
  return 'import { checkOpenTurn, checkRetry, checkQueueRow } from ' + sessionObservation + ';\n' + source;
}

function patchQueueController(source) {
  source = replace(source, 'async updateQueue(request) {\n\t\tif (request.action.kind === "edit") {',
    'async updateQueue(request) {\n\t\tif (request.action.kind === "edit" || request.action.kind === "edit-if-current") {');
  source = replace(source, 'case "edit":\n\t\t\t\tagent.inbox.replace(request.itemId, freezeMessage({', [
    'case "edit-if-current": {',
    '\t\t\t\tconst { expectedLane, expectedText } = request.action;',
    '\t\t\t\tif (target !== expectedLane || message.source?.kind !== "user" ||',
    '\t\t\t\t\t!Array.isArray(expectedText) || message.content.length !== expectedText.length ||',
    '\t\t\t\t\tmessage.content.some((block, i) => block.type !== "text" || block.text !== expectedText[i])) {',
    '\t\t\t\t\tthrow new RemoteError("session/queue-item-changed", "the queued text changed before saving", { itemId: request.itemId });',
    '\t\t\t\t}',
    '\t\t\t}',
    '\t\t\t// Fall through to reuse the existing synchronous Inbox mutation.',
    '\t\t\tcase "edit":',
    '\t\t\t\tagent.inbox.replace(request.itemId, freezeMessage({',
  ].join('\n'));
  return patchSessionActions(source);
}

// Match the exact upstream files or the bytes produced by chat-plugin-repairs.mjs.
// The load hook only modifies the in-memory source and skips other versions.
const patches = {
  'deep-view/src/core/views.js': [['bebb9462e2d01e7cf9e960e9dfc4d55c60bb2acfd80e8ad7e3c7b96bc60b1394'], patchViewChecks],
  'deep-view/src/core/tool-schema.js': [['c9a15d84c46d95ddd2d7d24255e86046288a67f37b19945a5ee75cff7fcd9435'], patchViewTool],
  'deep-view/client.js': [['25f7b26768015cf57310a256a6987cbce37146202950576fecf62807517d42a6'], patchViewChecks],
  'ds-bot/client.js': [['fe205634fd6aa1b5b1f2fce260930b04377b1479551093afe143ce7e9ada5951'], patchViewChecks],
  'ds-bot/src/host/prompt.js': [['7cfbbd18e181190b8e1cf81f893debca9c44425e1655060a9e574028177f7d2c'], patchBotPrompt],
  'ds-bot/src/host/memory.js': [['13f0c0c186858e52f586dacfc8eef8105cdf34a12aa09b10dcdf24822383783b'], patchBotMemory],
  '@deepseek-ai/dsh-api-session-controller/lib/index.js': [['c6ce8f8014d943c8f2dceaf7a9b184a56b2de757de6097938646549d2d2a9087'], patchQueueController],
  '@deepseek-ai/dsh-api-session-controller/lib/typert.host.js': [['16074047e84df9f0e54be62316b35a3d3f35fc53e8ab6b755699b10fa1aed436'], patchQueueSchemas],
  '@deepseek-ai/dsh-agent-loop/lib/index.js': [['f09f60814d4e96a880f41b9fc3832f33c56a28f954f48810d8439ce83ad6ffa8'], patchAgentContext],
  'dsh-feiyu-mood/lib/index.js': [[
    '45324807c2df31da3c8d68144c2123b594ddaf3b4b37bb222b0ac486f9b6d42e',
    '46404dc0e1600202626755ecaf633a6699847790729a84b624f6d3e2744ab920',
  ], patchMood],
  'dsh-fish-tone/lib/index.js': [['e5c991c8a7543fec1ffd6f30497ed72a337057f2b0271ec9eb250e59863e6b90'], patchTone],
  'dsh-fish-tone-flavor/lib/index.js': [['abd856fbef15d84ac61debb392d3d994365667129768bc90c4b9fbfc8489fd30'], patchFlavor],
  'dsh-memewiki/lib/index.js': [['4d5aa8e8326a0e1833c9492a0c66f1d44af2e9c16897a2f86a8f7d756a83466a'], patchMemeWiki],
  '@deepseek-ai/dsh-llm/lib/index.js': [['1ed664800193b1ee9906fdb6fb79971a5a2817c20b939d151bc0ec596c5827d2'], patchCarryPreparedRoute],
  '@deepseek-ai/dsh-llm-pi-ai/lib/index.js': [['e956da3d7300e1426e13e14f47e6f981dd1ca345633a406568ee5058ad93e9d8'], patchPreparedRoute],
  '@ssamurias/dsh-fish/lib/turns.js': [['af3f05080c33186cb9515246b20d9c8c6c0427f32c3b907b0d8e15632974b644'], patchFishTurns],
  '@kanadego/dsh-heartbeat/dist/chunk-77UYDI2A.js': [['2c85782b2adf696f7b35e2a26e02cbdc11f1ac1d1ed8f5e8827b21acfaab4ce3'], text => text],
  '@kanadego/dsh-heartbeat/dist/chunk-ABFO4QII.js': [[
    'bf6a12c226ed51c5de0cf086d89f37ab59833f9f03f7faecc24d77442ce0b715',
    'cfa3170c523a79413c4b223fa04c321dc96bc52e67f65a8083666b1061b5b181',
  ], patchHeartbeatObserve],
  '@kanadego/dsh-heartbeat/dist/index.js': [['e42f4201e2cdecf6adc28ca43481c88665aceb6bf270261e1ac9efa256531ca7'], patchHeartbeatTimeInject],
};

export function patchInstalledModule(url, result) {
  if (result.format !== 'module' || !url.startsWith('file:')) return result;
  const match = new URL(url).pathname.match(/\/node_modules\/((?:@[^/]+\/)?[^/]+)\/((?:lib|dist)\/[^/]+\.js|src\/host\/(?:prompt|memory)\.js|src\/core\/(?:views|tool-schema)\.js|client\.js)$/);
  const key = match ? `${match[1]}/${match[2]}` : undefined;
  if (!key || !Object.hasOwn(patches, key) || result.source == null) return result;
  const [expected, apply] = patches[key];
  const bytes = typeof result.source === 'string' ? result.source : Buffer.from(result.source);
  const source = bytes.toString().replace(/\r\n/g, '\n');
  if (!expected.includes(createHash('sha256').update(source).digest('hex'))) return result;
  try {
    let patched = apply(source, url);
    if (match[1] === heartbeatPackage && managedHeartbeat(url)) {
      patched = heartbeatModules[match[2].slice('dist/'.length)](patched);
    }
    return patched === source ? result : { ...result, source: patched };
  } catch (error) {
    console.warn('[firefly] Unable to apply compatibility fix for ' + key + ': ' + error.message);
    return result;
  }
}
