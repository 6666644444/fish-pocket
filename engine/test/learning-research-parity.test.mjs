import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { METHODS } from '../plugins/learning/index.mjs';
import { LearningStore } from '../plugins/learning/store.mjs';
import { extractPdfBuffer, MAX_PDF_BYTES, renderPdfView } from '../plugins/learning/pdf.mjs';
import { runResearch, validateReportOutput } from '../plugins/learning/research.mjs';
import {
  callCustomModel,
  estimateResearchCostCny,
  resolveResearchRuntime,
  updateResearchConfig,
} from '../plugins/learning/research-config.mjs';
import { fetchPage, researchTools } from '../plugins/learning/research-tool.mjs';

/** Build a valid multi-page PDF 1.4 binary (ASCII text objects) readable by PDF.js / unpdf / PDFKit. */
function makeMinimalPdf(pageTexts) {
  const objects = [];
  const addObj = (body) => { objects.push(body); return objects.length; };
  const esc = (s) => String(s).replace(/\\/g, '\\\\').replace(/\(/g, '\\(').replace(/\)/g, '\\)');

  const catalogId = addObj(''); // placeholder 1
  const pagesId = addObj('');   // placeholder 2
  const fontId = addObj('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  const pageIds = [];

  for (const text of pageTexts) {
    const stream = `BT /F1 12 Tf 50 750 Td (${esc(text)}) Tj ET`;
    const contentId = addObj(`<< /Length ${Buffer.byteLength(stream, 'utf8')} >>\nstream\n${stream}\nendstream`);
    const pageId = addObj(
      `<< /Type /Page /Parent ${pagesId} 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 ${fontId} 0 R >> >> /Contents ${contentId} 0 R >>`,
    );
    pageIds.push(pageId);
  }
  objects[catalogId - 1] = `<< /Type /Catalog /Pages ${pagesId} 0 R >>`;
  objects[pagesId - 1] = `<< /Type /Pages /Count ${pageIds.length} /Kids [${pageIds.map((id) => `${id} 0 R`).join(' ')}] >>`;

  let out = '%PDF-1.4\n';
  const offsets = [0];
  for (let i = 0; i < objects.length; i += 1) {
    offsets.push(Buffer.byteLength(out, 'utf8'));
    out += `${i + 1} 0 obj\n${objects[i]}\nendobj\n`;
  }
  const xrefPos = Buffer.byteLength(out, 'utf8');
  out += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n`;
  for (let i = 1; i <= objects.length; i += 1) {
    out += `${String(offsets[i]).padStart(10, '0')} 00000 n \n`;
  }
  out += `trailer\n<< /Size ${objects.length + 1} /Root ${catalogId} 0 R >>\nstartxref\n${xrefPos}\n%%EOF\n`;
  return Buffer.from(out, 'utf8');
}

function fakeCredentials(initial = {}) {
  const map = new Map(Object.entries(initial));
  return {
    resolve: async (ref) => {
      const key = typeof ref === 'string' ? ref.replace(/^cred:/, '') : String(ref);
      const val = map.get(key);
      return val ? { value: val } : null;
    },
    describe: async (ref) => {
      const key = typeof ref === 'string' ? ref.replace(/^cred:/, '') : String(ref);
      return { configured: map.has(key) };
    },
    set: async (ref, value) => {
      const key = typeof ref === 'string' ? ref.replace(/^cred:/, '') : String(ref);
      map.set(key, value);
    },
    unset: async (ref) => {
      const key = typeof ref === 'string' ? ref.replace(/^cred:/, '') : String(ref);
      map.delete(key);
    },
  };
}

test('knowledge import can extract and index supplied PDF bytes, with unreadable pages reported', async (t) => {
  const store = new LearningStore(':memory:');
  t.after(() => store.close());
  let indexed = false;
  const document = await METHODS['kb.documents.import']({ store, index: () => { indexed = true; } }, {
    kind: 'pdf',
    title: 'PDF import',
    base64: makeMinimalPdf(['Quadratic functions have a vertex.', '']).toString('base64'),
  });

  assert.equal(indexed, true);
  assert.equal(document.pageCount, 2);
  assert.deepEqual(document.emptyPages, [2]);
  assert.equal(document.unprocessedPages, 0);
  assert.equal(store.searchKnowledge({ query: 'vertex' }).results[0].documentId, document.id);
});

test('study path: a PDF citation, mistake and checked note survive a fresh engine process', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-study-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const session = (phase, payload) => JSON.parse(execFileSync(process.execPath, [
    fileURLToPath(new URL('./learning-study-session.mjs', import.meta.url)), phase, path.join(root, 'learning.db'),
  ], { input: JSON.stringify(payload), encoding: 'utf8', timeout: 30_000 }));

  // Real offline extraction in place of PDFKit. Only the import payload mimics Swift's local mode.
  const sentence = 'Uniform motion: 12 m in 3 s.';
  const original = makeMinimalPdf([sentence]);
  const parsed = await extractPdfBuffer(Buffer.from(original));
  t.diagnostic('study PDF backend: ' + parsed.backend);
  assert.equal(parsed.pageCount, 1);
  assert.deepEqual(parsed.pages.map(p => [p.page, p.text]), [[1, sentence]]);
  const sourceToken = randomUUID();
  fs.mkdirSync(path.join(root, 'pdf-imports'));
  const staged = path.join(root, 'pdf-imports', sourceToken + '.pdf');
  fs.writeFileSync(staged, original);
  const receipt = session('study', {
    title: '运动练习', kind: 'pdf', sourceName: 'motion.pdf', sourceToken, parser: 'local', markdown: false,
    sections: parsed.pages.map(({ page, text }) => ({ pageStart: page, pageEnd: page, text })),
  });
  fs.unlinkSync(staged); // The writer has exited; the reader receives only IDs and the source revision.
  const resumed = session('review', receipt);
  assert.equal(resumed.text, sentence);
  assert.deepEqual(Buffer.from(resumed.pdf, 'base64'), original);
});

test('PDF views distinguish unreadable and unprocessed pages from searched pages', async () => {
  const url = 'https://example.com/bounded.pdf';
  const pdf = makeMinimalPdf(['First page has text', '', 'Outside the extraction limit']);
  const parsed = await extractPdfBuffer(pdf, { maxPages: 2 });
  assert.equal(parsed.pageCount, 3);
  assert.deepEqual(parsed.pages.map((page) => page.page), [1, 2]);
  const missing = renderPdfView(parsed, { url, pageRange: '3' });
  assert.doesNotMatch(missing.text, /已读取第 3/);
  assert.match(missing.text, /第 3 页未处理/);
  const empty = renderPdfView(parsed, { url, pageRange: '2' });
  assert.match(empty.text, /没有可用文本/);
  const query = renderPdfView(parsed, { url, query: 'Outside' });
  assert.doesNotMatch(query.text, /全 3 页中/);
  assert.match(query.text, /1 页可用文本/);
  assert.match(query.text, /1 页未处理/);
});

test('a cancelled PDF extraction never returns parsed text', async () => {
  const signal = AbortSignal.abort(new Error('cancelled research PDF'));
  await assert.rejects(extractPdfBuffer(makeMinimalPdf(['Do not read this']), { signal }), /cancelled research PDF/);
});

test('a streaming research PDF enforces its byte limit before the rest of the body is read', async () => {
  const byteChunk = Buffer.alloc(1024 * 1024);
  byteChunk.write('%PDF-1.4');
  const lastAllowed = MAX_PDF_BYTES / byteChunk.length;
  for (const declaredLength of [undefined, '2048', String(MAX_PDF_BYTES + 1)]) {
    let pulls = 0;
    let cancelled = false;
    let fallbacks = 0;
    const body = new ReadableStream({
      pull(controller) {
        controller.enqueue(byteChunk);
        if (++pulls === lastAllowed + 3) controller.close();
      },
      cancel() { cancelled = true; },
    }, { highWaterMark: 0 });
    const headers = { 'content-type': 'application/pdf' };
    if (declaredLength !== undefined) headers['content-length'] = declaredLength;
    const web = { fetch: async () => { fallbacks += 1; return { body: { kind: 'text', content: 'fallback' } }; } };
    await assert.rejects(fetchPage(web, 'https://example.com/large.pdf', undefined, {
      fetchImpl: async () => new Response(body, { headers }),
    }), /PDF exceeds 20 MB limit/);
    assert.equal(cancelled, true);
    assert.equal(pulls, Number(declaredLength) > MAX_PDF_BYTES ? 0 : lastAllowed + 1);
    assert.equal(fallbacks, 0);
  }
});

test('cancelling a stalled PDF body aborts the read without falling back', { timeout: 1500 }, async () => {
  const abort = new AbortController();
  let cancelled = false;
  let pulls = 0;
  const body = new ReadableStream({
    pull(controller) {
      if (++pulls === 1) controller.enqueue(Buffer.from('%PDF-1.4\n'));
      else abort.abort(new Error('research cancelled during download'));
    },
    cancel() { cancelled = true; },
  }, { highWaterMark: 0 });
  const web = { fetch: async () => assert.fail('a cancelled read must not fall back to HTML') };
  await assert.rejects(fetchPage(web, 'https://example.com/partial.pdf', abort.signal, {
    fetchImpl: async () => new Response(body, { headers: { 'content-type': 'application/pdf' } }),
  }), /research cancelled during download/);
  assert.equal(cancelled, true);
  assert.equal(pulls, 2);
});

test('PDF probing still reads a split PDF signature and falls back for an ordinary HTML page', async () => {
  const url = 'https://example.com/download.pdf';
  const pdf = makeMinimalPdf(['PDF text across chunks']);
  const body = new ReadableStream({ start(controller) {
    for (const part of [pdf.subarray(0, 2), pdf.subarray(2, 9), pdf.subarray(9)]) controller.enqueue(part);
    controller.close();
  } });
  const web = { fetch: async () => ({ url, body: { kind: 'html', content: '<p>Site moved this download</p>' } }) };
  const result = await fetchPage(web, url, undefined, { fetchImpl: async () => new Response(body) });
  assert.equal(result.isPdf, true);
  assert.match(result.text, /PDF text across chunks/);
  const html = await fetchPage(web, url, undefined, { fetchImpl: async () => new Response('<p>ordinary HTML</p>') });
  assert.equal(html.text, 'Site moved this download');
});

test('an explicit PDF range can read beyond the initial window without polluting its cache', async () => {
  const url = 'https://example.com/long.pdf';
  const pdf = makeMinimalPdf(Array.from({ length: 202 }, (_, i) => `Unique text for PDF page number ${i + 1}.`));
  let downloads = 0;
  const fetchImpl = async () => {
    downloads += 1;
    return new Response(pdf, { headers: { 'content-type': 'application/pdf' } });
  };
  const web = { fetch: async () => assert.fail('a PDF must not fall back to HTML') };
  const options = { fetchImpl, pdfCache: new Map() };
  const full = await fetchPage(web, url, undefined, options);
  assert.match(full.text, /2 页未处理/);
  const late = await fetchPage(web, url, undefined, { ...options, pageRange: '201-202' });
  assert.match(late.text, /\[第 201 页\][\s\S]*number 201\./);
  assert.match(late.text, /\[第 202 页\][\s\S]*number 202\./);
  assert.equal((await fetchPage(web, url, undefined, { ...options, pageRange: '201-202' })).text, late.text);
  assert.match((await fetchPage(web, url, undefined, { ...options, pageRange: '203' })).text, /第 203 页不在此文档范围内/);
  assert.equal((await fetchPage(web, url, undefined, options)).text, full.text);
  assert.equal(downloads, 2);
});

test('PDF extraction distinguishes a blank selected page from a page outside the document', async () => {
  const pdf = makeMinimalPdf(['Other research text', '']);
  const url = 'https://example.com/blank-page.pdf';
  const blank = await extractPdfBuffer(pdf, { pageRange: '2' });
  assert.equal(blank.pageCount, 2);
  assert.deepEqual(blank.pages.map(({ page, text }) => [page, text]), [[2, '']]);
  assert.match(renderPdfView(blank, { url, pageRange: '2' }).text, /1 页没有可用文本/);
  const outside = await extractPdfBuffer(pdf, { pageRange: '3' });
  assert.equal(outside.pageCount, 2);
  assert.deepEqual(outside.pages, []);
  assert.match(renderPdfView(outside, { url, pageRange: '3' }).text, /第 3 页不在此文档范围内/);
});

test('the native PDF bridge receives a bounded window with original page numbers', async () => {
  const pdf = makeMinimalPdf(['Fake bridge fixture']);
  let request;
  const result = await extractPdfBuffer(pdf, {
    pageRange: '201-450', maxPages: 2,
    caps: () => ({ vision: ['pdf'] }),
    call: async (capability, operation, args, owner) => {
      request = { capability, operation, owner, maxPages: args.maxPages, startPage: args.startPage, endPage: args.endPage };
      return { pageCount: 450, pages: [{ page: 201, text: 'Native result' }] };
    },
  });
  assert.deepEqual(request, { capability: 'vision', operation: 'pdf', owner: 'learning', maxPages: 2, startPage: 201, endPage: 202 });
  assert.match(result.text, /\[第 201 页\]\nNative result/);
});

test('P0: fetchPage extracts multi-page network PDF via bundled unpdf, supports pageRange/query & caching', async () => {
  const pdfBuf = makeMinimalPdf([
    'Guangdong 2026 Score Table Page 1: 428 pts = 1 person, cumulative 1',
    'Score 350 pts cumulative = 45333 students on page 2',
    'Final Summary Page 3: total qualified students = 383305',
  ]);

  const parsed = await extractPdfBuffer(pdfBuf);
  assert.equal(parsed.pageCount, 3);
  assert.match(parsed.text, /\[第 1 页\][\s\S]*428/);
  assert.match(parsed.text, /\[第 2 页\][\s\S]*45333/);
  assert.match(parsed.text, /\[第 3 页\][\s\S]*383305/);

  let downloads = 0;
  const fetchImpl = async () => {
    downloads += 1;
    return new Response(pdfBuf, { headers: { 'content-type': 'application/pdf' } });
  };
  const web = { fetch: async () => { throw new Error('HTML-only fetch should not be called for valid PDF'); } };
  const store = new LearningStore(':memory:');
  try {
    const tools = researchTools({ web, store, sources: ['web'], fetchImpl });
    const full = await tools.fetch('https://eea.gd.gov.cn/files/fd2026.pdf');
    assert.equal(downloads, 1);
    assert.equal(full.isPdf, true);
    assert.match(full.text, /383305/);
    assert.match(full.text, /45333/);

    // Subsequent query and pageRange calls use the in-memory cache (zero extra network calls).
    const queried = await tools.fetch('https://eea.gd.gov.cn/files/fd2026.pdf', { query: '45333' });
    assert.equal(downloads, 1);
    assert.match(queried.text, /\[第 2 页\]/);
    assert.match(queried.text, /45333/);

    const ranged = await tools.fetch('https://eea.gd.gov.cn/files/fd2026.pdf', { pageRange: '3-3' });
    assert.equal(downloads, 1);
    assert.match(ranged.text, /383305/);
    assert.doesNotMatch(ranged.text, /428 pts/);

    // Long PDF view folds middle pages while preserving head + tail totals.
    const bigPages = Array.from({ length: 56 }, (_, i) => ({
      page: i + 1,
      text: i === 55 ? 'Final total qualified = 383305' : `Page ${i + 1} score rows: ${'x'.repeat(600)}`,
      ocr: false,
    }));
    const folded = renderPdfView({ title: 'fd2026.pdf', pageCount: 56, pages: bigPages, backend: 'unpdf', ocrPages: 0 }, { url: 'https://eea.gd.gov.cn/fd2026.pdf', maxChars: 4000 });
    assert.match(folded.text, /\[第 1 页\]/);
    assert.match(folded.text, /383305/);
    assert.match(folded.text, /pageRange/);
  } finally {
    store.close();
  }
});

test('P1: auto search falls back cleanly across multiple configured search APIs (Bocha -> Exa)', async () => {
  const store = new LearningStore(':memory:');
  const creds = fakeCredentials();
  try {
    await updateResearchConfig(store, creds, { searchMode: 'auto', searchApiKey: { provider: 'bocha', apiKey: 'bocha-k' } });
    await updateResearchConfig(store, creds, { searchApiKey: { provider: 'exa', apiKey: 'exa-k' } });

    const tried = [];
    const fetchImpl = async (url) => {
      tried.push(url);
      if (url.includes('bochaai.com')) {
        return { ok: false, status: 503, text: async () => '{"error":"busy"}' };
      }
      if (url.includes('exa.ai')) {
        return {
          ok: true,
          status: 200,
          text: async () => JSON.stringify({
            results: [{ title: '广东教育考试院', url: 'https://eea.gd.gov.cn/notice', text: '2026 一分一段表' }],
          }),
        };
      }
      throw new Error(`unexpected url ${url}`);
    };

    const runtime = await resolveResearchRuntime({
      store,
      credentials: creds,
      get: () => ({ stream: async function* () {} }),
      job: { target: { provider: 'deepseek', model: 'deepseek-chat' } },
      defaultCall: async () => 'ok',
      fetchImpl,
    });
    const res = await runtime.search('广东 2026 春考 一分一段表');
    assert.equal(tried.length, 2);
    assert.ok(tried[0].includes('bochaai.com'), 'CJK query tries Bocha first');
    assert.ok(tried[1].includes('exa.ai'), 'falls back to Exa when Bocha fails');
    assert.equal(res.results.length, 1);
    assert.equal(res.results[0].url, 'https://eea.gd.gov.cn/notice');
  } finally {
    store.close();
  }
});

test('P1 + P2: Phase 0 clarification pauses vague topic, confirms, enforces comparison table, and appends cost footer', async () => {
  const store = new LearningStore(':memory:');
  try {
    const job = store.createResearchJob({ topic: '帮我看看春考', depth: 'quick', mode: 'comparison', sources: ['web'] });
    let validateFixes = 0;

    const fakeLlm = async (prompt, meta = {}) => {
      store.recordResearchUsage({
        jobId: job.id,
        stepKey: meta.stepKey ?? 'step',
        phase: meta.phase ?? '',
        provider: 'deepseek',
        model: 'deepseek-chat',
        inputTokens: 1000,
        outputTokens: 300,
        cacheReadTokens: 400,
        estimatedCostCny: 0.004,
      });
      if (prompt.system.includes('Phase 0 (Rephrase)')) {
        return JSON.stringify({ clear: false, questions: ['你关注哪个省份的春季高考？', '要对比哪两所院校或专业组？'] });
      }
      if (prompt.system.startsWith('You plan a deep-research')) {
        return JSON.stringify({ subtopics: [{ title: '两校投档对比', overview: '比较 2026 投档线' }] });
      }
      if (prompt.system.startsWith('You research one sub-topic')) {
        if (prompt.user.includes('(none yet)')) return JSON.stringify({ action: 'search', query: '广东春考 深圳职业技术大学 番禺职业技术学院 投档线' });
        return JSON.stringify({ action: 'finish', summary: '两校投档数据见 [CIT-block-1-turn-1-search-1]。' });
      }
      if (prompt.system.startsWith('From the research summaries')) return JSON.stringify({ claims: [] });
      if (prompt.system.startsWith('Review a research run for gaps')) return JSON.stringify({ gaps: [] });
      if (prompt.system.startsWith('Plan a research report')) {
        return JSON.stringify({ title: '广东春考两校对比', sections: [{ title: '投档对比', intent: '对比', blocks: ['B1'] }] });
      }
      if (prompt.system.startsWith('Write section')) {
        // Deliberately omit Markdown table to trigger validateReportOutput auto-fix!
        return '## 1. 投档对比\n\n深职大分数高于番职院 [CIT-block-1-turn-1-search-1]。';
      }
      if (prompt.system.startsWith('Write the opening summary')) {
        return '## 摘要\n\n深职大与番职院在投档分数线上存在明显梯度 [CIT-block-1-turn-1-search-1]。';
      }
      if (prompt.system.startsWith('Revise the draft below')) {
        validateFixes += 1;
        return '## 摘要\n\n| 维度 | 深职大 | 番职院 |\n| --- | --- | --- |\n| 2026 投档线 | 380 分 | 355 分 |\n\n数据来源 [CIT-block-1-turn-1-search-1]。';
      }
      throw new Error(`unexpected prompt: ${prompt.system.slice(0, 80)}`);
    };

    const tools = {
      search: async () => ({ results: [{ title: '省考试院公告', url: 'https://eea.gd.gov.cn/1', snippet: '深职大 380，番职院 355' }] }),
    };

    // First run pauses at Phase 0 clarification.
    const paused = await runResearch(store, job.id, { llm: fakeLlm, tools, clarify: true });
    assert.equal(paused.status, 'paused');
    assert.equal(paused.awaitingClarification, true);
    assert.equal(paused.clarification.questions.length, 2);

    // User answers clarification -> job resumes and completes.
    store.confirmResearchClarification({ id: job.id, answers: '广东春考，对比深职大和番职院' });
    const done = await runResearch(store, job.id, { llm: fakeLlm, tools, clarify: false });
    assert.equal(done.status, 'done');
    assert.equal(done.mode, 'comparison');
    assert.equal(validateFixes, 1, 'validateReportOutput triggered 1 targeted fix for missing comparison table');
    assert.equal(validateReportOutput(done.report, { mode: 'comparison' }).ok, true);
    assert.match(done.report, /\| 维度 \| 深职大 \| 番职院 \|/);
    assert.match(done.report, /本次研究（\d+ 次调用）：输入 [\d,]+ token（缓存命中 [\d,]+） \/ 输出 [\d,]+ token \/ 约 ¥[\d.]+ 元/);
    assert.ok(done.usage && done.usage.calls > 0 && done.usage.inputTokens > 0);
  } finally {
    store.close();
  }
});

test('P2: estimateResearchCostCny applies DeepSeek off-peak discount and callCustomModel reports usage', async () => {
  const peakMs = Date.UTC(2026, 5, 1, 6, 0, 0);    // 14:00 Beijing time (peak)
  const offPeakMs = Date.UTC(2026, 5, 1, 19, 0, 0); // 03:00 Beijing time (off-peak)
  const peak = estimateResearchCostCny({ provider: 'deepseek', model: 'deepseek-chat', inputTokens: 1_000_000, outputTokens: 1_000_000, atMs: peakMs });
  const offPeak = estimateResearchCostCny({ provider: 'deepseek', model: 'deepseek-chat', inputTokens: 1_000_000, outputTokens: 1_000_000, atMs: offPeakMs });
  assert.equal(Number(peak.toFixed(2)), 10.0);
  assert.equal(Number(offPeak.toFixed(2)), 5.0);

  let recorded = null;
  const fetchImpl = async () => ({
    ok: true,
    status: 200,
    text: async () => JSON.stringify({
      choices: [{ message: { content: 'hello' } }],
      usage: { prompt_tokens: 120, completion_tokens: 45, prompt_cache_hit_tokens: 30 },
    }),
  });
  const text = await callCustomModel(
    { id: 'ds', api: 'openai-completions', baseURL: 'https://api.deepseek.com/v1', model: 'deepseek-chat' },
    'sk-test',
    { system: 's', user: 'u' },
    undefined,
    fetchImpl,
    { onUsage: (u) => { recorded = u; } },
  );
  assert.equal(text, 'hello');
  assert.equal(recorded.inputTokens, 120);
  assert.equal(recorded.outputTokens, 45);
  assert.equal(recorded.cacheReadTokens, 30);
  assert.equal(recorded.estimated, false);
});

test('Flash uses the official rate card only on the official provider', () => {
  const usage = { provider: 'deepseek', model: 'deepseek-v4.1-flash', inputTokens: 2_000_000,
    cacheReadTokens: 1_000_000, outputTokens: 1_000_000 };
  assert.equal(estimateResearchCostCny({ ...usage, atMs: Date.UTC(2026, 11, 4, 2) }), 10.04);
  assert.equal(estimateResearchCostCny({ ...usage, atMs: Date.UTC(2026, 11, 5, 2) }), 5.02);
  assert.equal(estimateResearchCostCny({ ...usage, provider: 'custom:relay' }), null);
});

test('the custom API records reasoning usage even when the output length is exhausted', async () => {
  const usage = [];
  const fetchImpl = async () => ({
    ok: true, status: 200, text: async () => JSON.stringify({
      choices: [{ finish_reason: 'length', message: { content: '' } }],
      usage: { prompt_tokens: 120, completion_tokens: 2_500 },
    }),
  });
  await assert.rejects(callCustomModel(
    { id: 'relay', api: 'openai-completions', baseURL: 'https://example.test/v1', model: 'deepseek-v4.1-flash' },
    'test', { system: 's', user: 'u', maxTokens: 2_500 }, undefined, fetchImpl,
    { onUsage: (row) => usage.push(row) },
  ), { code: 'OUTPUT_LIMIT' });
  assert.equal(usage[0].outputTokens, 2_500);
  assert.equal(usage[0].pricingProvider, undefined);
});
