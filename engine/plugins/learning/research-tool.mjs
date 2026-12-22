// Deep Research's wiring (M5): the `deep_research` tool the model calls, the background job
// a run lives in, and the model, web and knowledge-base adapters research.mjs is given.
//
// The model: the one the calling session last routed (session.requestHeader().config, the
// way dsh-compaction-basic finds it), through ctx.llm, so credentials and the Fish Pocket
// route work as in the session. The web: ctx.web (search provider and fetch the user set
// up in DSH). The knowledge base: the learning library (M3), with Apple vectors when present.
//
// A run is a dsh-jobs job owned by the session: the session sees its progress and is told
// when it ends. Each step is stored as it finishes, so a run the engine dropped (restart,
// the app killed) is resumed with `deep_research` action `resume`, from where it stopped.
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { BlockAssembler } from '@deepseek-ai/dsh-llm';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { searchArxiv } from './deeptutor-tools.mjs';
import { webRows } from './research-sources.mjs';
import { researchPauseReason, researchResult, runResearch } from './research.mjs';

const execFileAsync = promisify(execFile);

async function runPythonSnippet(code, signal) {
  const src = String(code ?? '').trim();
  if (!src) return { error: 'empty python code' };
  const { stdout, stderr } = await execFileAsync('python3', ['-c', src], {
    timeout: 15_000,
    maxBuffer: 128 * 1024,
    signal,
  });
  const out = [stdout, stderr].filter(Boolean).join('\n').trim();
  return { output: out.slice(0, 4_000) || '(no output)' };
}
import { appleQueryVectors } from './embed.mjs';
import { extractPdfBuffer, isPdfBytes, isPdfUrl, MAX_PDF_BYTES, parsePageRange, renderPdfView } from './pdf.mjs';
import { LearningError, RESEARCH_MODES } from './store.mjs';
import { estimateResearchCostCny, estimateTokens, readResearchConfig, requireResearchSelection, resolveResearchRuntime } from './research-config.mjs';
import { plain } from './wire.mjs';
import { fetchLegacy, htmlTitle, htmlToText, legacyCharset, LegacyPageLimit, metaCharset, refusedCharset } from './webtext.mjs';

export const TOOL = 'deep_research';

/** Text of a model reply; throws on an error, a cut-off, or an abort. */
export async function callModel(llm, target, { system, user, maxTokens, blocks = [] }, signal, { onUsage } = {}) {
  const assembler = new BlockAssembler();
  const options = {
    provider: target.provider,
    model: target.model,
    system,
    messages: [{ role: 'user', content: [{ type: 'text', text: user }, ...blocks] }],
    maxTokens,
    ...(signal ? { signal } : {}),
  };
  let finish;
  let usageChunk = null;
  for await (const chunk of llm.stream(options)) {
    assembler.push(chunk);
    if (chunk.type === 'usage' || chunk.usage) usageChunk = chunk.usage ?? chunk;
    if (chunk.type === 'finish') {
      finish = chunk.reason;
      if (chunk.usage) usageChunk = chunk.usage;
    }
  }
  if (!finish) throw Object.assign(new Error('the model connection closed before the response finished'), { code: 'TRANSPORT' });
  if (finish.kind === 'error' || finish.kind === 'aborted') {
    throw Object.assign(new Error(finish.failure?.message ?? `the model request ended: ${finish.kind}`), finish.failure);
  }
  const text = assembler.blocks().filter((block) => block.type === 'text').map((block) => block.text).join('');
  if (typeof onUsage === 'function') {
    const raw = usageChunk ?? finish?.usage ?? null;
    const inputTokens = Number(raw?.inputTokens ?? raw?.input_tokens ?? raw?.prompt_tokens ?? raw?.input ?? 0) || 0;
    const outputTokens = Number(raw?.outputTokens ?? raw?.output_tokens ?? raw?.completion_tokens ?? raw?.output ?? 0) || 0;
    const cacheReadTokens = Number(raw?.cacheReadTokens ?? raw?.cache_read_tokens ?? raw?.cacheRead ?? raw?.prompt_cache_hit_tokens ?? 0) || 0;
    const cacheWriteTokens = Number(raw?.cacheWriteTokens ?? raw?.cache_write_tokens ?? raw?.cacheWrite ?? 0) || 0;
    const hasActual = inputTokens > 0 || outputTokens > 0;
    if (hasActual || text.trim()) onUsage({
      provider: target.provider,
      model: target.model,
      inputTokens: hasActual ? inputTokens : estimateTokens(`${system ?? ''}\n${user ?? ''}`),
      outputTokens: hasActual ? outputTokens : estimateTokens(text),
      cacheReadTokens: hasActual ? cacheReadTokens : 0,
      cacheWriteTokens: hasActual ? cacheWriteTokens : 0,
      estimated: !hasActual,
    });
  }
  if (finish.kind === 'max-tokens' || (!text.trim() && Number(usageChunk?.outputTokens ?? usageChunk?.output ?? 0) >= maxTokens)) {
    throw Object.assign(new Error('model reached its output token limit'), { code: 'OUTPUT_LIMIT' });
  }
  if (!text.trim()) throw Object.assign(new Error('the model returned no text'), { code: 'EMPTY_RESPONSE' });
  return text;
}

