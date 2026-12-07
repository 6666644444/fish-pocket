// The detailed diagrams in docs/architecture.md, drawn the same way as the
// overview: boxes and arrows placed by hand on a 900-wide canvas, on white.
// Run from docs/assets/architecture.mjs, which writes the overview too:
//
//   node docs/assets/architecture.mjs
//
// A box is { x, y, w, h, kind, title, lines }. A line in backticks is set in
// monospace. Kinds follow the overview's layers: `app` (the app, solid blue),
// `eng` (the engine and its plugins), `low` (the compatibility layer), `bridge`
// (the native bridge), `data` (files on disk), `os` (iOS) and `ext` (outside
// the app).
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';

const KINDS = {
  app: { fill: '#0969da', stroke: 'none', title: '#ffffff', sub: '#ddf4ff' },
  eng: { fill: '#ddf4ff', stroke: '#54aeff', title: '#1f2328', sub: '#59636e' },
  low: { fill: '#f6f8fa', stroke: '#d1d9e0', title: '#1f2328', sub: '#59636e' },
  bridge: { fill: '#fff8c5', stroke: '#d4a72c', title: '#1f2328', sub: '#59636e' },
  data: { fill: '#ffffff', stroke: '#8c959f', dash: '5 4', title: '#1f2328', sub: '#59636e' },
  os: { fill: '#eaeef2', stroke: 'none', title: '#1f2328', sub: '#59636e' },
  ext: { fill: 'none', stroke: '#8c959f', dash: '5 4', title: '#1f2328', sub: '#59636e' },
};

const BASE = { bg: '#ffffff', text: '#1f2328', muted: '#59636e', frame: '#afb8c1', arrow: '#59636e', up: '#9a6700' };

const W = 900;
const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const mono = (s) => s.startsWith('`') && s.endsWith('`');
const bare = (s) => (mono(s) ? s.slice(1, -1) : s);

/** Where an edge leaves or enters a box: side t/b/l/r, `at` 0..1 along it. */
function anchor(box, side, at = 0.5) {
  switch (side) {
    case 't': return [box.x + box.w * at, box.y];
    case 'b': return [box.x + box.w * at, box.y + box.h];
    case 'l': return [box.x, box.y + box.h * at];
    default: return [box.x + box.w, box.y + box.h * at];
  }
}

/**
 * An edge between two boxes, drawn with right angles.
 * opts: from/to sides ('b', 't', 'l', 'r'), fromAt/toAt, via (the coordinate of
 * the middle leg), points (explicit corners instead), label + labelAt [x, y],
 * dashed, tone ('up' for the native bridge's way back to the app), noArrow.
 */
function edge(a, b, opts = {}) {
  const from = opts.from ?? 'b';
  const to = opts.to ?? 't';
  const p0 = anchor(a, from, opts.fromAt);
  const p1 = anchor(b, to, opts.toAt);
  let pts;
  if (opts.points) {
    pts = [p0, ...opts.points, p1];
  } else if ('tb'.includes(from) && 'tb'.includes(to)) {
    const y = opts.via ?? (p0[1] + p1[1]) / 2;
    pts = p0[0] === p1[0] ? [p0, p1] : [p0, [p0[0], y], [p1[0], y], p1];
  } else if ('lr'.includes(from) && 'lr'.includes(to)) {
    const x = opts.via ?? (p0[0] + p1[0]) / 2;
    pts = p0[1] === p1[1] ? [p0, p1] : [p0, [x, p0[1]], [x, p1[1]], p1];
  } else if ('lr'.includes(from)) {
    pts = [p0, [p1[0], p0[1]], p1];
  } else {
    pts = [p0, [p0[0], p1[1]], p1];
  }
  return { pts, ...opts };
}

/** `fromAt` that puts an edge straight down from `parent` onto the middle of `child`. */
const below = (parent, child) => (child.x + child.w / 2 - parent.x) / parent.w;

function measure(s, size, isMono) {
  return [...s].reduce((n, c) => n + (c.charCodeAt(0) > 0x2e80 ? size : size * (isMono ? 0.6 : 0.56)), 0);
}

