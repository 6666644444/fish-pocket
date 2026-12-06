// Three-tier PDF text extraction for Deep Research and scanned-PDF KB imports:
// 1. iOS native `vision.pdf` (Apple PDFKit + automatic VisionKit zh/en OCR on scanned pages)
// 2. Pure-JS `unpdf` (bundled pdfjs-dist serverless build; zero native deps, works in NodeMobile & CI)
// 3. Optional `python3` + `pypdf` fallback when present on desktop/server environments.
import { execFile } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import { capabilities, invoke } from '../ios-native/binding.mjs';

const execFileAsync = promisify(execFile);

export const MAX_PDF_BYTES = 20 * 1024 * 1024;
export const DEFAULT_PDF_VIEW_CHARS = 24_000;
export const DEFAULT_PDF_PAGES = 200;

/** Heuristic check for PDF URLs (ignoring query/hash). */
export function isPdfUrl(url) {
  try {
    const parsed = new URL(String(url ?? ''));
    return /\.pdf$/i.test(parsed.pathname);
  } catch {
    return /\.pdf(?:[?#]|$)/i.test(String(url ?? ''));
  }
}

/** Check whether a buffer begins with the `%PDF-` magic header. */
export function isPdfBytes(buf) {
  if (!buf || buf.length < 5) return false;
  // Allow a few leading whitespace/BOM bytes before %PDF-
  const limit = Math.min(buf.length - 5, 1024);
  for (let i = 0; i <= limit; i += 1) {
    if (buf[i] === 0x25 && buf[i + 1] === 0x50 && buf[i + 2] === 0x44 && buf[i + 3] === 0x46 && buf[i + 4] === 0x2d) {
      return true;
    }
  }
  return false;
}

function cleanPageText(raw) {
  return String(raw ?? '')
    .replace(/\r\n?/g, '\n')
    .replace(/[ \t]+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

function formatPages(pages) {
  return pages
    .filter((p) => p.text)
    .map((p) => `[第 ${p.page} 页]\n${p.text}`)
    .join('\n\n');
}

/** Tier 1: iOS native PDFKit + VisionKit OCR via `ios-native` (`vision.pdf`). */
async function extractWithIosNative(buffer, { ocr = true, maxPages, startPage, endPage, maxOcrPages = 40, caps = capabilities, call = invoke } = {}) {
  const ops = caps?.()?.vision;
  if (!Array.isArray(ops) || !ops.includes('pdf')) return null;
  const tmpFile = path.join(os.tmpdir(), `dsh-pdf-${crypto.randomBytes(8).toString('hex')}.pdf`);
  try {
    await fs.writeFile(tmpFile, buffer);
    const res = await call('vision', 'pdf', { path: tmpFile, ocr, maxPages, startPage, endPage, maxOcrPages }, 'learning');
    if (!res || !Array.isArray(res.pages)) return null;
    const pages = res.pages.map((p) => ({
      page: Number(p.page) || 1,
      text: cleanPageText(p.text),
      ocr: Boolean(p.ocr),
    }));
    return {
      backend: 'ios-pdfkit',
      title: String(res.title ?? '').trim(),
      pageCount: Number(res.pageCount) || pages.length,
      ocrPages: Number(res.ocrPages) || 0,
      pages,
    };
  } finally {
    await fs.unlink(tmpFile).catch(() => {});
  }
}

/** Tier 2: Pure-JS `unpdf` (zero native dependencies, works offline everywhere). */
async function extractWithUnpdf(buffer, { startPage, endPage, signal }) {
  const { getDocumentProxy } = await import('unpdf');
  const bytes = buffer instanceof Uint8Array
    ? new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength)
    : new Uint8Array(buffer);
  const proxy = await getDocumentProxy(bytes);
  try {
    let title = '';
    try {
      const meta = await proxy.getMetadata();
      title = String(meta?.info?.Title ?? '').trim();
    } catch { /* metadata optional */ }
    const pageCount = proxy.numPages;
    const pages = [];
    // unpdf's convenience extractor reads every page before returning. Apply the
    // work limit before requesting each PDF.js page, using the same text assembly.
    for (let page = startPage; page <= Math.min(endPage, pageCount); page += 1) {
      signal?.throwIfAborted();
      const content = await (await proxy.getPage(page)).getTextContent();
      const text = content.items.filter((item) => item.str != null)
        .map((item) => item.str + (item.hasEOL ? '\n' : '')).join('');
      pages.push({ page, text: cleanPageText(text), ocr: false });
    }
    return { backend: 'unpdf', title, pageCount, ocrPages: 0, pages };
  } finally {
    try { await proxy.destroy?.(); } catch { /* ignore */ }
  }
}

/** Tier 3: Optional `python3` + `pypdf` fallback when available on host. */
async function extractWithPypdf(buffer, { signal, startPage, endPage }) {
  const tmpFile = path.join(os.tmpdir(), `dsh-pypdf-${crypto.randomBytes(8).toString('hex')}.pdf`);
  const script = [
    'import json, sys',
    'from pypdf import PdfReader',
    'r = PdfReader(sys.argv[1])',
    'first, end = int(sys.argv[2]), int(sys.argv[3])',
    'pages = []',
    'for idx in range(first, min(end, len(r.pages)) + 1):',
    '    p = r.pages[idx - 1]',
    '    pages.append({"page": idx, "text": (p.extract_text() or "").strip()})',
    'title = ""',
    'try:',
    '    title = str((r.metadata or {}).get("/Title") or "").strip()',
    'except Exception:',
    '    pass',
    'print(json.dumps({"pageCount": len(r.pages), "title": title, "pages": pages}, ensure_ascii=False))',
  ].join('\n');
  try {
    await fs.writeFile(tmpFile, buffer);
    const { stdout } = await execFileAsync('python3', ['-c', script, tmpFile, String(startPage), String(endPage)], {
      timeout: 20_000,
      maxBuffer: 8 * 1024 * 1024,
      signal,
    });
    const parsed = JSON.parse(stdout);
    const pages = (Array.isArray(parsed?.pages) ? parsed.pages : []).map((p) => ({
      page: Number(p.page) || 1,
      text: cleanPageText(p.text),
      ocr: false,
    }));
    return {
      backend: 'pypdf',
      title: String(parsed?.title ?? '').trim(),
      pageCount: Number(parsed?.pageCount) || pages.length,
      ocrPages: 0,
      pages,
    };
  } finally {
    await fs.unlink(tmpFile).catch(() => {});
  }
}

/**
 * Extract page-by-page text from a PDF buffer using the best available backend.
 * Always falls back cleanly across tiers without requiring external installs.
 */
export async function extractPdfBuffer(buffer, options = {}) {
  const { signal } = options;
  signal?.throwIfAborted();
  const buf = Buffer.isBuffer(buffer) ? buffer : Buffer.from(buffer);
  if (!buf.length) throw new Error('PDF is empty');
  if (buf.length > MAX_PDF_BYTES) throw new Error(`PDF exceeds ${Math.round(MAX_PDF_BYTES / (1024 * 1024))} MB limit`);
  if (!isPdfBytes(buf)) throw new Error('response does not look like a PDF document');

  const maxPages = Number.isSafeInteger(options.maxPages) ? Math.min(500, Math.max(1, options.maxPages)) : DEFAULT_PDF_PAGES;
  const range = parsePageRange(options.pageRange, Number.MAX_SAFE_INTEGER);
  const startPage = range?.[0] ?? 1;
  const endPage = Math.min(range?.[1] ?? maxPages, Number.MAX_SAFE_INTEGER, startPage + maxPages - 1);
  const window = { ...options, maxPages, startPage, endPage };
  const errors = [];
  let unreadable;
  // Tier 1: iOS native PDFKit + VisionKit OCR
  try {
    const native = await extractWithIosNative(buf, window);
    signal?.throwIfAborted();
    if (range && native?.pageCount > 0 && startPage > native.pageCount) return { ...native, text: '' };
    if (native && native.pages.some((p) => p.text.length > 0)) {
      return { ...native, text: formatPages(native.pages) };
    }
    if (native?.pageCount > 0) unreadable = native;
  } catch (err) {
    signal?.throwIfAborted();
    errors.push(`ios-pdfkit: ${err?.message ?? err}`);
  }

  // Tier 2: Bundled pure-JS unpdf
  try {
    const jsResult = await extractWithUnpdf(buf, window);
    signal?.throwIfAborted();
    if (range && jsResult?.pageCount > 0 && startPage > jsResult.pageCount) return { ...jsResult, text: '' };
    if (jsResult && jsResult.pages.some((p) => p.text.length > 0)) {
      return { ...jsResult, text: formatPages(jsResult.pages) };
    }
    if (jsResult && jsResult.pageCount > 0) {
      // Keep zero-text result if Tier 3 also has no text (e.g. scanned PDF on desktop)
      errors.push('unpdf: PDF has no selectable text layer');
      unreadable ??= jsResult;
    }
  } catch (err) {
    signal?.throwIfAborted();
    errors.push(`unpdf: ${err?.message ?? err}`);
  }

  // Tier 3: Optional python3 + pypdf
  try {
    const pyResult = await extractWithPypdf(buf, window);
    signal?.throwIfAborted();
    if (pyResult && pyResult.pages.some((p) => p.text.length > 0)) {
      return { ...pyResult, text: formatPages(pyResult.pages) };
    }
    if (pyResult?.pageCount > 0) unreadable ??= pyResult;
  } catch (err) {
    signal?.throwIfAborted();
    errors.push(`pypdf: ${err?.message ?? err}`);
  }

  if (range && unreadable) return { ...unreadable, text: '' };
  throw new Error(`unable to extract text from PDF (${errors.join('; ') || 'no text layer'})`);
}

/** Parse a `pageRange` string like `"1-8"`, `"15"`, or `"40-56"`. */
export function parsePageRange(rangeStr, totalPages) {
  const raw = String(rangeStr ?? '').trim();
  if (!raw) return null;
  const single = /^(\d+)$/.exec(raw);
  if (single) {
    const p = Math.max(1, Math.min(totalPages, Number(single[1])));
    return [p, p];
  }
  const span = /^(\d+)\s*[-–—~to]+\s*(\d+)$/i.exec(raw);
  if (span) {
    const a = Math.max(1, Math.min(totalPages, Number(span[1])));
    const b = Math.max(a, Math.min(totalPages, Number(span[2])));
    return [a, b];
  }
  return null;
}

/**
 * Render a parsed PDF for a Deep Research `fetch` turn:
 * - Preserves `[第 N 页]` citations
 * - Supports targeted `pageRange` (e.g. `"20-30"`) and `query` (keyword match across extracted pages)
 * - For long PDFs (e.g. 56-page score tables) without `pageRange`/`query`, includes BOTH
 *   the opening pages AND the closing pages (where summary totals often live) plus instructions
 *   to request remaining pages via `pageRange` or search the extracted text via `query`.
 */
export function renderPdfView(parsed, { url, pageRange, query, maxChars = DEFAULT_PDF_VIEW_CHARS } = {}) {
  const pages = parsed.pages ?? [];
  const total = parsed.pageCount || pages.length;
  const fallbackTitle = (() => {
    try {
      return decodeURIComponent(path.basename(new URL(url).pathname)) || url;
    } catch {
      return url || 'PDF Document';
    }
  })();
  const title = parsed.title || fallbackTitle;
  const readable = pages.filter((page) => page.text);
  const unavailable = pages.length - readable.length;
  const unprocessed = Math.max(0, total - pages.length);
  const coverage = unavailable || unprocessed
    ? `；${readable.length} 页可用文本，${unavailable} 页没有可用文本，${unprocessed} 页未处理` : '';
  const header = `[PDF 文档：${title}｜共 ${total} 页${parsed.ocrPages ? `，含 ${parsed.ocrPages} 页 OCR` : ''}${coverage}]`;

  const range = parsePageRange(pageRange, Number.MAX_SAFE_INTEGER);
  if (range) {
    const [from, requestedEnd] = range;
    if (from > total) {
      return { url, title, isPdf: true, pageCount: total, backend: parsed.backend,
        text: `${header}\n[第 ${from} 页不在此文档范围内。]`.slice(0, maxChars) };
    }
    const to = Math.min(total, requestedEnd);
    const slice = pages.filter((p) => p.page >= from && p.page <= to);
    const body = formatPages(slice);
    const requested = from === to ? `第 ${from} 页` : `第 ${from}-${to} 页`;
    const missing = to - from + 1 - slice.length;
    const empty = slice.filter((page) => !page.text).length;
    const note = !slice.length ? `${requested}未处理` : [
      `所选范围：${requested}`,
      missing ? `${missing} 页未处理` : '',
      empty ? `${empty} 页没有可用文本` : '',
    ].filter(Boolean).join('；');
    return {
      url,
      title,
      isPdf: true,
      pageCount: total,
      backend: parsed.backend,
      text: `${header}\n[${note}]\n\n${body}`.slice(0, maxChars),
    };
  }

  const needle = String(query ?? '').trim();
  if (needle) {
    const terms = needle.toLowerCase().split(/\s+/).filter(Boolean);
    const matched = readable.filter((p) => {
      const hay = p.text.toLowerCase();
      return terms.some((t) => hay.includes(t));
    });
    if (matched.length) {
      // Include matched pages in order (up to maxChars) so dense score tables keep full rows.
      const parts = [];
      let len = header.length + 120;
      const shownPages = [];
      for (const p of matched) {
        const block = `[第 ${p.page} 页]\n${p.text}`;
        if (len + block.length > maxChars && parts.length > 0) break;
        parts.push(block);
        shownPages.push(p.page);
        len += block.length + 2;
      }
      const note = `[按关键词「${needle}」在 ${readable.length} 页可用文本中命中 ${matched.length} 页，当前展示第 ${shownPages.join(', ')} 页]`;
      return {
        url,
        title,
        isPdf: true,
        pageCount: total,
        backend: parsed.backend,
        text: `${header}\n${note}\n\n${parts.join('\n\n')}`.slice(0, maxChars),
      };
    }
    return {
      url,
      title,
      isPdf: true,
      pageCount: total,
      backend: parsed.backend,
      text: `${header}\n[未在 ${readable.length} 页可用文本中匹配到「${needle}」。可尝试其他关键词或使用 pageRange 查看已处理页面。]`,
    };
  }

  const full = formatPages(pages);
  if (header.length + full.length + 2 <= maxChars) {
    return {
      url,
      title,
      isPdf: true,
      pageCount: total,
      backend: parsed.backend,
      text: `${header}\n\n${full}`,
    };
  }

  // Long PDF (e.g. 56-page score table): keep head pages + tail summary pages + navigation hint.
  const headBudget = Math.floor(maxChars * 0.72);
  const tailBudget = Math.floor(maxChars * 0.22);
  const headParts = [];
  let headLen = 0;
  let lastHeadPage = 0;
  for (const p of pages) {
    if (!p.text) continue;
    const block = `[第 ${p.page} 页]\n${p.text}`;
    if (headLen + block.length > headBudget && headParts.length > 0) break;
    headParts.push(block);
    headLen += block.length + 2;
    lastHeadPage = p.page;
  }

  const tailParts = [];
  let tailLen = 0;
  const lastProcessedPage = pages.at(-1)?.page ?? 0;
  let firstTailPage = lastProcessedPage + 1;
  for (let i = pages.length - 1; i >= 0; i -= 1) {
    const p = pages[i];
    if (p.page <= lastHeadPage || !p.text) break;
    const block = `[第 ${p.page} 页]\n${p.text}`;
    if (tailLen + block.length > tailBudget && tailParts.length > 0) break;
    tailParts.unshift(block);
    tailLen += block.length + 2;
    firstTailPage = p.page;
  }

  const omittedNote = firstTailPage > lastHeadPage + 1
    ? `\n\n[……中间第 ${lastHeadPage + 1}–${firstTailPage - 1} 页未展示。可再次调用 fetch 并传 "query":"关键词" 或 "pageRange":"${lastHeadPage + 1}-${Math.min(lastProcessedPage, lastHeadPage + 10)}" 查看其中的可用文本……]\n\n`
    : '\n\n';
  const assembled = `${header}\n\n${headParts.join('\n\n')}${omittedNote}${tailParts.join('\n\n')}`;
  return {
    url,
    title,
    isPdf: true,
    pageCount: total,
    backend: parsed.backend,
    text: assembled.slice(0, maxChars),
  };
}