export { sessionTarget } from './research-config.mjs';

class PdfDownloadLimit extends Error {
  constructor() { super(`PDF exceeds ${MAX_PDF_BYTES / (1024 * 1024)} MB limit`); }
}

function discardBody(body) {
  // Fetch cancellation may reject if the transport has already closed.
  void body?.cancel().catch(() => {});
}

async function readPdfBody(res, signal) {
  const reader = res.body?.getReader();
  if (!reader) return null;
  const cancel = () => discardBody(reader);
  signal.addEventListener('abort', cancel, { once: true });
  const chunks = [];
  let size = 0;
  let slab;
  let used = 0;
  let complete = false;
  try {
    signal.throwIfAborted();
    for (;;) {
      const { value, done } = await reader.read();
      signal.throwIfAborted();
      if (done) {
        complete = true;
        if (slab) chunks.push(slab.subarray(0, used));
        return Buffer.concat(chunks, size);
      }
      if (size + value.byteLength > MAX_PDF_BYTES) throw new PdfDownloadLimit();
      // Coalesce small network chunks so even a fragmented body cannot grow the chunk table unboundedly.
      for (let offset = 0; offset < value.byteLength;) {
        if (!slab) slab = Buffer.allocUnsafe(Math.min(64 * 1024, MAX_PDF_BYTES - size));
        const count = Math.min(slab.length - used, value.byteLength - offset);
        slab.set(value.subarray(offset, offset + count), used);
        used += count;
        size += count;
        offset += count;
        if (used === slab.length) {
          chunks.push(slab);
          slab = undefined;
          used = 0;
        }
      }
    }
  } finally {
    signal.removeEventListener('abort', cancel);
    if (!complete) cancel();
    reader.releaseLock();
  }
}

/**
 * Download raw PDF bytes following up to 5 safe http(s) redirects.
 * Returns `null` if the response is not a valid `%PDF-` binary so HTML/error paths stay intact.
 */
async function fetchPdfBinary(url, { signal, fetchImpl = fetch } = {}) {
  let current = url;
  for (let hop = 0; hop < 5; hop += 1) {
    const timeout = AbortSignal.timeout(30_000);
    const downloadSignal = signal ? AbortSignal.any([signal, timeout]) : timeout;
    const res = await fetchImpl(current, {
      redirect: 'manual',
      headers: {
        'user-agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15',
        accept: 'application/pdf,*/*;q=0.8',
      },
      signal: downloadSignal,
    });
    if (res.status >= 300 && res.status < 400) {
      discardBody(res.body);
      const loc = res.headers?.get?.('location');
      if (!loc) return null;
      const next = new URL(loc, current);
      if (next.protocol !== 'http:' && next.protocol !== 'https:') return null;
      // Refuse redirecting to localhost/private IPs from a public host.
      if (/^(localhost|127\.|10\.|192\.168\.|0\.0\.0\.0|\[::1\])/i.test(next.hostname)) return null;
      current = next.toString();
      continue;
    }
    if (!res.ok) {
      discardBody(res.body);
      return null;
    }
    const mediaType = res.headers?.get?.('content-type')?.split(';', 1)[0].trim().toLowerCase();
    const isHtml = mediaType === 'text/html' || mediaType === 'application/xhtml+xml';
    const lenHeader = Number(res.headers?.get?.('content-length') ?? 0);
    if (lenHeader > MAX_PDF_BYTES) {
      discardBody(res.body);
      if (isHtml) return null;
      throw new PdfDownloadLimit();
    }
    const buf = await readPdfBody(res, downloadSignal).catch((error) => {
      if (isHtml && error instanceof PdfDownloadLimit) return null;
      throw error;
    });
    if (!isPdfBytes(buf)) return null;
    return { url: current, buffer: buf };
  }
  return null;
}

/**
 * One page as research reads it: PDF (via iOS PDFKit+VisionKit OCR / pure-JS unpdf / pypdf),
 * or HTML via DSH's fetch with Chinese legacy charset fallback (webtext.mjs).
 */
