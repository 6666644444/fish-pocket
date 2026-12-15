// Full upstream HKUDS/DeepTutor agent tool suite for Firefly's Learning plugin:
// - learning_kb: SmartRetriever multi-query hybrid KB search, adjacent chunk reader, collections
// - learning_notebook: AI read/write/append notes + Anki-exportable flashcards
// - learning_memory: L1 activity trace recall (daysAgo), L2 categorized facts with evidence, L3 synthesis
// - learning_paper_search: live arXiv academic paper search (pure fetch, zero extra deps)
// - learning_mastery: DAG knowledge-point mastery path planner & progress tracker
// - learning_visualize: interactive SVG / Mermaid / Chart.js / HTML teaching artifact generator
import { defineTool } from '@deepseek-ai/dsh-tools';
import { appleQueryVectors } from './embed.mjs';
import { fuseRanks } from './kb.mjs';
import { LearningError, readyMasteryNodes } from './store.mjs';
import { plain } from './wire.mjs';

function decodeXml(str) {
  return String(str ?? '')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/\s+/g, ' ')
    .trim();
}

/** Query arXiv Atom API and parse structured paper entries without native XML dependencies. */
export async function searchArxiv(query, { maxResults = 5, fetchImpl = globalThis.fetch, signal } = {}) {
  const q = String(query ?? '').trim();
  if (!q) return { papers: [] };
  const limit = Math.max(1, Math.min(Number(maxResults) || 5, 10));
  const url = `https://export.arxiv.org/api/query?search_query=all:${encodeURIComponent(q)}&start=0&max_results=${limit}&sortBy=relevance`;
  const resp = await fetchImpl(url, {
    headers: { 'user-agent': 'Firefly-DeepTutor/1.0 (+https://github.com/HKUDS/DeepTutor)' },
    signal: signal ?? AbortSignal.timeout(15_000),
  });
  if (!resp.ok) throw new Error(`arXiv request failed (HTTP ${resp.status})`);
  const xml = await resp.text();
  const entries = [...xml.matchAll(/<entry>([\s\S]*?)<\/entry>/g)];
  const papers = entries.map((match) => {
    const block = match[1];
    const tag = (name) => decodeXml(block.match(new RegExp(`<${name}[^>]*>([\\s\\S]*?)<\\/${name}>`))?.[1] ?? '');
    const idUrl = tag('id');
    const arxivId = idUrl.replace(/^https?:\/\/arxiv\.org\/abs\//i, '').trim();
    const authors = [...block.matchAll(/<author>[\s\S]*?<name>([\s\S]*?)<\/name>[\s\S]*?<\/author>/g)]
      .map((m) => decodeXml(m[1]))
      .slice(0, 6);
    const pdfUrl = arxivId ? `https://arxiv.org/pdf/${arxivId}.pdf` : idUrl;
    return {
      arxivId,
      title: tag('title'),
      authors,
      published: tag('published').slice(0, 10),
      summary: tag('summary').slice(0, 900),
      url: idUrl,
      pdfUrl,
    };
  }).filter((p) => p.title);
  return { papers };
}

/** Multi-query SmartRetriever over the learning library's KB (FTS5/LIKE + Apple vectors + RRF). */
export async function smartSearchKnowledge(store, { query, queries, collectionId, documentIds, limit = 6, embedder,
  requireCurrentLibrary = () => {} } = {}) {
  const variants = [];
  if (typeof query === 'string' && query.trim()) variants.push(query.trim());
  if (Array.isArray(queries)) {
    for (const q of queries) {
      const s = String(q ?? '').trim();
      if (s && !variants.includes(s)) variants.push(s);
    }
  }
  const effective = variants.slice(0, 4);
  if (!effective.length) return { mode: 'none', queries: [], results: [] };

  // An explicit empty list means no documents. Let the store validate and
  // intersect both filters on each lookup, including after async embedding.
  if (Array.isArray(documentIds) && !documentIds.length) return { mode: 'none', queries: effective, results: [] };

  // Collect vectors before reading any excerpts: a deletion during another query's
  // await must not survive fusion. A scoped id can be reused by a different document.
  const scoped = embedder && store.getSettings().appleEmbedding
    ? store.knowledgeScopeRevisions({ documentIds, collectionId }) : null;
  const prepared = [];
  for (const q of effective) {
    let queryVectors;
    if (embedder && store.getSettings().appleEmbedding) {
      try { queryVectors = await appleQueryVectors(store, embedder, q); } catch { queryVectors = undefined; }
    }
    requireCurrentLibrary(store);
    prepared.push({ q, queryVectors });
  }

  const perQuery = [];
  const byChunk = new Map();
  let mode = 'none';
  for (const { q, queryVectors } of prepared) {
    const res = store.searchKnowledge({
      query: q.slice(0, 200),
      queryVectors: queryVectors?.length ? queryVectors : undefined,
      documentIds, collectionId,
      limit: Math.max(limit, 8),
    });
    if (res.mode === 'hybrid') mode = 'hybrid';
    else if (mode === 'none' && res.mode !== 'none') mode = res.mode;
    const hits = scoped ? res.results.filter(hit => scoped.get(hit.documentId) === hit.sourceRevision) : res.results;
    perQuery.push(hits.map((r) => r.chunkId));
    for (const hit of hits) {
      if (!byChunk.has(hit.chunkId)) byChunk.set(hit.chunkId, hit);
    }
  }

  const fused = fuseRanks(perQuery).slice(0, Math.max(1, Math.min(Number(limit) || 6, 15)));
  const results = fused
    .map(({ id, score }) => {
      const hit = byChunk.get(id);
      return hit ? { ...hit, score: Number(score.toFixed(6)) } : null;
    })
    .filter(Boolean);
  store.recordTrace({ surface: 'kb', kind: 'query', label: effective[0], payload: { hits: results.length, queries: effective.length } });
  return { mode, queries: effective, results };
}

export function kbTool(open, { embedder = null, requireCurrentLibrary } = {}) {
  // Legacy chunkId-only calls can refer to the last search in this session.
  // Keep at most one page of identities per live session, never the text.
  const lastSearch = new WeakMap();
  return defineTool({
    name: 'learning_kb',
    description: 'Search and read the learner\'s imported knowledge base (PDFs, textbooks, Markdown, DOCX, OCR scans). '
      + 'Use `search` with `query` (and optional `queries` variants for multi-angle SmartRetriever recall) to ground answers, '
      + 'explanations, solutions, and quizzes in the learner\'s own materials with citations. Use `read_chunk` to inspect full text '
      + 'and surrounding chunks, `list` to see available documents, and `collections` to see subject collections.',
    parameters: {
      action: { type: 'string', enum: ['search', 'read_chunk', 'list', 'collections'], required: true, description: 'what to do' },
      query: { type: 'string', description: 'search: primary search query' },
      queries: { type: 'array', items: { type: 'string' }, description: 'search: up to 3 extra rewritten query variants for higher recall' },
      collectionId: { type: 'number', description: 'search: limit to one KB collection id' },
      documentIds: { type: 'array', items: { type: 'number' }, description: 'search: limit to specific document ids' },
      chunkId: { type: 'number', description: 'read_chunk: chunk id from search results' },
      documentId: { type: 'number', description: 'read_chunk: document id from the same search result' },
      sourceRevision: { type: 'string', description: 'read_chunk: copy the source revision from the same search result; search again if changed' },
      contextChunks: { type: 'number', description: 'read_chunk: number of neighboring chunks before/after to include (0-2)' },
      limit: { type: 'number', description: 'search: max citations to return (1-15, default 6)' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{ type: 'text', text: renderKb(args.action, value) }],
    },
    execute: async (args, exec) => plain(await run(args, exec?.agent?.session)),
  });

  async function run(args, session) {
    const store = open();
    const scope = session ?? store;
    if (args.action === 'collections') return { collections: store.listCollections() };
    if (args.action === 'list') {
      const docs = store.listDocuments();
      return { documents: docs.map((d) => ({ id: d.id, title: d.title, kind: d.kind, chunkCount: d.chunkCount, collectionId: d.collectionId ?? null })) };
    }
    if (args.action === 'read_chunk') {
      const sourceRevision = args.sourceRevision === undefined
        ? lastSearch.get(scope)?.get(args.chunkId) : args.sourceRevision;
      if (!sourceRevision) throw new LearningError('conflict', 'search again to get the current knowledge source revision');
      const center = store.getChunk({ id: args.chunkId, documentId: args.documentId, sourceRevision });
      const radius = Math.max(0, Math.min(Number(args.contextChunks ?? 1) || 0, 2));
      const neighbors = store.db.prepare(
        'SELECT c.* FROM kb_chunks c JOIN kb_documents d ON d.id = c.document_id WHERE c.document_id = ? AND d.source_revision = ? AND c.ordinal BETWEEN ? AND ? ORDER BY c.ordinal',
      ).all(center.documentId, sourceRevision, Math.max(0, center.ordinal - radius), center.ordinal + radius)
        .map((r) => ({ chunkId: r.id, ordinal: r.ordinal, heading: r.heading || undefined, text: r.text }));
      if (!neighbors.length) throw new LearningError('conflict', 'the cited knowledge source has changed');
      return { documentTitle: center.documentTitle, chunkCount: center.chunkCount, chunks: neighbors };
    }
    const result = await smartSearchKnowledge(store, {
      query: args.query,
      queries: args.queries,
      collectionId: args.collectionId,
      documentIds: args.documentIds,
      limit: args.limit ?? 6,
      embedder,
      requireCurrentLibrary,
    });
    requireCurrentLibrary?.(store);
    lastSearch.set(scope, new Map(result.results.map(r => [r.chunkId, r.sourceRevision])));
    return result;
  }
}

function renderKb(action, value) {
  if (action === 'collections') {
    if (!value.collections.length) return 'No KB collections yet.';
    return value.collections.map((c) => `#${c.id} ${c.name} (${c.documentCount} docs)`).join('\n');
  }
  if (action === 'list') {
    if (!value.documents.length) return 'Knowledge base is empty.';
    return value.documents.map((d) => `#${d.id} 《${d.title}》 (${d.kind}, ${d.chunkCount} chunks)`).join('\n');
  }
  if (action === 'read_chunk') {
    return `《${value.documentTitle}》\n` + value.chunks.map((c) => `[Chunk ${c.ordinal + 1}/${value.chunkCount}${c.heading ? ` · ${c.heading}` : ''}]\n${c.text}`).join('\n---\n');
  }
  if (!value.results.length) return 'No matching passages found in the knowledge base.';
  return value.results.map((r, i) => `${i + 1}. ${r.label} (chunkId=${r.chunkId}, documentId=${r.documentId}, sourceRevision=${r.sourceRevision})\n${r.excerpt}`).join('\n\n');
}

export function notebookTool(open) {
  return defineTool({
    name: 'learning_notebook',
    description: 'Read, search, write, and co-edit the learner\'s structured Notebooks and Anki flashcards. '
      + 'Use this when the learner wants study notes saved, a concept summarized into their notebook, '
      + 'evidence recorded, or flashcards generated for Anki export.',
    parameters: {
      action: {
        type: 'string',
        enum: ['list_notebooks', 'create_notebook', 'list_notes', 'search_notes', 'read_note', 'write_note', 'append_note', 'save_flashcard', 'export_anki'],
        required: true,
        description: 'notebook operation',
      },
      notebookId: { type: 'number', description: 'notebook id' },
      noteId: { type: 'number', description: 'note id' },
      title: { type: 'string', description: 'notebook or note title' },
      body: { type: 'string', description: 'Markdown note content or appended section' },
      query: { type: 'string', description: 'search_notes query' },
      front: { type: 'string', description: 'save_flashcard: question/front side' },
      back: { type: 'string', description: 'save_flashcard: answer/back side' },
      tags: { type: 'string', description: 'save_flashcard: space-separated Anki tags' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{ type: 'text', text: renderNotebook(args.action, value) }],
    },
    execute: async (args) => plain(run(args)),
  });

  function run(args) {
    const store = open();
    switch (args.action) {
      case 'list_notebooks': return { notebooks: store.listNotebooks() };
      case 'create_notebook': return { notebook: store.createNotebook({ title: args.title }) };
      case 'list_notes': return { notes: store.listNotes({ notebookId: args.notebookId, limit: 50 }) };
      case 'search_notes': return store.searchNotes({ query: args.query ?? '', notebookId: args.notebookId, limit: 20 });
      case 'read_note': return { note: store.getNote({ id: args.noteId }) };
      case 'write_note': {
        const note = args.noteId
          ? store.updateNote({ id: args.noteId, title: args.title, body: args.body })
          : store.createNote({ notebookId: args.notebookId, title: args.title ?? '', body: args.body ?? '' });
        store.recordTrace({ surface: 'notebook', kind: 'write', label: note.title || `Note #${note.id}`, payload: { noteId: note.id, notebookId: note.notebookId } });
        return { note };
      }
      case 'append_note': {
        const current = store.getNote({ id: args.noteId });
        const merged = [current.body.trimEnd(), String(args.body ?? '').trim()].filter(Boolean).join('\n\n');
        const note = store.updateNote({ id: args.noteId, body: merged });
        store.recordTrace({ surface: 'notebook', kind: 'append', label: note.title || `Note #${note.id}`, payload: { noteId: note.id } });
        return { note };
      }
      case 'save_flashcard': {
        const card = store.createFlashcard({
          notebookId: args.notebookId, noteId: args.noteId ?? null,
          front: args.front, back: args.back, tags: args.tags ?? '',
        });
        return { flashcard: card };
      }
      case 'export_anki': return store.exportAnki({ notebookId: args.notebookId });
      default: throw new Error(`unknown notebook action ${args.action}`);
    }
  }
}

function renderNotebook(action, value) {
  if (action === 'list_notebooks') {
    return value.notebooks.length
      ? value.notebooks.map((b) => `#${b.id} ${b.title} (${b.noteCount} notes)`).join('\n')
      : 'No notebooks yet. Create one with create_notebook.';
  }
  if (action === 'list_notes') {
    return value.notes.length
      ? value.notes.map((n) => `#${n.id} ${n.title || '(untitled)'}`).join('\n')
      : 'No notes in this notebook.';
  }
  if (action === 'search_notes') {
    return value.results.length
      ? value.results.map((r) => `#${r.id} ${r.title}: ${r.excerpt}`).join('\n')
      : 'No matching notes.';
  }
  if (action === 'read_note') return `# ${value.note.title}\n\n${value.note.body}`;
  if (action === 'write_note' || action === 'append_note') return `Saved note #${value.note.id} "${value.note.title}".`;
  if (action === 'save_flashcard') return `Saved flashcard #${value.flashcard.id} (exportable to Anki).`;
  if (action === 'export_anki') return `Exported ${value.count} flashcards for deck ${value.deck}.`;
  return `Created notebook #${value.notebook.id} "${value.notebook.title}".`;
}

export function memoryTool(open) {
  return defineTool({
    name: 'learning_memory',
    description: 'DeepTutor L1/L2/L3 auditable learning memory. '
      + '`read` inspects saved L2 learner facts (level, weak spots, goals, preferences) and the latest L3 synthesis; '
      + '`recent_activity` reads L1 activity traces with daysAgo stamps across KB, quizzes, research, and mastery paths; '
      + '`write` records a new evidence-backed L2 learning fact (only concrete, reusable observations — never guesses); '
      + '`synthesize` saves an L3 meta-synthesis summarizing strengths, gaps, and next study plan.',
    parameters: {
      action: { type: 'string', enum: ['read', 'write', 'recent_activity', 'synthesize'], required: true, description: 'memory action' },
      content: { type: 'string', description: 'write: concise L2 memory statement' },
      category: { type: 'string', description: 'write: goal | weakness | mastery | preference | background | general' },
      confidence: { type: 'number', description: 'write: confidence 0.0-1.0 (default 0.8)' },
      evidence: { type: 'array', items: { type: 'string' }, description: 'write: concrete evidence references supporting this fact' },
      days: { type: 'number', description: 'recent_activity: lookback window in days (default 14)' },
      summary: { type: 'string', description: 'synthesize: L3 learner profile summary' },
      strengths: { type: 'array', items: { type: 'string' }, description: 'synthesize: confirmed strengths' },
      gaps: { type: 'array', items: { type: 'string' }, description: 'synthesize: knowledge gaps to target' },
      plan: { type: 'array', items: { type: 'string' }, description: 'synthesize: actionable next steps' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{ type: 'text', text: renderMemory(args.action, value) }],
    },
    execute: async (args) => plain(run(args)),
  });

  function run(args) {
    const store = open();
    if (args.action === 'read') {
      return {
        memories: store.listMemories({ limit: 50 }),
        synthesis: store.latestSynthesis(),
      };
    }
    if (args.action === 'recent_activity') {
      return { traces: store.recentTraces({ days: args.days ?? 14, limit: 40 }) };
    }
    if (args.action === 'synthesize') {
      const traceCount = store.recentTraces({ days: 30, limit: 100 }).length;
      return {
        synthesis: store.saveSynthesis({
          summary: args.summary,
          strengths: args.strengths ?? [],
          gaps: args.gaps ?? [],
          plan: args.plan ?? [],
          traceCount,
        }),
      };
    }
    const mem = store.createMemory({
      content: args.content,
      source: 'agent',
      tier: 'L2',
      category: args.category ?? 'general',
      confidence: args.confidence ?? 0.8,
      evidence: args.evidence ?? [],
    });
    return { memory: mem };
  }
}

function renderMemory(action, value) {
  if (action === 'write') return `Recorded L2 memory #${value.memory.id} [${value.memory.category}]: ${value.memory.content}`;
  if (action === 'synthesize') return `Saved L3 learner synthesis #${value.synthesis.id}.`;
  if (action === 'recent_activity') {
    if (!value.traces.length) return 'No recent learning traces.';
    return value.traces.map((t) => `[${t.daysAgo}d ago · ${t.surface}/${t.kind}] ${t.label}`).join('\n');
  }
  const lines = [];
  if (value.synthesis) lines.push(`## L3 Profile\n${value.synthesis.summary}`);
  if (value.memories.length) {
    lines.push('## L2 Facts\n' + value.memories.map((m) => `- #${m.id} [${m.category || 'general'}] ${m.content}`).join('\n'));
  }
  return lines.join('\n\n') || 'No learning memory recorded yet.';
}

export function paperSearchTool({ fetchImpl, authorize } = {}) {
  return defineTool({
    name: 'learning_paper_search',
    description: 'Search academic preprints and papers on arXiv (title, authors, publication date, abstract, PDF link). '
      + 'Use this for literature review, scientific/math/CS study, and academic citations.',
    parameters: {
      query: { type: 'string', required: true, description: 'search keywords or title/author query (English works best on arXiv)' },
      maxResults: { type: 'number', description: 'number of papers to return (1-10, default 5)' },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => [{
        type: 'text',
        text: value.papers.length
          ? value.papers.map((p, i) => `${i + 1}. ${p.title} (${p.published}) [${p.arxivId}]\n   Authors: ${p.authors.join(', ')}\n   PDF: ${p.pdfUrl}\n   Abstract: ${p.summary}`).join('\n\n')
          : 'No matching arXiv papers found.',
      }],
    },
    execute: async (args, exec) => {
      const grant = authorize?.(exec);
      if (!grant) throw new LearningError('conflict', 'online paper search is not authorized for this turn');
      const signal = AbortSignal.any([grant, exec?.signal, AbortSignal.timeout(15_000)].filter(Boolean));
      signal.throwIfAborted();
      const result = await searchArxiv(args.query, { maxResults: args.maxResults, fetchImpl, signal });
      signal.throwIfAborted(); // A late response cannot survive revocation followed by re-enabling.
      return plain(result);
    },
  });
}

export function masteryTool(open) {
  return defineTool({
    name: 'learning_mastery',
    description: 'Manage Mastery Paths (structured knowledge-point DAGs with prerequisites, mastery scores, and evidence). '
      + 'Use `create_path` to decompose a learning goal into ordered nodes with prerequisites; '
      + '`get_path` / `next_node` to pick the next unlocked concept to teach; '
      + '`update_node` to record learning progress. Mastering an unlocked node requires a positive masteryScore and concrete learner evidence.',
    parameters: {
      action: { type: 'string', enum: ['create_path', 'list_paths', 'get_path', 'update_node', 'next_node'], required: true, description: 'mastery path operation' },
      pathId: { type: 'number', description: 'path id' },
      title: { type: 'string', description: 'create_path: path title' },
      goal: { type: 'string', description: 'create_path: overall learning goal' },
      nodes: {
        type: 'array',
        description: 'create_path: ordered knowledge nodes (1-based ordinal prerequisites)',
        items: {
          type: 'object',
          additionalProperties: false,
          properties: {
            title: { type: 'string', required: true },
            description: { type: 'string' },
            prerequisites: { type: 'array', items: { type: 'number' } },
          },
        },
      },
      ordinal: { type: 'number', description: 'update_node: 1-based node ordinal' },
      status: { type: 'string', enum: ['locked', 'available', 'learning', 'mastered'], description: 'update_node: new status' },
      masteryScore: { type: 'number', description: 'update_node: mastery score 0.0-1.0' },
      evidence: { type: 'string', description: 'update_node: evidence observed from the learner' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{ type: 'text', text: renderMastery(args.action, value) }],
    },
    execute: async (args) => plain(run(args)),
  });

  function run(args) {
    const store = open();
    if (args.action === 'list_paths') return { paths: store.listMasteryPaths() };
    if (args.action === 'create_path') return { path: store.createMasteryPath({ title: args.title, goal: args.goal ?? '', nodes: args.nodes ?? [] }) };
    if (args.action === 'get_path') return { path: store.getMasteryPath({ id: args.pathId }) };
    if (args.action === 'update_node') {
      if (args.status === 'mastered' && (!Number.isFinite(args.masteryScore) || typeof args.evidence !== 'string' || !args.evidence.trim())) {
        throw new LearningError('invalid', 'provide a score and observed evidence before marking mastery');
      }
      return {
        path: store.updateMasteryNode({
          pathId: args.pathId, ordinal: args.ordinal,
          status: args.status, masteryScore: args.masteryScore, evidence: args.evidence,
        }),
      };
    }
    const p = store.getMasteryPath({ id: args.pathId });
    const ready = readyMasteryNodes(p.nodes);
    const next = p.nodes.find((n) => n.status === 'learning' && ready.has(n.ordinal))
      ?? p.nodes.find((n) => n.status === 'available' && ready.has(n.ordinal)) ?? null;
    return { pathId: p.id, title: p.title, masteredNodes: p.masteredNodes, totalNodes: p.totalNodes, nextNode: next };
  }
}

function renderMastery(action, value) {
  if (action === 'list_paths') {
    return value.paths.length
      ? value.paths.map((p) => `#${p.id} ${p.title} (${p.masteredNodes}/${p.totalNodes} mastered, ${p.status})`).join('\n')
      : 'No mastery paths yet.';
  }
  if (action === 'next_node') {
    if (!value.nextNode && value.masteredNodes !== value.totalNodes) return 'No node is currently unlocked. Review prerequisites before continuing.';
    if (!value.nextNode) return `Mastery path #${value.pathId} "${value.title}" is complete (${value.masteredNodes}/${value.totalNodes}).`;
    return `Next node in "${value.title}": #${value.nextNode.ordinal} ${value.nextNode.title} [${value.nextNode.status}] — ${value.nextNode.description}`;
  }
  const p = value.path;
  return `Path #${p.id} "${p.title}" (${p.masteredNodes}/${p.totalNodes})\n`
    + p.nodes.map((n) => `  ${n.ordinal}. [${n.status}] ${n.title}${n.prerequisites.length ? ` (prereq: ${n.prerequisites.join(',')})` : ''}`).join('\n');
}

export function visualizeTool(open) {
  return defineTool({
    name: 'learning_visualize',
    description: 'Create and save an interactive visual teaching artifact (self-contained HTML/Canvas/JS, SVG diagram, '
      + 'Mermaid diagram, or Chart.js JSON) that the learner can open and interact with inside the app\'s native WebView. '
      + 'Prefer self-contained HTML+SVG+JS without external CDN dependencies so it renders instantly offline on iOS.',
    parameters: {
      action: { type: 'string', enum: ['create', 'list', 'get'], required: true, description: 'visual artifact action' },
      title: { type: 'string', description: 'create: clear title of the visualization' },
      kind: { type: 'string', enum: ['html', 'svg', 'mermaid', 'chart'], description: 'create: artifact format (html recommended for interactive sliders/animations)' },
      code: { type: 'string', description: 'create: complete self-contained source code' },
      summary: { type: 'string', description: 'create: 1-2 sentence explanation of what to explore' },
      id: { type: 'number', description: 'get: visual id' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{
        type: 'text',
        text: args.action === 'create'
          ? `Saved interactive visualization #${value.visual.id} "${value.visual.title}" (${value.visual.kind}). Tell the learner they can open it anytime under 学习 → 交互可视化.`
          : args.action === 'list'
            ? (value.visuals.length ? value.visuals.map((v) => `#${v.id} [${v.kind}] ${v.title}`).join('\n') : 'No visualizations yet.')
            : `#${value.visual.id} ${value.visual.title} (${value.visual.kind})`,
      }],
    },
    execute: async (args, exec) => plain(run(args, exec)),
  });

  function run(args, exec) {
    const store = open();
    if (args.action === 'list') return { visuals: store.listVisuals({ limit: 30 }) };
    if (args.action === 'get') return { visual: store.getVisual({ id: args.id }) };
    const sessionId = typeof exec?.agent?.session?.id === 'string' ? exec.agent.session.id : null;
    return { visual: store.saveVisual({ sessionId, title: args.title, kind: args.kind, code: args.code, summary: args.summary ?? '' }) };
  }
}
