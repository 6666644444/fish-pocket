import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { writeFileAtomic } from '@deepseek-ai/dsh-atomic-write';

const versions = new Map([
  ['@ssamurias/dsh-fish', '1.1.7'],
  ['@kanadego/dsh-heartbeat', '2.3.0'],
  ['dsh-feiyu-mood', '0.9.6'],
]);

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