export async function fetchPage(web, url, signal, { fetchImpl, pageRange, query, pdfCache } = {}) {
  if (!/^https?:\/\//i.test(url)) throw new Error('only http(s) pages can be read');
  signal?.throwIfAborted();

  const range = parsePageRange(pageRange, Number.MAX_SAFE_INTEGER);
  const cacheKey = (source) => range ? JSON.stringify([source, ...range]) : source;
  const cached = pdfCache?.get(cacheKey(url));
  if (cached) return renderPdfView(cached, { url, pageRange, query });
  const initial = pdfCache?.get(url);
  if (range && initial) {
    const [from, to] = range;
    const alreadyInspected = initial.pages.filter((page) => page.page >= from && page.page <= to).length;
    if (alreadyInspected === Math.max(0, Math.min(to, initial.pageCount) - from + 1)) {
      return renderPdfView(initial, { url, pageRange, query });
    }
  }

  const tryPdf = async () => {
    const dl = await fetchPdfBinary(url, { signal, fetchImpl: fetchImpl ?? fetch }).catch((error) => {
      if (error instanceof PdfDownloadLimit) throw error;
      return null;
    });
    signal?.throwIfAborted();
    if (!dl) return null;
    const parsed = await extractPdfBuffer(dl.buffer, { signal, pageRange });
    if (pdfCache) {
      for (const source of new Set([url, dl.url])) {
        pdfCache.set(cacheKey(source), parsed);
        if (pdfCache.size > 12) pdfCache.delete(pdfCache.keys().next().value);
      }
    }
    return renderPdfView(parsed, { url: dl.url, pageRange, query });
  };

  // 1. Direct PDF URL: download binary and extract before DSH's HTML-only web.fetch rejects it.
  if (isPdfUrl(url)) {
    const pdfView = await tryPdf();
    if (pdfView) return pdfView;
  }

  let result;
  try {
    result = await web.fetch({ url }, signal);
  } catch (error) {
    const charset = refusedCharset(error);
    if (charset) {
      const again = await fetchLegacy(url, charset, { signal, ...(fetchImpl ? { fetchImpl } : {}) });
      if (again) return page(again.url, again.content, again.html);
      throw error;
    }
    // Some government download links lack `.pdf` in the URL; retry as PDF if DSH rejected binary/type.
    const msg = String(error?.message ?? '');
    if (!isPdfUrl(url) && (/pdf|binary|octet-stream|content-type/i.test(msg))) {
      const pdfView = await tryPdf();
      if (pdfView) return pdfView;
    }
    throw error;
  }
  const body = String(result?.body?.content ?? '');
  const contentType = String(result?.headers?.['content-type'] ?? result?.contentType ?? '').toLowerCase();
  if (contentType.includes('application/pdf') || body.startsWith('%PDF-')) {
    const pdfView = await tryPdf();
    if (pdfView) return pdfView;
  }
  const html = result?.body?.kind !== 'text';
  const named = html ? legacyCharset(metaCharset(body)) : undefined;
  // Named only in <meta>: DSH decoded it as UTF-8, so the Chinese came out as U+FFFD.
  if (named && (body.match(/\uFFFD/g)?.length ?? 0) > 20) {
    const again = await fetchLegacy(result?.url ?? url, named, { signal, ...(fetchImpl ? { fetchImpl } : {}) }).catch((error) => {
      signal?.throwIfAborted();
      if (error instanceof LegacyPageLimit) throw error;
      return null;
    });
    if (again) return page(again.url, again.content, again.html);
  }
  return page(result?.url ?? url, body, html);
}

function page(url, content, html) {
  const text = html ? htmlToText(content) : String(content).replace(/\s+/g, ' ').trim();
  return { url, title: (html && htmlTitle(content)) || url, text: text.slice(0, 20_000) };
}

/** The research sources for a job: web through ctx.web (or configured search), the knowledge base through the library. */
export function researchTools({ web, store, embedder, sources, signal, fetchImpl, search }) {
  const tools = {};
  const pdfCache = new Map();
  if (sources.includes('web') && (search || web)) {
    tools.search = search ?? (async (query) => {
      const result = await web.search({ query, maxResults: 10 }, signal);
      return webRows(query, result?.sources);
    });
    if (web || fetchImpl) {
      tools.fetch = (url, opts = {}) => fetchPage(web, url, signal, {
        fetchImpl,
        pageRange: opts?.pageRange,
        query: opts?.query,
        pdfCache,
      });
    }
    tools.paper_search = (query) => searchArxiv(query, { maxResults: 5, ...(fetchImpl ? { fetchImpl } : {}), signal });
  }
  if (sources.includes('kb') && store.listDocuments().length) {
    tools.kb = async (query) => {
      let queryVectors;
      if (embedder && store.getSettings().appleEmbedding) {
        try { queryVectors = await appleQueryVectors(store, embedder, query); } catch { queryVectors = undefined; }
      }
      return store.searchKnowledge({ query: query.slice(0, 200), queryVectors: queryVectors?.length ? queryVectors : undefined, limit: 5 }, { researchFallback: true });
    };
  }
  if (Object.keys(tools).length) tools.python = (code) => runPythonSnippet(code, signal);
  return tools;
}

/**
 * How a research run ends, as dsh-jobs takes it (`JobOutcome`: `status` 'completed' |
 * 'killed' | 'failed', optional `detail`). An outcome of any other shape leaves the job
 * neither running nor finished: it shows as running for ever, cannot be stopped, and its
 * completion notice reads "[status: undefined]" — what happened with `{ kind }` before.
 */
export function jobOutcome(final) {
  if (final.status === 'done') return { status: 'completed', detail: 'report ready' };
  if (final.status === 'cancelled') return { status: 'killed', detail: 'cancelled' };
  if (final.status === 'paused') return { status: 'killed', detail: 'paused before it finished' };
  return { status: 'failed', detail: String(final.error ?? final.status ?? 'failed').slice(0, 300) };
}

/** The job's last line, which the completion notice shows the model. */
export function finalLine(jobId, final) {
  if (final.status === 'done') return `Research #${jobId} finished. Read the report with ${TOOL} action "report", id ${jobId}.\n`;
  if (final.status === 'paused') {
    if (final.awaitingClarification || final.phase === 'clarification') {
      const qs = (final.clarification?.questions ?? []).map((q, i) => `${i + 1}. ${q}`).join('\n');
      return `Research #${jobId} needs clarification before searching. Ask the user these questions, then call ${TOOL} action "confirm_clarification", id ${jobId}, answers "..." :\n${qs}\n`;
    }
    if (final.awaitingOutline || final.phase === 'outline-review') {
      return `Research #${jobId} paused for outline review. Show the planned sub-topics to the user and call ${TOOL} action "confirm_outline", id ${jobId} once approved.\n`;
    }
    const reason = researchPauseReason(final.phase);
    if (reason) return `Research #${jobId} paused because ${reason}. Progress is saved. Tell the user they can resume it.\n`;
    return `Research #${jobId} was stopped before it finished and is paused. Do not resume it on your own: `
      + 'tell the user, who can continue it if they want.\n';
  }
  return `Research #${jobId} ended ${final.status}${final.error ? `: ${final.error}` : ''}. Do not start it again on your own.\n`;
}

/**
 * Whether a turn's new messages are only background-job notices (dsh-tool-jobs wakes an idle
 * conversation with one when a job ends). Such a turn was not asked for by anyone, so it may
 * not start or resume research: one research ending must never set off the next.
 */
export function backgroundOnly(messages) {
  const own = (messages ?? []).filter((m) => m?.role === 'user');
  return own.length > 0 && own.every((m) => m.source?.kind === 'tool-jobs');
}

/**
 * Runs research jobs: at most one run per job at a time, each inside a dsh-jobs job when
 * the composition has them (else in the background of the engine).
 */
const WEB_REVOKED_MESSAGE = '深度研究的联网搜索已关闭。已保留原进度。';
const includesWeb = (job) => job.sources.includes('web');
const webAllowed = (store) => store.getSettings().researchWeb !== false;
// Auto-resume is an identity decision, not a fuzzy search. A different
// year, subject, location, negation or scope must never reuse paid work.
const questionKey = value => String(value).normalize('NFC').trim()
  .replace(/\s+/gu, ' ').replace(/(?<=\p{Script=Han}) | (?=\p{Script=Han})/gu, '')
  .replace(/(?<=\p{Script=Han})的(?=\p{Script=Han})/gu, '');
const sourceKey = (sources) => [...new Set(sources)].sort().join(',');

export class ResearchRunner {
  /** @param {{ open:()=>object, get:(name:string)=>any, embedder?:object|null, logger?:object, callModel?:Function, fetchImpl?:Function }} deps */
  constructor({ open, get, embedder = null, logger, callModel: call = callModel, fetchImpl }) {
    this.open = open;
    this.get = get;
    this.embedder = embedder;
    this.logger = logger;
    this.call = call;
    this.fetchImpl = fetchImpl;
    this.running = new Map();
    this.resolving = new Map();
    /** What groups Sessions for "one at a time": the plugin sets it to the Bot or group (dsbot.mjs). */
    this.keyOf = (sessionId) => sessionId;
    this.stopped = new AbortController();
    this.paperQueries = new AbortController();
  }

  /**
   * The job running for `sessionId`'s owner, if any: a conversation, a Bot (all its parts)
   * or a group (all its members) runs one research at a time.
   */
  runningIn(sessionId) {
    if (typeof sessionId !== 'string' || !sessionId) return undefined;
    const key = this.keyOf(sessionId);
    if (!key) return undefined;
    for (const map of [this.running, this.resolving]) {
      for (const [jobId, entry] of map) if (entry.sessionId && this.keyOf(entry.sessionId) === key) return jobId;
    }
    return undefined;
  }

  /** The learning page can reopen a paused job before its conversation is mounted.
   * Reattach the saved owner so dsh-jobs delivers its normal completion notice.
   * Do not pass that Agent to model selection: an app resume uses the saved route. */
  async continueFromApp(params, step, signal) {
    this.stopped.signal.throwIfAborted();
    signal?.throwIfAborted();
    const store = this.open();
    const read = () => store.getResearchJob({ id: params.id, withReport: false });
    const job = read();
    const owner = job.sessionId;
    const proceed = () => step
      ? this.confirmStep(step, params)
      : { ...this.start(job.id), job: read() };
    const registry = this.get('agents');
    const controller = this.get('sessionController');
    if (!owner || (!registry && !controller)
        || job.status === 'done' || job.status === 'cancelled' || job.cancelRequested
        || (!step && (job.awaitingClarification || job.awaitingOutline))
        || (includesWeb(job) && !webAllowed(store))) return proceed();

    const key = this.keyOf(owner);
    const unavailable = () => ({ started: false, reason: '原会话当前不可用', job: read() });
    if (!key || !this.get('jobs')) return unavailable();
    if (this.resolving.has(job.id) || this.running.has(job.id) || this.runningIn(owner) !== undefined) {
      return { started: false, reason: 'a research job is already running in this conversation', job };
    }
    const waiting = new AbortController();
    this.resolving.set(job.id, { controller: waiting, sessionId: owner });
    const webPermission = this.paperQueries.signal;
    try {
      let agent = registry?.get(owner);
      if (!agent) {
        const resolved = await controller?.resolveAgent(owner);
        // The owner, job or entire learning library may have changed while loading.
        if (this.stopped.signal.aborted || this.open() !== store) {
          throw new LearningError('conflict', 'the learning library changed; try the operation again');
        }
        agent = resolved?.agent;
      }
      if (waiting.signal.aborted) return { started: false, reason: 'cancelled', job: read() };
      if (includesWeb(job) && webPermission.aborted) return { started: false, reason: WEB_REVOKED_MESSAGE, job: read() };
      const current = read();
      if (signal?.aborted || !agent || agent.session?.id !== owner || agent.session.header?.origin === 'subagent'
          || (registry && registry.get(owner) !== agent) || this.keyOf(owner) !== key
          || current.sessionId !== owner || current.createdAt !== job.createdAt) return unavailable();
    } finally {
      this.resolving.delete(job.id);
    }
    // Hand over the reservation synchronously. Never fall back to standalone
    // mode if the conversation host disappeared while the session was loading.
    return this.get('jobs') ? proceed() : unavailable();
  }

  /** Start or resume job `jobId` for a session's agent; returns at once. */
  start(jobId, { agent, toolCall, confirmOutline = false, clarify, confirm } = {}) {
    if (this.running.has(jobId) || this.resolving.has(jobId)) return { started: false, reason: 'already running' };
    const store = this.open();
    let job = store.getResearchJob({ id: jobId, withReport: false });
    if (job.status === 'done' || job.status === 'cancelled' || job.cancelRequested) return { started: false, reason: job.status };
    if (includesWeb(job) && !webAllowed(store)) return { started: false, reason: WEB_REVOKED_MESSAGE };
    if (!confirm && (job.awaitingOutline || job.awaitingClarification)) return { started: false, reason: 'confirm the pending research step before resuming' };
    const owner = agent?.session?.id ?? job.sessionId ?? undefined;
    if (owner && !this.keyOf(owner)) return { started: false, reason: 'learning owner unavailable' };
    const other = this.runningIn(owner);
    if (other !== undefined) return { started: false, reason: `research #${other} is already running in this conversation; one runs at a time` };
    const cfg = readResearchConfig(store);
    const { target } = requireResearchSelection(cfg, { agent, job, get: this.get });
    const optionsKey = 'request:review';
    const saved = store.getResearchStep({ jobId, key: optionsKey });
    const review = saved ? JSON.parse(saved.output) : {
      confirmOutline, clarify: typeof clarify === 'boolean' ? clarify : Boolean(cfg.clarifyBeforeRun),
    };
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, this.stopped.signal]);
    const checkAuthorization = () => {
      if (includesWeb(job) && !webAllowed(store)) controller.abort();
      signal.throwIfAborted();
    };
    const run = async (progress) => {
      const runtime = await resolveResearchRuntime({
        store,
        credentials: this.get('credentials'),
        get: this.get,
        agent,
        job,
        defaultCall: this.call,
        signal,
        ...(this.fetchImpl ? { fetchImpl: this.fetchImpl } : {}),
        onUsage: (u) => {
          try {
            const cost = estimateResearchCostCny({
              provider: u.pricingProvider ?? u.provider,
              model: u.model,
              inputTokens: u.inputTokens,
              outputTokens: u.outputTokens,
              cacheReadTokens: u.cacheReadTokens,
            });
            store.recordResearchUsage({
              jobId,
              stepKey: u.stepKey ?? '',
              phase: u.phase ?? '',
              provider: u.provider ?? '',
              model: u.model ?? '',
              inputTokens: u.inputTokens,
              outputTokens: u.outputTokens,
              cacheReadTokens: u.cacheReadTokens,
              cacheWriteTokens: u.cacheWriteTokens,
              estimatedCostCny: cost,
              estimated: Boolean(u.estimated),
            });
          } catch { /* accounting must never abort research */ }
        },
      });
      return runResearch(store, jobId, {
        llm: runtime.llmCall,
        tools: researchTools({
          web: this.get('web'),
          store,
          embedder: this.embedder,
          sources: job.sources,
          signal,
          fetchImpl: this.fetchImpl,
          search: runtime.search,
        }),
        concurrency: 2,
        maxRetries: 5,
        maxRetryDelay: 300_000,
        reportTokenLimit: runtime.config.reportTokenLimit,
        checkAuthorization,
        confirmOutline: review.confirmOutline,
        clarify: review.clarify && !confirm,
        signal,
        onProgress: progress,
      });
    };
    // The registry checks owner and capacity before synchronously calling run.
    // Keep the saved error and any pending confirmation intact until it accepts.
    // Keep requested review gates even if the conversation rejects registration.
    if (!saved) store.putResearchStep({ jobId, key: optionsKey, kind: 'mark', output: JSON.stringify(review) });
    const launch = (progress) => {
      if (confirm) job = confirm();
      if (job.status === 'failed') store.reopenFailedResearch(jobId);
      if (!job.target || job.target.provider !== target.provider || job.target.model !== target.model) {
        store.setResearchTarget({ id: jobId, target });
      }
      // An immediate refresh after Continue must keep polling while the
      // credential service initializes. Only an accepted job can get here.
      store.setResearchStatus({ id: jobId, status: 'running' });
      return run(progress).catch(() => {
        // Initialization can reject before runResearch takes over. Close the
        // persisted job too, without leaking provider diagnostics to chat.
        const current = store.getResearchJob({ id: jobId, withReport: false });
        if (current.cancelRequested) store.finishResearch({ id: jobId, status: 'cancelled' });
        else if (signal.aborted) store.setResearchStatus({ id: jobId, status: 'paused' });
        else store.finishResearch({ id: jobId, status: 'failed', error: 'Research could not start. Check the model and source settings, then retry.' });
        return store.getResearchJob({ id: jobId, withReport: false });
      });
    };
    const jobs = this.get('jobs');
    let done;
    if (jobs && owner) {
      let accepting = true;
      try {
        jobs.start({
          kind: 'research',
          label: `deep research #${jobId}: ${job.topic.slice(0, 80)}`,
          owner,
          ...(toolCall ? { toolCall } : {}),
          outputLimitBytes: 4_000,
          run: (handle) => {
            if (!accepting) throw new LearningError('conflict', 'research registration expired');
            accepting = false;
            done = launch((line) => { handle.updateProgress(line); }).then((final) => {
              handle.append(finalLine(jobId, final));
              return jobOutcome(final);
            }, (error) => ({ status: 'failed', detail: String(error?.message ?? error).slice(0, 300) }));
            return { cancel: () => controller.abort(), done };
          },
        });
      } catch (error) {
        if (error instanceof LearningError) throw error;
        // A failed registration must not launch an untracked, potentially billable run.
        // If a service threw after invoking run(), keep tracking that single run.
        this.logger?.warn?.(`learning: research #${jobId} registration failed: ${error?.message ?? error}`);
      } finally {
        accepting = false;
      }
      if (!done) {
        if (job.status === 'planned') {
          if (!job.target) store.setResearchTarget({ id: jobId, target });
          store.setResearchStatus({ id: jobId, status: 'paused', phase: 'paused' });
        }
        return { started: false, reason: '原会话当前不可用' };
      }
    } else {
      done = launch(() => {});
    }
    const settled = Promise.resolve(done).catch((error) => this.logger?.warn?.(`learning: research #${jobId}: ${error?.message ?? error}`))
      .finally(() => this.running.delete(jobId));
    this.running.set(jobId, { controller, settled, usesWeb: includesWeb(job), sessionId: typeof owner === 'string' ? owner : undefined });
    return { started: true };
  }

  /** Closing the setting pauses web-enabled jobs without deleting their progress. */
  pauseWebRuns() {
    this.paperQueries.abort();
    this.paperQueries = new AbortController();
    for (const entry of this.running.values()) if (entry.usesWeb) entry.controller.abort();
  }

  confirmStep(kind, params, options = {}) {
    const store = this.open();
    const job = store.getResearchJob({ id: params.id, withReport: false });
    if (includesWeb(job) && !webAllowed(store)) return { started: false, reason: WEB_REVOKED_MESSAGE, job };
    const owner = options.agent?.session?.id ?? job.sessionId ?? undefined;
    if (this.running.has(job.id) || this.runningIn(owner) !== undefined) {
      return { started: false, reason: 'a research job is already running in this conversation', job };
    }
    if (job.status !== 'paused' || job.cancelRequested || !(kind === 'outline' ? job.awaitingOutline : job.awaitingClarification)) {
      throw new LearningError('conflict', 'this research is not awaiting ' + kind + ' confirmation');
    }
    const confirm = () => kind === 'outline' ? store.confirmResearchOutline(params) : store.confirmResearchClarification(params);
    const result = this.start(job.id, { ...options, clarify: false, confirm });
    return { ...result, job: store.getResearchJob({ id: job.id, withReport: false }) };
  }

  /** Mark a job cancelled: a running one stops after the step in progress (PLAN §10). */
  cancel(jobId) {
    const job = this.open().cancelResearch({ id: jobId });
    this.resolving.get(job.id)?.controller.abort();
    this.running.get(job.id)?.controller.abort();
    return job;
  }

  /** Abort every run (plugin disposal); jobs stay `paused` in the library. */
  async dispose() {
    this.stopped.abort();
    await Promise.all([...this.running.values()].map((entry) => entry.settled));
  }
}

