// Draws the architecture overview (docs/architecture.md, README) as four SVGs:
// Chinese and English, light and dark. Edit the words or the layout here, then
//
//   node docs/assets/architecture.mjs
//
// and commit the SVGs it writes next to this file. The detailed diagrams in
// docs/architecture.md are Mermaid and need no build step.
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const WORDS = {
  zh: {
    label: 'Fish Pocket 分层架构：上层是 SwiftUI 写的 App，通过本地 HTTP 连中层的 DSH 引擎和插件；底层是 iOS 兼容层，内嵌运行时自己跑完命令，本机桥把调用转给 iOS 系统框架，要界面的再回到 App',
    frame: 'iPhone / iPad 上的 Fish Pocket · 同一个 App 进程',
    top: '上层 · Fish Pocket App（SwiftUI）',
    topBoxes: [
      ['原生界面', '会话 · Bot · 群聊 · 插件 · 设置'],
      ['App 自己的功能', 'Mini Apps · 浏览器 · 语音 · 远程控制'],
      ['系统集成', '小组件 · 灵动岛 · 手表 · Siri · 分享'],
    ],
    down1: '本地 HTTP · DSH Web 协议',
    middle: '中层 · DSH 引擎和插件（Node 24）',
    middleBoxes: [
      ['DSH 本体', '官方原样，不改源码'],
      ['内置插件', 'DS Bot · 生图'],
      ['我们的 iOS 插件', 'ios-* · fish-pocket'],
      ['用户装的插件', '来自插件市场'],
    ],
    down2: '命令 · 工具调用',
    bottom: '底层 · iOS 兼容层',
    runtimes: '内嵌运行时 · 在 App 里自己跑完',
    runtimeChips: ['bash', 'node · pnpm', 'python · pip', 'git', 'ffmpeg'],
    bridge: '本机桥 · 转给系统或 App',
    bridgeChips: [['本机能力', false], ['browser', true], ['open', true]],
    up: '要界面的回到 App',
    os: 'iOS 系统框架 · 不能起子进程，不能运行下载的二进制',
  },
  en: {
    label: 'Fish Pocket layers: the SwiftUI app on top talks to the DSH engine and its plugins in the middle over local HTTP; at the bottom the iOS compatibility layer runs commands in embedded runtimes, and its native bridge hands calls to iOS frameworks, or back to the app when they need its interface',
    frame: 'Fish Pocket on iPhone / iPad · one app process',
    top: 'Top · the Fish Pocket app (SwiftUI)',
    topBoxes: [
      ['Native interface', 'Sessions · Bots · Plugins'],
      ['The app’s own features', 'Mini Apps · Browser · Voice'],
      ['System integration', 'Widgets · Watch · Siri'],
    ],
    down1: 'Local HTTP · DSH web protocol',
    middle: 'Middle · DSH engine and plugins (Node 24)',
    middleBoxes: [
      ['DSH itself', 'upstream, unmodified'],
      ['Built-in plugins', 'DS Bot · Image gen'],
      ['Our iOS plugins', 'ios-* · fish-pocket'],
      ['User-installed', 'from the market'],
    ],
    down2: 'commands · tool calls',
    bottom: 'Bottom · iOS compatibility layer',
    runtimes: 'Embedded runtimes · run inside the app',
    runtimeChips: ['bash', 'node · pnpm', 'python · pip', 'git', 'ffmpeg'],
    bridge: 'Native bridge · to iOS / the app',
    bridgeChips: [['device tools', false], ['browser', true], ['open', true]],
    up: 'UI parts call back into the app',
    os: 'iOS frameworks · no child processes, no downloaded binaries',
  },
};

const THEMES = {
  light: {
    text: '#1f2328', muted: '#59636e', frame: '#afb8c1', arrow: '#59636e',
    topFill: '#0969da', topBox: '#ffffff', topBoxOpacity: 0.16, topText: '#ffffff', topMuted: '#ddf4ff',
    midFill: '#ddf4ff', midStroke: '#54aeff', midBox: '#ffffff',
    lowFill: '#f6f8fa', lowStroke: '#d1d9e0', lowBox: '#ffffff', chip: '#eaeef2',
    bridgeFill: '#fff8c5', bridgeStroke: '#d4a72c', bridgeChip: '#ffffff', up: '#9a6700',
    osFill: '#eaeef2',
  },
  dark: {
    text: '#f0f6fc', muted: '#9198a1', frame: '#656c76', arrow: '#9198a1',
    topFill: '#1f6feb', topBox: '#ffffff', topBoxOpacity: 0.14, topText: '#ffffff', topMuted: '#cae8ff',
    midFill: '#0c2d6b', midStroke: '#388bfd', midBox: '#0d1117',
    lowFill: '#151b23', lowStroke: '#3d444d', lowBox: '#0d1117', chip: '#212830',
    bridgeFill: '#272115', bridgeStroke: '#9e6a03', bridgeChip: '#3a2f12', up: '#d29922',
    osFill: '#212830',
  },
};

