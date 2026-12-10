import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';

const versions = new Map([
  ['@ssamurias/dsh-fish', '1.1.7'],
  ['@kanadego/dsh-heartbeat', '2.3.0'],
  ['dsh-feiyu-mood', '0.9.6'],
]);
const fishGrowthReview = "'./firefly-growth-review.mjs'";

// A bound conversation uses the host's Bot permissions. Standalone Fish
// conversations still use the upstream Fish whitelist.
const fishBotToolScope = `let fireflyBotSession = ''

function usesFireflyBotTools(agent) {
  return Boolean(fireflyBotSession && agentSessionId(agent) === fireflyBotSession)
}

export function syncFireflyBotToolScope(root) {
  const wasBound = Boolean(fireflyBotSession)
  let binding
  try { binding = JSON.parse(readFileSync(join(root, 'firefly-bot-binding.json'), 'utf8')) } catch {}
  fireflyBotSession = typeof binding?.botId === 'string' && binding.botId &&
    typeof binding.sessionId === 'string' ? sidKey(binding.sessionId) : ''
  const changed = wasBound !== Boolean(fireflyBotSession)
  if (!fireflyBotSession) return changed

  const agent = herFor(fireflyBotSession)
  const runtime = agent && agentRuntime.get(agent)
  if (!runtime) return changed
  // Cancel pending retries and dispose only the scopes installed by Fish.
  runtime.gen++
  runtime.disposeRestrict?.()
  runtime.disposeGuard?.()
  runtime.disposeRestrict = null
  runtime.disposeGuard = null
  agentRuntime.delete(agent)
  return changed
}
`;

async function repairFile(dir, relative, edits) {
  const file = path.join(dir, relative);
  const original = await readFile(file, 'utf8');
  let text = original;
  for (const [before, after] of edits) {
    if (text.includes(after)) continue;
    const at = text.indexOf(before);
    if (at < 0 || at !== text.lastIndexOf(before)) {
      throw new Error(`Unrecognized bundled plugin code at ${relative}`);
    }
    text = text.replace(before, () => after);
  }
  if (text !== original) await writeFileAtomic(file, text, {});
}

const moodRetry = `async function* streamMoodJudgment(llm, options) {
  function retryDelay(error) {
    const status = Number(error?.status ?? error?.statusCode ?? /^\\s*(\\d{3})\\b/.exec(error?.message ?? '')?.[1]);
    const temporary = status
      ? [408, 429, 500, 502, 503, 504].includes(status)
      : ['SERVER', 'RATE_LIMIT', 'TRANSPORT', 'TIMEOUT', 'ECONNRESET', 'ETIMEDOUT'].includes(error?.code);
    const wait = Number(error?.providerRetryAfterMs) || 0;
    return temporary && wait <= 5000 ? Math.max(wait, 800) : 0;
  }

  for (let attempt = 0; ; attempt++) {
    const chunks = [];
    let delay = 0;
    try {
      for await (const chunk of llm.stream(options)) {
        chunks.push(chunk);
        if (!attempt && chunk?.type === 'finish' && chunk.reason?.kind === 'error') {
          delay = retryDelay(chunk.reason.failure);
        }
      }
    } catch (error) {
      delay = attempt ? 0 : retryDelay(error);
      if (!delay) throw error;
    }
    if (!delay) {
      yield* chunks;
      return;
    }
    await new Promise((resolve) => setTimeout(resolve, delay));
  }
}

`;