const DESCRIPTION = 'Deep research: plans the question, researches each part with several rounds of web search '
  + '(and the learner\'s knowledge base), cross-checks the key claims against independent sources, looks for gaps and '
  + 'researches them, then writes a report with numbered sources. It runs in the background for several minutes. '
  + 'Use it when the user asks for research, a deep dive or a sourced report, not for a quick fact. '
  + '`start` with a clear topic (clarify the scope with the user first if it is vague) returns a job id at once; you are told when it ends. '
  + '`status` shows progress, `report` returns the finished report (show it to the user as it is, with its sources), '
  + '`resume` continues a paused or failed job from its saved steps when the user asks; `cancel` stops one, `list` shows recent jobs. '
  + 'Never start or resume research because a background job ended: tell the user and let them decide.';

/**
 * @param {() => object} open
 * @param {ResearchRunner} runner
 * @param {{ backgroundTurn?: (agent: object) => boolean }} [options] - whether the current
 *   agent's research mutations are held after a notice, pending fresh learner input.
 */
export function researchTool(open, runner, { backgroundTurn = () => false } = {}) {
  return defineTool({
    name: TOOL,
    description: DESCRIPTION,
    parameters: {
      action: { type: 'string', enum: ['start', 'confirm_clarification', 'confirm_outline', 'status', 'report', 'resume', 'cancel', 'list', 'save_to_notebook'], required: true, description: 'what to do' },
      topic: { type: 'string', description: 'start: the research question, specific and self-contained' },
      depth: { type: 'string', enum: ['quick', 'standard', 'deep'], description: 'start: quick (2 parts), standard (4, default) or deep (6)' },
      mode: { type: 'string', enum: RESEARCH_MODES, description: 'start: output format — report (full report, default), notes (concise structured notes), comparison (side-by-side comparison table), or learning_path (ordered study roadmap)' },
      sources: { type: 'array', items: { type: 'string', enum: ['web', 'kb'] }, description: 'start: web and/or kb (the learner\'s knowledge base); default both. Resuming or confirming cannot change saved sources; start a new job for a different scope' },
      clarify: { type: 'boolean', description: 'start: true to run Phase 0 clarification when topic is broad/ambiguous, false to skip directly to planning' },
      confirmOutline: { type: 'boolean', description: 'start: true to pause after planning sub-topics so the user can review/edit the outline before searching' },
      answers: { type: 'string', description: 'confirm_clarification: user answers to the clarification questions' },
      refinedTopic: { type: 'string', description: 'confirm_clarification: optional refined self-contained research question' },
      subtopics: { type: 'array', items: { type: 'object', additionalProperties: false, properties: { title: { type: 'string' }, overview: { type: 'string' } } }, description: 'confirm_outline: optional edited sub-topic list' },
      notebookId: { type: 'number', description: 'save_to_notebook: target notebook id (creates a Research notebook if omitted)' },
      id: { type: 'number', description: 'the job id, for every action except start and list' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{ type: 'text', text: render(args.action, value) }],
    },
    // Every result as lossless JSON (wire.mjs): one undefined field fails the whole call.
    execute: async (args, exec) => plain(await (async () => {
      const store = open();
      const agent = exec?.agent;
      const sessionId = agent?.session?.id;
      if (typeof sessionId !== 'string' || !sessionId) throw new LearningError('invalid', 'research needs a current conversation');
      // Match the same owner used for paused notices and concurrent runs.
      // The app's separate management routes can still handle unowned jobs.
      const owner = runner.keyOf(sessionId);
      if (!owner) throw new LearningError('conflict', 'learning owner unavailable');
      const owns = id => Boolean(id && runner.keyOf(id) === owner);
      if (args.action === 'list') return { jobs: store.listResearchJobs({ limit: 10 }, owns) };
      let known;
      if (args.action !== 'start') {
        if (!Number.isInteger(args.id)) throw new Error(`${TOOL}: ${args.action} needs the job id`);
        known = store.getResearchJob({ id: args.id, withReport: false });
        if (!owns(known.sessionId)) throw new LearningError('not-found', `no research job ${args.id}`);
      }
      // A job notice is not itself a learner request, even when it steers an active turn.
      const changesResearch = ['start', 'resume', 'confirm_clarification', 'confirm_outline', 'cancel', 'save_to_notebook'].includes(args.action);
      if (changesResearch) exec?.signal?.throwIfAborted?.();
      if (changesResearch && backgroundTurn(agent)) {
        const reason = 'not started: the latest input was a background job ending, not a new learner request. Tell the learner what happened; research starts or continues only when they ask';
        return known ? { started: false, reason, job: known, refused: true } : { started: false, reason, refused: true };
      }
      if (changesResearch && args.sources !== undefined) {
        if (!args.sources.length) throw new LearningError('invalid', 'select a non-empty research source list');
        if (known && sourceKey(args.sources) !== sourceKey(known.sources)) {
          return { started: false, reason: 'saved sources differ; start a new research job with the requested sources', job: known };
        }
      }
      if (args.action === 'start') {
        // One research at a time in a conversation: a second start reports the running one.
        const running = runner.runningIn(sessionId);
        if (running !== undefined) {
          return { started: false, reason: `research #${running} is already running in this conversation; wait for it or cancel it first`, job: store.getResearchJob({ id: running, withReport: false }) };
        }
        const topic = String(args.topic ?? '');
        let sources = args.sources ?? ['web', 'kb'];
        if (!webAllowed(store)) sources = sources.filter((source) => source !== 'web');
        if (!sources.length) throw new Error(`${TOOL}: web search for research is turned off in Settings → Learning, and no other source was chosen`);
        // Never substitute a previous job whose source permissions differ from this request.
        const sameSources = sourceKey(sources);
        const paused = topic.trim()
          ? store.listResearchJobs({ limit: 50 }, owns).find((j) => (j.status === 'paused' || j.status === 'planned') && !j.cancelRequested
            && !j.awaitingOutline && !j.awaitingClarification && sourceKey(j.sources) === sameSources
            && (args.depth === undefined || args.depth === j.depth)
            && (args.mode === undefined || args.mode === j.mode)
            && args.confirmOutline !== true && args.clarify !== true
            && questionKey(j.topic) === questionKey(topic))
          : undefined;
        if (paused) return { ...runner.start(paused.id, { agent, toolCall: exec?.toolCall }), resumed: true, job: store.getResearchJob({ id: paused.id, withReport: false }) };
        const cfg = readResearchConfig(store);
        requireResearchSelection(cfg, { agent, get: runner.get });
        const mode = RESEARCH_MODES.includes(args.mode) ? args.mode : (cfg.defaultMode || 'report');
        const job = store.createResearchJob({ topic: args.topic ?? '', depth: args.depth ?? 'standard', mode, sources, sessionId });
        const started = runner.start(job.id, { agent, toolCall: exec?.toolCall, confirmOutline: args.confirmOutline === true,
          ...(typeof args.clarify === 'boolean' ? { clarify: args.clarify } : {}) });
        return { ...started, job: store.getResearchJob({ id: job.id, withReport: false }) };
      }
      if (args.action === 'confirm_clarification') {
        return runner.confirmStep('clarification', { id: args.id, answers: args.answers ?? '', refinedTopic: args.refinedTopic ?? '' },
          { agent, toolCall: exec?.toolCall });
      }
      if (args.action === 'confirm_outline') {
        return runner.confirmStep('outline', { id: args.id, subtopics: args.subtopics }, { agent, toolCall: exec?.toolCall });
      }
      if (args.action === 'save_to_notebook') {
        const job = store.getResearchJob({ id: args.id, withReport: true });
        if (!job.report) throw new Error(`${TOOL}: research #${args.id} has no finished report yet`);
        let targetBookId = args.notebookId;
        if (!Number.isInteger(targetBookId)) {
          const existing = store.listNotebooks().find((b) => b.title === '深度研究报告');
          targetBookId = existing ? existing.id : store.createNotebook({ title: '深度研究报告' }).id;
        }
        const note = store.createNote({ notebookId: targetBookId, title: job.topic.slice(0, 180), body: job.report });
        return { saved: true, note, job: store.getResearchJob({ id: args.id, withReport: false }) };
      }
      if (args.action === 'resume') return { ...runner.start(args.id, { agent }), job: store.getResearchJob({ id: args.id, withReport: false }) };
      if (args.action === 'cancel') return { job: runner.cancel(args.id) };
      const job = args.action === 'report' ? researchResult(store, args.id) : known;
      return { job };
    })()),
  });
}