const W = 900;
const H = 672;
const L = 40; // left edge of the layer bands
const R = 820; // right edge; the column beyond holds the arrow back up
const PAD = 16;
const GAP = 12;

const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const rect = (x, y, w, h, attrs) => `<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="12" ${attrs}/>`;
const text = (x, y, s, attrs = '') => `<text x="${x}" y="${y}" ${attrs}>${esc(s)}</text>`;

/** Lay `count` boxes side by side inside a band. */
function columns(count, x = L + PAD, width = R - L - 2 * PAD) {
  const w = (width - GAP * (count - 1)) / count;
  return Array.from({ length: count }, (_, i) => ({ x: x + i * (w + GAP), w }));
}

/** Chips in a row, widths from a rough text measure, centred in [x, x + width]. */
function chips(items, x, width, y, fill, stroke, color, t) {
  const measure = (s, mono) => [...s].reduce((n, c) => n + (c.charCodeAt(0) > 0x2e80 ? 13 : mono ? 8 : 7.1), 0) + 22;
  const widths = items.map(([s, mono]) => measure(s, mono));
  const total = widths.reduce((a, b) => a + b, 0) + 8 * (items.length - 1);
  let cx = x + (width - total) / 2;
  return items.map(([s, mono], i) => {
    const out = `<rect x="${cx.toFixed(1)}" y="${y}" width="${widths[i].toFixed(1)}" height="30" rx="15" fill="${fill}"${stroke ? ` stroke="${stroke}"` : ''}/>`
      + text((cx + widths[i] / 2).toFixed(1), y + 20, s, `text-anchor="middle" font-size="13"${mono ? ' class="m"' : ''} style="fill:${color}"`);
    cx += widths[i] + 8;
    return out;
  }).join('\n');
}