function render(diagram) {
  const k = KINDS;
  const t = BASE;
  const out = [];
  out.push(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${W} ${diagram.h}" role="img" aria-label="${esc(diagram.label)}">`);
  out.push(`<style>text{font-family:-apple-system,BlinkMacSystemFont,'PingFang SC','Noto Sans CJK SC','Microsoft YaHei','Segoe UI',Helvetica,Arial,sans-serif;fill:${t.text}}.m{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}</style>`);
  out.push('<defs>'
    + `<marker id="a" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0 0L10 5L0 10z" fill="${t.arrow}"/></marker>`
    + `<marker id="u" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0 0L10 5L0 10z" fill="${t.up}"/></marker>`
    + '</defs>');
  out.push(`<rect width="${W}" height="${diagram.h}" fill="${t.bg}"/>`);

  for (const g of diagram.groups ?? []) {
    out.push(`<rect x="${g.x}" y="${g.y}" width="${g.w}" height="${g.h}" rx="16" fill="none" stroke="${t.frame}" stroke-width="1.5" stroke-dasharray="6 6"/>`);
    out.push(`<text x="${g.x + 16}" y="${g.y + 24}" font-size="13" style="fill:${t.muted}">${esc(g.title)}</text>`);
    if (g.note) out.push(`<text x="${g.x + 16}" y="${g.y + 42}" font-size="12" style="fill:${t.muted}">${esc(g.note)}</text>`);
  }

  for (const e of diagram.edges ?? []) {
    const color = e.tone === 'up' ? t.up : t.arrow;
    const d = e.pts.map(([x, y], i) => `${i ? 'L' : 'M'}${x.toFixed(1)} ${y.toFixed(1)}`).join('');
    const marker = e.noArrow ? '' : ` marker-end="url(#${e.tone === 'up' ? 'u' : 'a'})"`;
    out.push(`<path d="${d}" stroke="${color}" stroke-width="1.5" fill="none"${e.dashed ? ' stroke-dasharray="5 4"' : ''}${marker}/>`);
  }

  for (const b of diagram.boxes) {
    const s = k[b.kind];
    const lines = b.lines ?? [];
    out.push(`<g class="n"><rect x="${b.x}" y="${b.y}" width="${b.w}" height="${b.h}" rx="12" fill="${s.fill}" stroke="${s.stroke}" stroke-width="1.5"${s.dash ? ` stroke-dasharray="${s.dash}"` : ''}/>`);
    const block = 20 + 18 * lines.length;
    let y = b.y + (b.h - block) / 2 + 15;
    const cx = (b.x + b.w / 2).toFixed(1);
    out.push(`<text x="${cx}" y="${y.toFixed(1)}" text-anchor="middle" font-size="15" font-weight="600"${mono(b.title) ? ' class="m"' : ''} style="fill:${s.title}">${esc(bare(b.title))}</text>`);
    y += 21;
    for (const line of lines) {
      out.push(`<text x="${cx}" y="${y.toFixed(1)}" text-anchor="middle" font-size="${mono(line) ? 12 : 12.5}"${mono(line) ? ' class="m"' : ''} style="fill:${s.sub}">${esc(bare(line))}</text>`);
      y += 18;
    }
    out.push('</g>');
  }

  for (const e of diagram.edges ?? []) {
    if (!e.label) continue;
    const [x, y] = e.labelAt;
    const w = measure(e.label, 12.5) + 12;
    const color = e.tone === 'up' ? t.up : t.muted;
    out.push(`<rect x="${(x - w / 2).toFixed(1)}" y="${y - 13}" width="${w.toFixed(1)}" height="19" rx="4" fill="${t.bg}"/>`);
    out.push(`<text x="${x}" y="${y}" text-anchor="middle" font-size="12.5" style="fill:${color}">${esc(e.label)}</text>`);
  }

  for (const n of diagram.notes ?? []) {
    out.push(`<text x="${n.x}" y="${n.y}" text-anchor="${n.anchor ?? 'start'}" font-size="12.5" style="fill:${t.muted}">${esc(n.text)}</text>`);
  }
  out.push('</svg>');
  return `${out.join('\n')}\n`;
}

// ── The diagrams ────────────────────────────────────────────────────────────

function commands() {
  const caller = { x: 190, y: 20, w: 520, h: 60, kind: 'eng', title: '谁要跑命令', lines: ['Agent 的 bash 工具 · 插件起的子进程 · Node 里的 child_process'] };
  const sub = { x: 190, y: 120, w: 520, h: 60, kind: 'low', title: '`subprocess-ios`', lines: ['换掉 DSH 的 ctx.subprocess，按命令分给三种执行方式'] };
  const bash = { x: 40, y: 230, w: 260, h: 96, kind: 'low', title: 'just-bash 解释器', lines: ['`engine/runtime/shell-pool.mjs`', '一个脚本一个 Worker，不占引擎线程', 'node、git、device 回引擎线程跑'] };
  const worker = { x: 320, y: 230, w: 260, h: 96, kind: 'low', title: 'Worker 线程', lines: ['`engine/runtime/direct.mjs`', 'node · pnpm · .bin 脚本'] };
  const linked = { x: 600, y: 230, w: 260, h: 96, kind: 'low', title: '链进 App 的程序', lines: ['`native-programs.mjs`', 'python3 · pip · ffmpeg'] };
  const w6 = (820 - 5 * 12) / 6;
  const col = (i) => 40 + i * (w6 + 12);
  const y4 = 376;
  const builtin = { x: col(0), y: y4, w: w6, h: 72, kind: 'low', title: '内置命令', lines: ['ls grep jq curl…'] };
  const git = { x: col(1), y: y4, w: w6, h: 72, kind: 'low', title: 'git', lines: ['libgit2', '`native/git`'] };
  const open = { x: col(2), y: y4, w: w6, h: 72, kind: 'bridge', title: 'open', lines: ['xdg-open', '→ 本机桥'] };
  const shims = { x: col(3), y: y4, w: w6, h: 72, kind: 'low', title: '原生模块替身', lines: ['`engine/shims`'] };
  const py = { x: col(4), y: y4, w: w6, h: 72, kind: 'low', title: 'Python', lines: ['子解释器', '一个进程一个线程'] };
  const ff = { x: col(5), y: y4, w: w6, h: 72, kind: 'low', title: 'FFmpeg', lines: ['同一时间一个'] };
  const root = { x: 40, y: 490, w: 820, h: 60, kind: 'os', title: '共用一层路径视图 native/root', lines: ['/home/dsh · /tmp · /opt/dsh：看到的文件和引擎完全一样'] };
  return {
    h: 570,
    label: '一条命令怎么跑：subprocess-ios 把命令分给 just-bash（一个脚本一个 Worker）、Worker 线程和链进 App 的程序，全部共用 native/root 路径视图',
    boxes: [caller, sub, bash, worker, linked, builtin, git, open, shims, py, ff, root],
    edges: [
      edge(caller, sub),
      edge(sub, bash, { fromAt: 0.2, via: 205 }),
      edge(sub, worker, { fromAt: 0.5 }),
      edge(sub, linked, { fromAt: 0.8, via: 205 }),
      edge(bash, builtin, { fromAt: below(bash, builtin) }),
      edge(bash, git, { fromAt: below(bash, git) }),
      edge(bash, open, { fromAt: 0.92, via: 351 }),
      edge(worker, shims, { fromAt: below(worker, shims) }),
      edge(linked, py, { fromAt: below(linked, py) }),
      edge(linked, ff, { fromAt: below(linked, ff) }),
    ],
  };
}

function bridge() {
  const tools = { x: 40, y: 30, w: 240, h: 76, kind: 'eng', title: 'ios-native 插件登记的定义', lines: ['模型只看到常驻的 notify', '其余经下面的命令调用'] };
  const cmd = { x: 40, y: 128, w: 240, h: 76, kind: 'low', title: 'device · browser · open', lines: ['just-bash 里的命令', '还有 desk-pet · end-call'] };
  const third = { x: 40, y: 226, w: 240, h: 60, kind: 'ext', title: '第三方插件', lines: ['够得到，但不承诺'] };
  const addon = { x: 340, y: 96, w: 230, h: 120, kind: 'bridge', title: '原生 addon', lines: ['`native/ios-native`', '权限 · 写策略 · 使用记录', '检查全在这里，JS 不做决定'] };
  const page = { x: 340, y: 270, w: 230, h: 76, kind: 'app', title: '「本机能力」页 · 聊天卡片', lines: ['开关 · 使用记录', '拒绝时的开启卡 · 结果卡'] };
  const fw = { x: 630, y: 30, w: 230, h: 76, kind: 'os', title: 'iOS 系统框架', lines: ['EventKit · HealthKit · Photos', 'Vision · CoreLocation …'] };
  const app = { x: 630, y: 150, w: 230, h: 118, kind: 'app', title: 'App（Swift）', lines: ['要界面或 Swift 框架的交给它', '浏览器 BrowserAgent', '写操作确认 NativeBridge', '闹钟 · 天气 · 通话 · 桌宠'] };
  return {
    h: 380,
    label: '本机桥：device、browser、desk-pet、open 等命令和常驻的 notify 工具都经过原生 addon，addon 管权限和记录，再调 iOS 系统框架，要界面的交给 App；命令的结果和拒绝由插件经会话事件交给 App，画成聊天卡片',
    boxes: [tools, cmd, third, addon, page, fw, app],
    edges: [
      edge(tools, addon, { from: 'r', to: 'l', toAt: 0.2, via: 310 }),
      edge(cmd, addon, { from: 'r', to: 'l', toAt: 0.5, via: 310 }),
      edge(third, addon, { from: 'r', to: 'l', toAt: 0.8, via: 310, dashed: true }),
      edge(page, addon, { from: 't', to: 'b', label: '读写开关和记录 · 请求授权', labelAt: [455, 248] }),
      edge(tools, page, { from: 'l', to: 'l', points: [[20, 68], [20, 330]], toAt: 60 / 76, tone: 'up', dashed: true, label: '会话事件', labelAt: [180, 322] }),
      edge(addon, fw, { from: 'r', to: 'l', fromAt: 0.25, via: 600 }),
      edge(addon, app, { from: 'r', to: 'l', fromAt: 0.75, via: 600, tone: 'up', dashed: true }),
    ],
  };
}

function engine() {
  const swift = { x: 40, y: 50, w: 240, h: 76, kind: 'app', title: 'NodeEngine.swift', lines: ['App 启动 Node', '一个进程只能启动一次'] };
  const main = { x: 330, y: 50, w: 240, h: 76, kind: 'eng', title: 'engine/main.mjs', lines: ['Node 主线程，布置目录', '地址和令牌写进 .ios/web-url'] };
  const boot = { x: 620, y: 50, w: 240, h: 76, kind: 'eng', title: 'engine/boot.mjs', lines: ['跑在 Worker 里，重启就换一个', '装上 iOS 适配，启动 dsh web'] };
  const dsh = { x: 40, y: 180, w: 820, h: 60, kind: 'eng', title: 'DSH 引擎', lines: ['官方 web profile，再叠上 engine/ios.patch.yml（只关掉或替换个别条目）'] };
  const w5 = (820 - 4 * 12) / 5;
  const col = (i) => 40 + i * (w5 + 12);
  const y = 300;
  const h = 112;
  const official = { x: col(0), y, w: w5, h, kind: 'eng', title: '官方插件', lines: ['随 DSH 发布', '个别在补丁里关掉'] };
  const ours = { x: col(1), y, w: w5, h, kind: 'eng', title: '我们的 iOS 插件', lines: ['`engine/plugins`', 'ios-host · ios-native', 'ios-call · ios-speech', '学习 · 知识库 · 批改', '工作上下文编辑（实验）'] };
  const builtin = { x: col(2), y, w: w5, h, kind: 'eng', title: '内置第三方插件', lines: ['DS Bot · 生图', '版本锁在 pins.json'] };
  const market = { x: col(3), y, w: w5, h, kind: 'eng', title: '用户装的插件', lines: ['来自插件市场', '装进 profile'] };
  const skills = { x: col(4), y, w: w5, h, kind: 'eng', title: '内置 skill', lines: ['`engine/skills`', 'ios-environment', 'mini-apps'] };
  return {
    h: 430,
    label: '中层：App 启动 Node，main.mjs 在 Worker 里跑 boot.mjs，启动 DSH 引擎；插件来自官方、我们的 iOS 插件、内置第三方和插件市场',
    boxes: [swift, main, boot, dsh, official, ours, builtin, market, skills],
    edges: [
      edge(swift, main, { from: 'r', to: 'l', fromAt: 0.35, toAt: 0.35 }),
      edge(main, swift, { from: 'l', to: 'r', fromAt: 0.7, toAt: 0.7, dashed: true }),
      edge(main, boot, { from: 'r', to: 'l' }),
      edge(boot, dsh, { toAt: (740 - 40) / 820 }),
      ...[official, ours, builtin, market, skills].map((b) => edge(dsh, b, { fromAt: (b.x + b.w / 2 - 40) / 820 })),
    ],
  };
}

function appLayer() {
  const w4 = (788 - 3 * 12) / 4;
  const col = (i) => 56 + i * (w4 + 12);
  const sysY = 64;
  const widgets = { x: col(0), y: sysY, w: w4, h: 60, kind: 'low', title: '小组件 · 灵动岛', lines: ['`app/LiveActivity`'] };
  const share = { x: col(1), y: sysY, w: w4, h: 60, kind: 'low', title: '分享扩展', lines: ['`app/ShareExtension`'] };
  const siri = { x: col(2), y: sysY, w: w4, h: 60, kind: 'low', title: '快捷指令 · Siri', lines: ['不用打开 App'] };
  const watch = { x: col(3), y: sysY, w: w4, h: 60, kind: 'low', title: '手表 App', lines: ['`app/Watch`'] };
  const state = { x: 56, y: 228, w: 788, h: 56, kind: 'app', title: '把状态交给系统扩展', lines: ['App Group 里的快照和列表（会话 · Bot · Mini Apps · 分享目标）· WatchConnectivity'] };
  const rowY = 304;
  const views = { x: col(0), y: rowY, w: w4, h: 60, kind: 'app', title: 'SwiftUI 界面', lines: ['会话 · 探索 · 本地桌宠'] };
  const models = { x: col(1), y: rowY, w: w4, h: 60, kind: 'app', title: '状态模型', lines: ['SessionModel · BotModel…'] };
  const client = { x: col(2), y: rowY, w: w4, h: 60, kind: 'app', title: 'EngineClient', lines: ['HTTP + 一条 WebSocket'] };
  const web = { x: col(3), y: rowY, w: w4, h: 60, kind: 'app', title: '网页版（备用入口）', lines: ['WKWebView'] };
  const engY = 468;
  const api = { x: col(0), y: engY, w: w4, h: 64, kind: 'eng', title: 'DSH Web 接口', lines: ['`/api/<方法>`', '`/api/remote.mux`'] };
  const bot = { x: col(1), y: engY, w: w4, h: 64, kind: 'eng', title: 'DS Bot', lines: ['`/api/bot`'] };
  const ios = { x: col(2), y: engY, w: w4, h: 64, kind: 'eng', title: '原生功能的插件接口', lines: ['/api/ios-call 等', '心情 · 语气／性格 · 梗百科'] };
  const webui = { x: col(3), y: engY, w: w4, h: 64, kind: 'eng', title: '官方网页界面', lines: ['引擎自己提供'] };
  return {
    h: 570,
    label: '上层：SwiftUI 界面经 EngineClient 调引擎、DS Bot 和原生插件设置接口；状态经 App Group 和 WatchConnectivity 交给小组件、分享扩展、Siri 和手表',
    groups: [
      { x: 40, y: 20, w: 820, h: 124, title: '系统里的扩展（各自是独立进程，不跑引擎）' },
      { x: 40, y: 184, w: 820, h: 200, title: '上层 · App' },
      { x: 40, y: 424, w: 820, h: 128, title: '中层 · 引擎' },
    ],
    boxes: [widgets, share, siri, watch, state, views, models, client, web, api, bot, ios, webui],
    edges: [
      edge(views, models, { from: 'r', to: 'l' }),
      edge(models, client, { from: 'r', to: 'l' }),
      edge(models, state, { to: 'b', toAt: (models.x + models.w / 2 - state.x) / state.w }),
      ...[widgets, share, siri, watch].map((b) => edge(state, b, { from: 't', to: 'b', fromAt: (b.x + b.w / 2 - 56) / 788 })),
      edge(client, api, { fromAt: 0.1, via: 410 }),
      edge(client, bot, { fromAt: 0.3, via: 430 }),
      edge(client, ios, { fromAt: 0.5 }),
      edge(web, webui),
    ],
  };
}

function miniApps() {
  const agent = { x: 40, y: 40, w: 170, h: 76, kind: 'eng', title: 'Agent', lines: ['照 mini-apps skill', '写文件'] };
  const dev = { x: 250, y: 40, w: 180, h: 76, kind: 'data', title: '开发版', lines: ['`~/apps/<id>/`', 'app.json · App.jsx'] };
  const pub = { x: 470, y: 40, w: 180, h: 76, kind: 'app', title: 'MiniAppPublisher', lines: ['一轮结束、读列表、', '第一次打开时发布'] };
  const build = { x: 690, y: 40, w: 170, h: 76, kind: 'data', title: '发布版 .build', lines: ['编译好的完整快照'] };
  const preview = { x: 250, y: 180, w: 180, h: 76, kind: 'app', title: '开发版预览', lines: ['`fishapp://<id>/`', 'Sucrase 现编译'] };
  const server = { x: 690, y: 180, w: 170, h: 76, kind: 'app', title: 'MiniAppServer', lines: ['`fishapp://<id>/`', '只给本应用的文件'] };
  const browser = { x: 250, y: 320, w: 180, h: 64, kind: 'app', title: 'Agent 的浏览器', lines: ['截图自查'] };
  const entries = { x: 470, y: 320, w: 180, h: 64, kind: 'app', title: '入口', lines: ['探索页 · 聊天卡片 · 小组件'] };
  const screen = { x: 690, y: 320, w: 170, h: 64, kind: 'app', title: '全屏页面', lines: ['独立存储 · 拦本机地址'] };
  const grant = { x: 650, y: 435, w: 210, h: 76, kind: 'app', title: '原生 Agent 授权', lines: ['仅当前发布页 · 查会话归属', '离开页面即撤销'] };
  const session = { x: 375, y: 435, w: 210, h: 76, kind: 'eng', title: '该应用自己的会话', lines: ['只返回匹配这次请求的回复'] };
  return {
    h: 565,
    label: 'Mini Apps：Agent 写开发版，App 发布成快照，由 MiniAppServer 提供给全屏页面；Agent 的浏览器看的是现编译的开发版',
    boxes: [agent, dev, pub, build, preview, server, browser, entries, screen, grant, session],
    edges: [
      edge(agent, dev, { from: 'r', to: 'l' }),
      edge(dev, pub, { from: 'r', to: 'l' }),
      edge(pub, build, { from: 'r', to: 'l' }),
      edge(build, server),
      edge(server, screen),
      edge(entries, screen, { from: 'r', to: 'l' }),
      edge(dev, preview),
      edge(preview, browser),
      edge(browser, agent, { from: 'l', to: 'b', dashed: true, label: '看完再改', labelAt: [125, 300] }),
      edge(screen, grant, { dashed: true }),
      edge(grant, session, { from: 'l', to: 'r' }),
    ],
    notes: [{ x: 450, y: 545, anchor: 'middle', text: '打开 Mini App 不需要引擎；调用 Agent 需要用户授权和引擎连接' }],
  };
}

function voice() {
  const mic = { x: 40, y: 92, w: 110, h: 60, kind: 'app', title: '麦克风' };
  const aec = { x: 180, y: 92, w: 160, h: 60, kind: 'app', title: '回声消除 AEC3', lines: ['`native/aec3`'] };
  const asr = { x: 386, y: 92, w: 168, h: 60, kind: 'ext', title: '流式识别 2.0' };
  const send = { x: 640, y: 92, w: 220, h: 60, kind: 'app', title: '像输入框一样发消息', lines: ['SessionModel'] };
  const engine = { x: 640, y: 252, w: 220, h: 60, kind: 'eng', title: '引擎跑一轮' };
  const tts = { x: 386, y: 252, w: 168, h: 60, kind: 'ext', title: '流式合成', lines: ['按音色选 2.0 或 3.0'] };
  const speaker = { x: 180, y: 252, w: 160, h: 60, kind: 'app', title: 'CallSpeaker 播放' };
  const vm = { x: 330, y: 400, w: 280, h: 60, kind: 'eng', title: 'ios-voice-message 插件', lines: ['语音消息：App 画成气泡，点了才合成'] };
  const call = { x: 640, y: 400, w: 220, h: 60, kind: 'eng', title: 'ios-call 插件', lines: ['告诉模型这是通话'] };
  return {
    h: 480,
    label: '语音：麦克风经回声消除送流式识别，一句说完发给引擎，回答的文字流送流式合成再播放；识别和合成由用户选自己的火山 Key 直连或 Fish Pocket 中转',
    groups: [{ x: 370, y: 20, w: 200, h: 340, title: '语音服务（二选一）', note: '火山直连或 Fish Pocket 中转' }],
    boxes: [mic, aec, asr, send, engine, tts, speaker, vm, call],
    edges: [
      edge(mic, aec, { from: 'r', to: 'l' }),
      edge(aec, asr, { from: 'r', to: 'l' }),
      edge(asr, send, { from: 'r', to: 'l', label: '一句说完', labelAt: [607, 126] }),
      edge(send, engine),
      edge(engine, tts, { from: 'l', to: 'r', label: '文字流', labelAt: [607, 286] }),
      edge(tts, speaker, { from: 'l', to: 'r' }),
      edge(speaker, aec, { from: 't', to: 'b', dashed: true, label: '回声参照', labelAt: [260, 206] }),
      edge(vm, tts, { from: 't', to: 'b', dashed: true }),
      edge(call, engine, { from: 't', to: 'b', dashed: true }),
    ],
  };
}

function external() {
  const aa = { x: 40, y: 64, w: 230, h: 64, kind: 'ext', title: 'Agents Anywhere 服务器', lines: ['远程控制：管电脑上的 Agent'] };
  const volc = { x: 40, y: 148, w: 230, h: 64, kind: 'ext', title: '火山引擎', lines: ['语音（用自己的 Key 时）'] };
  const fp = { x: 40, y: 264, w: 230, h: 82, kind: 'ext', title: 'Fish Pocket 服务（可选）', lines: ['App：登录 · 购买 · 语音中转', '引擎：模型线路 · 生图'] };
  const app = { x: 340, y: 64, w: 220, h: 160, kind: 'app', title: 'App' };
  const engine = { x: 340, y: 256, w: 220, h: 180, kind: 'eng', title: '引擎' };
  const models = { x: 630, y: 256, w: 230, h: 56, kind: 'ext', title: '模型服务商', lines: ['DeepSeek 账号 · 自己的 API Key'] };
  const mcp = { x: 630, y: 318, w: 230, h: 56, kind: 'ext', title: '连接器', lines: ['GitHub · Notion 等（MCP）'] };
  const ictrl = { x: 630, y: 380, w: 230, h: 56, kind: 'ext', title: 'iCTRL', lines: ['另一个 App · 127.0.0.1:8200'] };
  const level = (from, to) => (to.y + to.h / 2 - from.y) / from.h;
  return {
    h: 470,
    label: '对外连接：App 连 Agents Anywhere、火山引擎和 Fish Pocket 服务；引擎连模型服务商、Fish Pocket 服务、连接器和本机的 iCTRL',
    groups: [{ x: 310, y: 20, w: 280, h: 432, title: '手机上的 Fish Pocket' }],
    boxes: [aa, volc, fp, app, engine, models, mcp, ictrl],
    edges: [
      edge(app, aa, { from: 'l', to: 'r', fromAt: level(app, aa) }),
      edge(app, volc, { from: 'l', to: 'r', fromAt: level(app, volc) }),
      edge(app, fp, { from: 'l', to: 'r', fromAt: 0.94, toAt: 0.2, via: 300 }),
      edge(engine, fp, { from: 'l', to: 'r', fromAt: level(engine, fp), toAt: 0.5 }),
      edge(engine, models, { from: 'r', to: 'l', fromAt: level(engine, models) }),
      edge(engine, mcp, { from: 'r', to: 'l', fromAt: level(engine, mcp) }),
      edge(engine, ictrl, { from: 'r', to: 'l', fromAt: level(engine, ictrl) }),
    ],
    notes: [{ x: 450, y: 245, anchor: 'middle', text: '本机会话和文件留在设备上' }],
  };
}

export const DIAGRAMS = { commands, bridge, engine, app: appLayer, 'mini-apps': miniApps, voice, external };

/** Write every diagram into `dir`; returns the paths. */
export function writeDetails(dir) {
  return Object.entries(DIAGRAMS).map(([name, make]) => {
    const file = join(dir, `${name}.svg`);
    writeFileSync(file, render(make()));
    return file;
  });
}