/** Patch only the pinned, app-owned copies, including copies from older installs. */
export async function repairChatPlugin(name, dir) {
  if (!versions.has(name)) return;
  const manifest = JSON.parse(await readFile(path.join(dir, 'package.json'), 'utf8'));
  if (manifest.version !== versions.get(name)) return;

  if (name === '@ssamurias/dsh-fish') {
    await repairFile(dir, 'lib/restrict.js', [
      ['function agentSessionId(agent) {', fishBotToolScope + '\nfunction agentSessionId(agent) {'],
      ["  const her = herFor(sessionId, agent)\n  if (!her) return null\n  const seen = visibleToolsOf(her)\n  if (!seen) return null",
        "  const her = herFor(sessionId, agent)\n  if (!her || usesFireflyBotTools(her)) return null\n  const seen = visibleToolsOf(her)\n  if (!seen) return null"],
      ["export function configuredAllowTools() {", "export function configuredAllowTools(sessionId = '') {\n  if (fireflyBotSession && sidKey(sessionId) === fireflyBotSession) return null"],
      ["export function currentToolSurface() {", "export function currentToolSurface() {\n  if (fireflyBotSession) return ''"],
      ["export function toolSurfaceFor(agent, { herDir = '' } = {}) {", "export function toolSurfaceFor(agent, { herDir = '' } = {}) {\n  if (usesFireflyBotTools(agent)) return ''"],
      ["  const say = log ?? (() => {})\n  if (!enabled) {", "  const say = log ?? (() => {})\n  syncFireflyBotToolScope(root || rootDir())\n  if (!enabled) {"],
      ['      rememberHer(agent)\n      const scopedTools', '      rememberHer(agent)\n      if (usesFireflyBotTools(agent)) return\n      const scopedTools'],
      ['      const rt = { allowSet: new Set(allow), disposeRestrict: null, gen: 0 }',
        '      const rt = { allowSet: new Set(allow), disposeRestrict: null, disposeGuard: null, gen: 0 }'],
      ['            agent.ctx.effect?.(() => disposeGuard)', '            rt.disposeGuard = disposeGuard\n            agent.ctx.effect?.(() => () => rt.disposeGuard?.())'],
      ["            if (String(exec?.name ?? '') !== 'schedule_edit') return next()",
        "            if (agentRuntime.get(agent) !== rt || String(exec?.name ?? '') !== 'schedule_edit') return next()"],
      ["            if (String(exec?.name ?? '') !== 'schedule_create' || result?.isError) return",
        "            if (agentRuntime.get(agent) !== rt || String(exec?.name ?? '') !== 'schedule_create' || result?.isError) return"],
      ["  if (!names || !names.length) return currentToolSurface()", "  if (!names || !names.length) return surfaceNow"],
      ["  if (!allow || !allow.length) return currentToolSurface()", "  if (!allow || !allow.length) return surfaceNow"],
      ["  if (!truth.length) return currentToolSurface()", "  if (!truth.length) return surfaceNow"],
    ]);
    await repairFile(dir, 'lib/scheduler.js', [
      ['unverified ? configuredAllowTools() : null', 'unverified ? configuredAllowTools(sessionId) : null'],
    ]);
    await repairFile(dir, 'lib/ask.js', [
      ["        '不需要解释你在用哪个工具，也不用道谢。',",
        "        '请求文件或工具的答复只会记录同意，实际权限由用户在设置里调整。' +\n        '不需要解释你在用哪个工具，也不用道谢。',"],
    ]);
    const growthModule = await readFile(new URL('./fish-growth-review.mjs', import.meta.url), 'utf8');
    await writeFileAtomic(path.join(dir, 'lib', 'firefly-growth-review.mjs'), growthModule, {});
    await repairFile(dir, 'lib/derive.js', [
      ["import { peopleOf, PEOPLE_MAX } from './people.js'", `import { peopleOf, PEOPLE_MAX } from './people.js'\nimport { applyGrowthReview } from ${fishGrowthReview}`],
      ['function visibleEvents(ordered = []) {', 'function visibleEvents(ordered = []) {\n  ordered = applyGrowthReview(ordered)'],
    ]);
    await repairFile(dir, 'lib/recall.js', [
      ["import { rootDir, readEvents, listDiary, readDaily, DAILY_JOIN } from './store.js'", `import { rootDir, readEvents, listDiary, readDaily, DAILY_JOIN } from './store.js'\nimport { recallGrowthEvents } from ${fishGrowthReview}`],
      ['const { events } = await readEvents(root)', 'const events = recallGrowthEvents((await readEvents(root)).events)'],
    ]);
    await repairFile(dir, 'lib/observe-state.js', [
      ["import { readEvents, paths, readDaily, listDiary, diaryDatesWritten } from './store.js'", `import { readEvents, paths, readDaily, listDiary, diaryDatesWritten, appendEvent } from './store.js'\nimport { growthReviewMarker, growthReviewRows, serializeGrowthReview } from ${fishGrowthReview}`],
      ["import { selfDocStatus } from './selfdoc.js'", "import { selfDocStatus, refreshSelfDoc } from './selfdoc.js'"],
      ["    ['/beliefs', async (_req, res) => {", `    ['/firefly-growth-review', async (req, res) => {
      if (new URL(req.url ?? '/', 'http://localhost').pathname !== '/dsh-fish/firefly-growth-review') return send(res, 404, { ok: false })
      if (req.method === 'GET') {
        const { events } = await readEvents(root)
        const { config } = await loadConfig(root)
        const model = deriveSelf(events, { growthDays: config.growthDays, owner: config.owner })
        return send(res, 200, { ok: true, rows: growthReviewRows(events, model.beliefsHistory) })
      }
      if (req.method !== 'POST') return send(res, 405, { ok: false })
      if (!/^application\\/json(?:\\s*;|$)/i.test(req.headers?.['content-type'] ?? '')) return send(res, 415, { ok: false })
      let body
      try { body = JSON.parse(await readBody(req, 2048)) } catch { return send(res, 400, { ok: false }) }
      if (!body || typeof body !== 'object' || Array.isArray(body)) return send(res, 400, { ok: false })
      return serializeGrowthReview(root, async () => {
        const { events } = await readEvents(root)
        const result = growthReviewMarker(events, body)
        if (result.status !== 200) return send(res, result.status, { ok: false })
        const marker = await appendEvent({ type: 'meta', text: result.text }, { source: 'system' }, root)
        const doc = await refreshSelfDoc(root, { tenant: deps?.tenancy?.tenant })
        return send(res, 200, { ok: true, id: marker.id, identityRefreshed: doc.ok === true })
      })
    }],
    ['/beliefs', async (_req, res) => {`],
    ]);
    for (const tool of ['look', 'sub', 'watch']) {
      await repairFile(dir, `lib/${tool}.js`, [
        ['ctx: tenancy.ctx }', 'ctx: tenancy.ctx, isHerSession: tenancy.isHerSession }'],
      ]);
    }
    await repairFile(dir, 'lib/tenant.js', [
      ['export function callerInRoot(root, exec, ctx = null) {', `export function callerInRoot(root, exec, ctx = null, isHerSession) {
  const { sessionId: boundSession } = callerOf(exec, ctx)
  if (boundSession && typeof isHerSession === 'function') {
    try { if (isHerSession(boundSession) === true) return true } catch {}
  }`],
    ]);
    await repairFile(dir, 'lib/use.js', [
      ['withUse(def, { root, tool, ctx = null })', 'withUse(def, { root, tool, ctx = null, isHerSession })'],
      ['callerInRoot(root, exec, ctx)', 'callerInRoot(root, exec, ctx, isHerSession)'],
      ['withUseDuringRegistration(_ctx, root, fn)', 'withUseDuringRegistration(_ctx, root, fn, isHerSession)'],
      ['tool: def?.name, ctx: _ctx })', 'tool: def?.name, ctx: _ctx, isHerSession })'],
    ]);
    await repairFile(dir, 'lib/index.js', [
      ['      })\n    }\n\n    // 观测台路由', '      }, tenancy.isHerSession)\n    }\n\n    // 观测台路由'],
    ]);
    await repairFile(dir, 'lib/bili.js', [
      ['{ bvid, cid, qn: o.qn ?? 64, fnval: 16, fourk: 0 }',
        "{ bvid, cid, qn: o.qn ?? 64, fnval: 16, fourk: 0, ...(process.env.DSH_IOS_HOME ? { platform: 'html5' } : {}) }"],
    ]);
    await repairFile(dir, 'lib/video.js', [
      ['  const url = pu.data.url\n', `  let downloaded
  if (process.env.DSH_IOS_HOME && isHttp(pu.data.url)) {
    try {
      const { downloadFishVideo } = await import('/opt/dsh/nodejs-project/runtime/fish-video-download.mjs')
      downloaded = await downloadFishVideo(pu.data.url, { referer: 'https://www.bilibili.com/', userAgent: UA })
    } catch (error) {
      return fail(\`视频下载失败：\${error.message}\`)
    }
  }
  try {
  const url = downloaded?.file ?? pu.data.url
`],
      ["  const tile = await runFfmpeg(ff.bin, [\n", `  const tileInput = downloaded
    ? ['-f', 'image2', '-start_number', '0', '-i', join(downloaded.dir, 'frame-%02d.png')]
    : ['-f', 'image2pipe', '-i', '-']
  if (downloaded) {
    for (const [i, frame] of shots.entries()) {
      await fs.writeFile(join(downloaded.dir, \`frame-\${String(i).padStart(2, '0')}.png\`), frame)
    }
  }
  const tile = await runFfmpeg(ff.bin, [
`],
      ["    '-f', 'image2pipe', '-i', '-',", '    ...tileInput,'],
      ['stdin: Buffer.concat(shots)', 'stdin: downloaded ? null : Buffer.concat(shots)'],
      ['    times: times.map((t) => Math.round(t * 10) / 10),\n  }\n}', `    times: times.map((t) => Math.round(t * 10) / 10),
  }
  } finally {
    await downloaded?.dispose().catch(() => {})
  }
}`],
    ]);
  } else if (name === '@kanadego/dsh-heartbeat') {
    await repairFile(dir, 'dist/chunk-ABFO4QII.js', [
      ['      fs5.rmSync(leftover, { force: true });', '      if (leftover) fs5.rmSync(leftover, { force: true });'],
    ]);
  } else {
    const judge = 'async function judge(ctx, agent, userText, reply, mode, o) {';
    await repairFile(dir, 'lib/index.js', [
      [judge, moodRetry + judge],
      ['for await (const chunk of ctx.llm.stream({\n      provider: t.provider,', 'for await (const chunk of streamMoodJudgment(ctx.llm, {\n      provider: t.provider,'],
    ]);
  }
}