function draw(lang, theme) {
  const w = WORDS[lang];
  const t = THEMES[theme];
  const out = [];
  out.push(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${W} ${H}" role="img" aria-label="${esc(w.label)}">`);
  out.push(`<style>text{font-family:-apple-system,BlinkMacSystemFont,'PingFang SC','Noto Sans CJK SC','Microsoft YaHei','Segoe UI',Helvetica,Arial,sans-serif;fill:${t.text}}.m{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}</style>`);
  out.push(`<defs><marker id="a" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0 0L10 5L0 10z" fill="${t.arrow}"/></marker>`
    + `<marker id="u" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0 0L10 5L0 10z" fill="${t.up}"/></marker></defs>`);
  out.push(`<rect x="10" y="10" width="${W - 20}" height="${H - 20}" rx="18" fill="none" stroke="${t.frame}" stroke-width="1.5" stroke-dasharray="6 6"/>`);
  out.push(text(L, 40, w.frame, `font-size="14" style="fill:${t.muted}"`));

  // Top: the app.
  const topY = 56;
  const topH = 132;
  out.push(rect(L, topY, R - L, topH, `fill="${t.topFill}"`));
  out.push(text(L + PAD, topY + 28, w.top, `font-size="16" font-weight="600" style="fill:${t.topText}"`));
  for (const [i, { x, w: bw }] of columns(3).entries()) {
    const [title, sub] = w.topBoxes[i];
    out.push(rect(x.toFixed(1), topY + 44, bw.toFixed(1), 72, `fill="${t.topBox}" fill-opacity="${t.topBoxOpacity}"`));
    out.push(text((x + bw / 2).toFixed(1), topY + 74, title, `text-anchor="middle" font-size="16" font-weight="600" style="fill:${t.topText}"`));
    out.push(text((x + bw / 2).toFixed(1), topY + 98, sub, `text-anchor="middle" font-size="13" style="fill:${t.topMuted}"`));
  }

  // Top → middle.
  const midY = topY + topH + 44;
  const cx = (L + R) / 2;
  out.push(`<path d="M${cx} ${topY + topH + 2}V${midY - 4}" stroke="${t.arrow}" stroke-width="1.5" marker-end="url(#a)"/>`);
  out.push(text(cx + 14, topY + topH + 27, w.down1, `font-size="14" style="fill:${t.muted}"`));

  // Middle: DSH and plugins.
  const midH = 132;
  out.push(rect(L, midY, R - L, midH, `fill="${t.midFill}" stroke="${t.midStroke}" stroke-width="1.5"`));
  out.push(text(L + PAD, midY + 28, w.middle, `font-size="16" font-weight="600"`));
  for (const [i, { x, w: bw }] of columns(4).entries()) {
    const [title, sub] = w.middleBoxes[i];
    out.push(rect(x.toFixed(1), midY + 44, bw.toFixed(1), 72, `fill="${t.midBox}" stroke="${t.midStroke}" stroke-width="1"`));
    out.push(text((x + bw / 2).toFixed(1), midY + 74, title, `text-anchor="middle" font-size="15" font-weight="600"`));
    out.push(text((x + bw / 2).toFixed(1), midY + 98, sub, `text-anchor="middle" font-size="13" style="fill:${t.muted}"`));
  }

  // Middle → bottom, forking to both groups.
  const lowY = midY + midH + 64;
  const [run, bridge] = [
    { x: L + PAD, w: (R - L - 2 * PAD - GAP) * 0.62 },
    { x: 0, w: 0 },
  ];
  bridge.x = run.x + run.w + GAP;
  bridge.w = R - PAD - bridge.x;
  const forkY = midY + midH + 36;
  const runCx = run.x + run.w / 2;
  const bridgeCx = bridge.x + bridge.w / 2;
  out.push(`<path d="M${cx} ${midY + midH + 2}V${forkY}M${runCx} ${forkY}H${bridgeCx}" stroke="${t.arrow}" stroke-width="1.5" fill="none"/>`);
  out.push(`<path d="M${runCx} ${forkY}V${lowY - 4}" stroke="${t.arrow}" stroke-width="1.5" marker-end="url(#a)"/>`);
  out.push(`<path d="M${bridgeCx} ${forkY}V${lowY - 4}" stroke="${t.arrow}" stroke-width="1.5" marker-end="url(#a)"/>`);
  out.push(text(cx + 14, midY + midH + 24, w.down2, `font-size="14" style="fill:${t.muted}"`));

  // Bottom: the compatibility layer.
  const lowH = 168;
  out.push(rect(L, lowY, R - L, lowH, `fill="${t.lowFill}" stroke="${t.lowStroke}" stroke-width="1.5"`));
  out.push(text(L + PAD, lowY + 28, w.bottom, `font-size="16" font-weight="600"`));
  const boxY = lowY + 44;
  const boxH = 108;
  out.push(rect(run.x, boxY, run.w.toFixed(1), boxH, `fill="${t.lowBox}" stroke="${t.lowStroke}" stroke-width="1"`));
  out.push(text((run.x + run.w / 2).toFixed(1), boxY + 30, w.runtimes, `text-anchor="middle" font-size="15" font-weight="600"`));
  out.push(chips(w.runtimeChips.map((s) => [s, true]), run.x, run.w, boxY + 54, t.chip, null, t.text, t));
  out.push(rect(bridge.x.toFixed(1), boxY, bridge.w.toFixed(1), boxH, `fill="${t.bridgeFill}" stroke="${t.bridgeStroke}" stroke-width="1.5"`));
  out.push(text(bridgeCx.toFixed(1), boxY + 30, w.bridge, `text-anchor="middle" font-size="15" font-weight="600"`));
  out.push(chips(w.bridgeChips, bridge.x, bridge.w, boxY + 54, t.bridgeChip, t.bridgeStroke, t.text, t));

  // The native bridge calling back up into the app.
  const upX = R + 34;
  const upFrom = boxY + boxH / 2;
  const upTo = topY + topH / 2;
  out.push(`<path d="M${(bridge.x + bridge.w).toFixed(1)} ${upFrom}H${upX}V${upTo}H${R + 4}" stroke="${t.up}" stroke-width="1.5" stroke-dasharray="5 4" fill="none" marker-end="url(#u)"/>`);
  const labelY = (upFrom + upTo) / 2;
  out.push(text(upX + 16, labelY, w.up, `transform="rotate(90 ${upX + 16} ${labelY})" text-anchor="middle" font-size="13" style="fill:${t.up}"`));

  // iOS underneath.
  const osY = lowY + lowH + 16;
  out.push(rect(L, osY, R - L, 40, `fill="${t.osFill}"`));
  out.push(text(cx, osY + 26, w.os, `text-anchor="middle" font-size="14" style="fill:${t.muted}"`));
  out.push('</svg>');
  return `${out.join('\n')}\n`;
}

const here = dirname(fileURLToPath(import.meta.url));
for (const lang of Object.keys(WORDS)) {
  for (const theme of Object.keys(THEMES)) {
    const file = join(here, `architecture-${lang}${theme === 'dark' ? '-dark' : ''}.svg`);
    writeFileSync(file, draw(lang, theme));
    console.log(file);
  }
}