function render(action, value) {
  if (action === 'list') {
    if (!value.jobs.length) return 'No research jobs yet.';
    return value.jobs.map((j) => `#${j.id} ${j.status} (${j.blocksDone}/${j.blocks} parts, ${j.citations} sources): ${j.topic}`).join('\n');
  }
  if (value.refused) return `Not started: ${value.reason}.`;
  const j = value.job;
  if (action === 'save_to_notebook') return `Saved research #${value.job.id} report to notebook note #${value.note.id} "${value.note.title}".`;
  if (action === 'report' && j.status === 'done') return j.report ?? '(no report)';
  if (action === 'report' && j.partialReport) return `Partial report — ${j.blocksDone}/${j.blocks} parts complete.\n\n${j.partialReport}`;
  const head = `Research #${j.id} — ${j.status}${j.phase && j.phase !== j.status ? `, ${j.phase}` : ''}${j.progress ? ` (${j.progress})` : ''}`;
  const extra = value.started === false && value.reason ? ` Not started: ${value.reason}.` : value.started ? ' Running in the background; you will be told when it ends.' : '';
  const resumed = value.resumed ? ` This continues paused research #${j.id} on the same question (finished parts are kept) instead of starting a new one.` : '';
  const pending = j.awaitingOutline
    ? '\nReview with the learner before confirm_outline:\n' + j.outline.map((b, i) => `${i + 1}. ${b.title}: ${b.overview}`).join('\n').slice(0, 3000)
    : j.awaitingClarification ? '\nAsk the learner before confirm_clarification:\n' + j.clarification.questions.join('\n').slice(0, 2000) : '';
  const err = j.error ? ` Error: ${j.error}` : '';
  return `${head}: ${j.blocksDone}/${j.blocks} parts researched, ${j.citations} sources, ${j.callsUsed} model calls.${extra}${resumed}${err}${pending}`;
}
