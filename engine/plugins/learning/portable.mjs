// Export, backup and deletion of learning data (M6). Everything here touches only
// `$DSH_HOME/learning/` (the library, its WAL, `exports/`, `backups/`): never DSH's own files,
// ds-bot's data, sessions or the user's skills.
//
// - Export: a folder with notes as Markdown (one folder per notebook) and the rest as JSON
//   (data.json), plus research reports as Markdown, written under learning/exports/ for the
//   app to share or save to Files. data.json can be imported into an empty library again.
// - Backup: a consistent copy of the library file (VACUUM INTO) under learning/backups/.
//   Restore checks the copy's application_id and schema version before anything is replaced,
//   and keeps the current library as a backup first.
// - Delete: removes learning/ whole, after which the library opens empty.
import fs from 'node:fs';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { APPLICATION_ID, LearningError, LearningStore, LIMITS, SCHEMA_VERSION, explicitOptOuts, readyMasteryNodes } from './store.mjs';
import { SM2_RATINGS } from './quiz.mjs';

export const EXPORT_FORMAT = 'dsh-learning-export';
export const EXPORT_VERSION = 3;

/** `YYYY-MM-DD-HH-mm-ss` the app sends: the phone's own clock and time zone. */
export const LOCAL_STAMP = /^\d{4}-\d{2}-\d{2}-\d{2}-\d{2}-\d{2}$/;

/**
 * The time in a file name: the app's local time when it sent one (the engine on iOS may not
 * know the time zone), else UTC, both as `YYYY-MM-DD-HH-mm-ss`.
 */
export function stamp(now, local) {
  if (typeof local === 'string' && LOCAL_STAMP.test(local)) return local;
  return new Date(now).toISOString().replace(/\..+$/, '').replace(/[T:]/g, '-');
}

/** A file or folder name from a title: no path separators or reserved characters, not empty. */
export function safeName(title, fallback = 'untitled') {
  const name = String(title ?? '').normalize('NFC').replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').replace(/\s+/g, ' ').trim().replace(/^\.+/, '')
    .slice(0, 80).replace(/[\uD800-\uDBFF]$/, '');
  return name || fallback;
}

function unique(name, used) {
  let candidate = name;
  for (let n = 2; used.has(candidate.toLowerCase()); n += 1) candidate = `${name} (${n})`;
  used.add(candidate.toLowerCase());
  return candidate;
}

/** A document's text again, from its overlapping chunks (each chunk is text.slice(start, end)). */
export function documentText(chunks) {
  let text = '';
  for (const chunk of [...chunks].sort((a, b) => a.start - b.start)) {
    if (chunk.end <= text.length) continue;
    text += chunk.text.slice(Math.max(0, text.length - chunk.start));
  }
  return text;
}

// Format 3 preserves review history and the learning objects linked to notes.
// References are positions in this export, never source database row IDs.
function checkStudy(ok, field) {
  if (!ok) throw new LearningError('invalid', `Invalid learning data (${field}). Keep the source and use a full database backup.`);
}
const validIndex = (n, rows) => Number.isSafeInteger(n) && n >= 0 && n < rows.length;
const validText = (s, size) => typeof s === 'string' && [...s].length <= size;
const validReview = r => Number.isFinite(r.ease) && r.ease >= 1.3 && r.ease <= 3 &&
  Number.isFinite(r.intervalDays) && r.intervalDays > 0 && r.intervalDays <= 365;

function readPathField(raw, field) {
  // Do not echo snippets from a malformed private evidence list in a diagnostic.
  try { return JSON.parse(raw); } catch { throw new LearningError('invalid', 'Unreadable mastery ' + field); }
}

function dumpPaths(db, includeEvidence) {
  const byPath = db.prepare('SELECT * FROM mastery_nodes WHERE path_id = ? ORDER BY ordinal');
  return db.prepare('SELECT * FROM mastery_paths ORDER BY id').all().map(p => ({
    title: p.title, goal: p.goal, status: p.status, createdAt: p.created_at, updatedAt: p.updated_at,
    nodes: byPath.all(p.id).map(n => ({
      ordinal: n.ordinal, title: n.title, description: n.description, status: n.status,
      prerequisites: readPathField(n.prerequisites_json, 'prerequisites'),
      masteryScore: n.mastery_score, updatedAt: n.updated_at,
      ...(includeEvidence ? { evidence: readPathField(n.evidence_json, 'evidence') } : {}),
    })),
  }));
}

function checkStudyData(data) {
  if (data.version < 3) return;
  checkStudy(typeof data.includesMemoryEvidence === 'boolean', 'evidence choice');
  for (const key of ['notebooks', 'notes', 'questions', 'attempts', 'mistakes', 'reviewEvents', 'masteryPaths', 'flashcards']) {
    checkStudy(Array.isArray(data[key]), key);
  }
  for (const note of data.notes) checkStudy(validIndex(note?.notebook, data.notebooks), 'note reference');
  for (const card of data.flashcards) {
    checkStudy(validIndex(card?.notebook, data.notebooks) &&
      (card.note === null || (validIndex(card.note, data.notes) && data.notes[card.note].notebook === card.notebook)) &&
      validText(card.front, 2000) && card.front.trim() && validText(card.back, 4000) && card.back.trim() &&
      validText(card.tags, 200) && Number.isSafeInteger(card.createdAt), 'flashcard');
  }
  for (const p of data.masteryPaths) {
    checkStudy(validText(p?.title, 200) && p.title.trim() && validText(p.goal, 1000) &&
      ['active', 'completed', 'archived'].includes(p.status) && Number.isSafeInteger(p.createdAt) &&
      Number.isSafeInteger(p.updatedAt) && Array.isArray(p.nodes) && p.nodes.length >= 1 && p.nodes.length <= 40, 'mastery path');
    for (const [i, n] of p.nodes.entries()) {
      checkStudy(n?.ordinal === i + 1 && validText(n.title, 200) && validText(n.description, 1000) &&
        Array.isArray(n.prerequisites) && n.prerequisites.length < p.nodes.length &&
        new Set(n.prerequisites).size === n.prerequisites.length &&
        ['available', 'locked', 'learning', 'mastered'].includes(n.status) &&
        Number.isFinite(n.masteryScore) && n.masteryScore >= 0 && n.masteryScore <= 1 &&
        (n.status !== 'mastered' || n.masteryScore > 0) && Number.isSafeInteger(n.updatedAt) &&
        Object.hasOwn(n, 'evidence') === data.includesMemoryEvidence &&
        (!data.includesMemoryEvidence || (Array.isArray(n.evidence) && n.evidence.length <= 20 &&
          n.evidence.every(line => validText(line, 300)))), 'mastery node');
    }
    checkStudy(readyMasteryNodes(p.nodes, { validateGraph: true }).size === p.nodes.length &&
      (p.status !== 'completed' || p.nodes.every(n => n.status === 'mastered')), 'mastery prerequisites');
  }
  for (const q of data.questions) {
    checkStudy(['easy', 'medium', 'hard'].includes(q?.difficulty) && validText(q.knowledgePoint, 100), 'question metadata');
  }
  for (const attempt of data.attempts) checkStudy(validIndex(attempt?.question, data.questions), 'attempt reference');
  const seen = new Set();
  for (const m of data.mistakes) {
    checkStudy(validIndex(m?.question, data.questions) && !seen.has(m.question) && validReview(m) &&
      [m.streak, m.lapses, m.reviewCount].every(v => Number.isSafeInteger(v) && v >= 0) &&
      (m.lastRating === '' || SM2_RATINGS.includes(m.lastRating)) &&
      [m.addedAt, m.updatedAt].every(Number.isSafeInteger) && (m.dueAt === null || Number.isSafeInteger(m.dueAt)), 'mistake');
    seen.add(m.question);
  }
  for (const e of data.reviewEvents) {
    checkStudy(validIndex(e?.question, data.questions) && validReview(e) && SM2_RATINGS.includes(e.rating) &&
      Number.isSafeInteger(e.createdAt) && Number.isSafeInteger(e.dueAt), 'review event');
  }
}

function importStudyRecords(db, data, books, notes, questions) {
  const card = db.prepare('INSERT INTO note_flashcards(notebook_id, note_id, front, back, tags, created_at) VALUES (?, ?, ?, ?, ?, ?)');
  for (const c of data.flashcards) {
    card.run(books[c.notebook], c.note === null ? null : notes[c.note], c.front, c.back, c.tags, c.createdAt);
  }
  const path = db.prepare('INSERT INTO mastery_paths(title, goal, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?)');
  const node = db.prepare(`INSERT INTO mastery_nodes(path_id, ordinal, title, description, prerequisites_json,
    status, mastery_score, evidence_json, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`);
  for (const p of data.masteryPaths) {
    const id = path.run(p.title, p.goal, p.status, p.createdAt, p.updatedAt).lastInsertRowid;
    for (const n of p.nodes) {
      node.run(id, n.ordinal, n.title, n.description, JSON.stringify(n.prerequisites), n.status,
        n.masteryScore, JSON.stringify(n.evidence ?? []), n.updatedAt);
    }
  }
  const event = db.prepare(`INSERT INTO quiz_review_events(question_id, rating, ease, interval_days, due_at, created_at)
    VALUES (?, ?, ?, ?, ?, ?)`);
  for (const e of data.reviewEvents) event.run(questions[e.question], e.rating, e.ease, e.intervalDays, e.dueAt, e.createdAt);
}

function validMemoryEvidence(value) {
  return Array.isArray(value) && value.length <= LIMITS.memoryEvidence &&
    value.every((item) => typeof item === 'string' && item.length <= LIMITS.memoryEvidenceLength);
}

function readMemoryEvidence(raw, index) {
  // JSON.parse errors can quote the private text. Reject before replacing any export folder.
  let evidence;
  try { evidence = JSON.parse(raw); } catch { /* report the record only */ }
  if (!validMemoryEvidence(evidence)) {
    throw new LearningError('invalid', `memories[${index}].evidence is unreadable. No export created; keep a database backup.`);
  }
  return evidence;
}

/**
 * Portable learning records as plain data, ids replaced by references within the dump, so
 * two libraries holding the same learning data dump the same.
 */
export function dumpLibrary(store, { includeMemoryEvidence } = {}) {
  // Evidence labels are free text, sometimes direct quotes. Legacy callers never opted in.
  const includesMemoryEvidence = includeMemoryEvidence === true;
  const db = store.db;
  const notebooks = db.prepare('SELECT * FROM notebooks ORDER BY created_at, id').all();
  const notes = db.prepare('SELECT * FROM notes ORDER BY created_at, id').all();
  const book = new Map(notebooks.map((b, i) => [b.id, i]));
  const note = new Map(notes.map((n, i) => [n.id, i]));
  const docs = db.prepare('SELECT * FROM kb_documents ORDER BY created_at, id').all();
  const collections = db.prepare('SELECT * FROM kb_collections ORDER BY created_at, id').all();
  const collectionIndex = new Map(collections.map((row, i) => [row.id, i]));
  const chunks = db.prepare('SELECT document_id, start, end, text, page_start, page_end FROM kb_chunks ORDER BY document_id, ordinal').all();
  const questions = db.prepare('SELECT * FROM quiz_questions ORDER BY created_at, id').all();
  const q = new Map(questions.map((row, i) => [row.id, i]));
  const jobs = db.prepare('SELECT * FROM research_jobs ORDER BY created_at, id').all();
  const settings = store.getSettings();
  const data = {
    format: EXPORT_FORMAT,
    version: EXPORT_VERSION,
    schemaVersion: store.version,
    includesMemoryEvidence,
    settings,
    notebooks: notebooks.map((b) => ({ title: b.title, createdAt: b.created_at, updatedAt: b.updated_at })),
    notes: notes.map((n) => ({ notebook: book.get(n.notebook_id), title: n.title, body: n.body, createdAt: n.created_at, updatedAt: n.updated_at })),
    flashcards: db.prepare('SELECT * FROM note_flashcards ORDER BY id').all().map(c => ({
      notebook: book.get(c.notebook_id), note: c.note_id === null ? null : note.get(c.note_id),
      front: c.front, back: c.back, tags: c.tags, createdAt: c.created_at,
    })),
    masteryPaths: dumpPaths(db, includesMemoryEvidence),
    // Import assigns new ids. Keep their relative order: id breaks ties in memory selection,
    // even when the device clock moved backwards between two inserts.
    memories: db.prepare('SELECT * FROM memories ORDER BY id').all().map((m, i) => ({
      content: m.content, source: m.source, createdAt: m.created_at, updatedAt: m.updated_at,
      tier: m.tier, category: m.category, confidence: m.confidence,
      ...(includesMemoryEvidence ? { evidence: readMemoryEvidence(m.evidence_json, i) } : {}),
    })),
    sessionModes: db.prepare('SELECT * FROM session_modes ORDER BY session_id').all()
      .map((s) => ({ sessionId: s.session_id, mode: s.mode, updatedAt: s.updated_at, endedAt: s.ended_at ?? null, hidden: Boolean(s.hidden) })),
    // Learning modes of Bots and groups (schema 8); which Session was told what is not kept.
    learningOwners: db.prepare('SELECT * FROM learning_owners ORDER BY kind, id').all()
      .map((o) => ({ kind: o.kind, id: o.id, mode: o.mode, updatedAt: o.updated_at, endedAt: o.ended_at ?? null, hidden: Boolean(o.hidden) })),
    collections: collections.map((row) => ({
      name: row.name, description: row.description, createdAt: row.created_at, updatedAt: row.updated_at,
    })),
    documents: docs.map((d) => {
      const own = chunks.filter((c) => c.document_id === d.id);
      const ranges = new Map();
      for (const chunk of own) {
        if (chunk.page_start == null) continue;
        const key = `${chunk.page_start}:${chunk.page_end}`;
        const group = ranges.get(key) ?? [];
        group.push(chunk);
        ranges.set(key, group);
      }
      const sections = [...ranges.values()].map((group) => {
        const { start: origin, page_start: pageStart, page_end: pageEnd } = group[0];
        return { pageStart, pageEnd, text: documentText(group.map((chunk) => ({
          ...chunk, start: chunk.start - origin, end: chunk.end - origin,
        }))) };
      });
      return {
        title: d.title, kind: d.kind, sourceName: d.source_name, createdAt: d.created_at,
        collection: collectionIndex.get(d.collection_id) ?? null,
        text: sections.length ? sections.map((section) => section.text).join('\n\n') : documentText(own),
        ...(d.parser || sections.length ? { parser: d.parser, sections } : {}),
      };
    }),
    questions: questions.map((row) => ({
      kind: row.kind, prompt: row.prompt, options: JSON.parse(row.options), answer: row.answer, explanation: row.explanation,
      topic: row.topic, source: row.source, sessionId: row.session_id ?? null, createdAt: row.created_at,
      difficulty: row.difficulty, knowledgePoint: row.knowledge_point,
      ...(row.source_ref ? { sourceRef: row.source_ref } : {}),
    })),
    attempts: db.prepare('SELECT * FROM quiz_attempts ORDER BY created_at, id').all().map((a) => ({
      question: q.get(a.question_id), answer: a.answer, verdict: a.verdict, score: a.score, gradedBy: a.graded_by, createdAt: a.created_at,
    })),
    mistakes: db.prepare('SELECT * FROM quiz_mistakes ORDER BY added_at, question_id').all().map(m => ({
      question: q.get(m.question_id), streak: m.streak, addedAt: m.added_at, updatedAt: m.updated_at, dueAt: m.due_at ?? null,
      ease: m.ease, intervalDays: m.interval_days, lapses: m.lapses, reviewCount: m.review_count, lastRating: m.last_rating,
    })),
    reviewEvents: db.prepare('SELECT * FROM quiz_review_events ORDER BY id').all().map(e => ({
      question: q.get(e.question_id), rating: e.rating, ease: e.ease, intervalDays: e.interval_days, dueAt: e.due_at, createdAt: e.created_at,
    })),
    // Compatibility with D55–D57 exports. The app no longer uses these records in chat.
    companionEpisodes: db.prepare('SELECT * FROM companion_episodes ORDER BY happened_at, id').all().map((e) => ({
      botId: e.bot_id, text: e.text, cues: JSON.parse(e.cues), importance: e.importance, emotion: e.emotion, mood: e.mood, key: e.fact_key,
      followUp: e.follow_up, happenedAt: e.happened_at, createdAt: e.created_at, recalls: e.recalls, hidden: Boolean(e.hidden), superseded: e.superseded_by !== null, scope: e.scope ?? 'dm',
    })),
    companionTraits: db.prepare('SELECT * FROM companion_traits ORDER BY bot_id, key').all().map((t) => ({
      botId: t.bot_id, key: t.key, text: t.text, evidence: t.evidence, days: JSON.parse(t.days), firstSeen: t.first_seen, lastSeen: t.last_seen, refuted: Boolean(t.refuted),
    })),
    companionMoods: db.prepare('SELECT * FROM companion_moods ORDER BY at, id').all().map((m) => ({ botId: m.bot_id, word: m.word, valence: m.valence, at: m.at })),
    research: jobs.map((j) => ({
      topic: j.topic, depth: j.depth, sources: JSON.parse(j.sources), status: j.status, report: j.report ?? null, error: j.error ?? null,
      createdAt: j.created_at, updatedAt: j.updated_at,
      claims: db.prepare('SELECT claim, status, note, citations FROM research_claims WHERE job_id = ? ORDER BY rowid').all(j.id)
        .map((c) => ({ claim: c.claim, status: c.status, note: c.note, citations: JSON.parse(c.citations) })),
      citations: db.prepare('SELECT cit_id, tool, query, title, url, label, excerpt, note FROM research_citations WHERE job_id = ? ORDER BY rowid').all(j.id)
        .map((c) => ({ id: c.cit_id, tool: c.tool, query: c.query, title: c.title, url: c.url ?? null, label: c.label ?? null, excerpt: c.excerpt, note: c.note ?? null })),
    })),
  };
  checkStudyData(data);
  return data;
}

const TABLES = ['research_claims', 'research_citations', 'research_steps', 'research_blocks', 'research_jobs',
  'research_usage', 'quiz_mistakes', 'quiz_attempts', 'quiz_questions', 'quiz_review_events', 'kb_vectors',
  'kb_chunks', 'kb_documents', 'kb_collections', 'kb_pdf_sources',
  'learning_owner_sessions', 'learning_owners', 'session_modes', 'notes', 'notebooks', 'note_flashcards',
  'memories', 'memory_traces', 'memory_syntheses', 'mastery_paths', 'mastery_nodes', 'learning_visuals',
  'companion_episodes', 'companion_traits', 'companion_moods', 'companion_reaches', 'companion_cursors'];

/** Whether the library holds any learning data (settings do not count). */
export function isEmpty(store) {
  return TABLES.every((table) => store.db.prepare(`SELECT 1 FROM ${table} LIMIT 1`).get() === undefined);
}

// Both v1 and v2 wrote the source, but older exports omitted the other metadata.
// Never promote a missing source to 'user' or give an old agent inference new certainty.
function importMemories(db, records, includesMemoryEvidence) {
  if (records === undefined && includesMemoryEvidence === undefined) return;
  if (!Array.isArray(records) || (includesMemoryEvidence !== undefined && typeof includesMemoryEvidence !== 'boolean')) {
    throw new LearningError('invalid', 'invalid learning memory list or evidence scope');
  }
  const insert = db.prepare(
    'INSERT INTO memories(content, source, tier, category, confidence, evidence_json, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
  );
  for (const [i, record] of records.entries()) {
    const { content, source, createdAt, updatedAt, tier = 'L2', category = 'general',
      confidence = source === 'agent' ? 0 : 0.8, evidence = [] } = record ?? {};
    if (source !== 'user' && source !== 'agent') {
      throw new LearningError('invalid', `memories[${i}].source is missing or unknown. Nothing imported; keep the original and retry with a verified copy.`);
    }
    if ((includesMemoryEvidence !== undefined && Object.hasOwn(record, 'evidence') !== includesMemoryEvidence) ||
        typeof content !== 'string' || !content.trim() || [...content].length > LIMITS.memory ||
        !Number.isSafeInteger(createdAt) || !Number.isSafeInteger(updatedAt) ||
        !['L1', 'L2', 'L3'].includes(tier) || typeof category !== 'string' || !category.trim() ||
        [...category].length > LIMITS.memoryCategory || !Number.isFinite(confidence) || confidence < 0 || confidence > 1 ||
        !validMemoryEvidence(evidence)) {
      throw new LearningError('invalid', `memories[${i}] is invalid. Nothing imported; keep the original and retry with a verified copy.`);
    }
    insert.run(content, source, tier, category, confidence, JSON.stringify(evidence), createdAt, updatedAt);
  }
}

/**
 * Put an export's data.json into an empty library, in one transaction. Documents are
 * chunked again (vectors are made again by the app or the engine); research comes back as
 * finished jobs with their report, claim checks and sources, not their working steps.
 */
export function importLibrary(store, data) {
  if (data?.format !== EXPORT_FORMAT || !Number.isInteger(data.version) || data.version < 1) throw new LearningError('invalid', 'this is not a learning export');
  if (data.version > EXPORT_VERSION) throw new LearningError('conflict', `the export is format ${data.version}, newer than this app's ${EXPORT_VERSION}`);
  const requireEmpty = () => {
    if (!isEmpty(store)) throw new LearningError('conflict', 'the learning library is not empty; nothing imported. Keep your current data and only import into an empty library.');
  };
  requireEmpty();
  checkStudyData(data);
  const list = (value) => (Array.isArray(value) ? value : []);
  const db = store.db;
  return store.transaction(() => {
    requireEmpty(); // Recheck under the write lock, after validating the file.
    if (data.settings) {
      // A portable file can carry opt-outs into a fresh library. It cannot
      // grant an opt-in or replace a choice already made on this device.
      const known = {};
      for (const key of ['injectMemories', 'appleEmbedding', 'researchWeb', 'taskEndSkillProposals']) {
        if (data.settings[key] === false && !store.hasExplicitSetting(key)) known[key] = false;
      }
      if (Object.keys(known).length) store.updateSettings(known);
    }
    const books = list(data.notebooks).map((b) => Number(db.prepare('INSERT INTO notebooks(title, created_at, updated_at) VALUES (?, ?, ?)')
      .run([...String(b.title)].slice(0, LIMITS.title).join(''), b.createdAt, b.updatedAt).lastInsertRowid));
    const notes = list(data.notes).map(n => {
      if (books[n.notebook] === undefined) throw new LearningError('invalid', 'a note refers to a notebook that is not in the export');
      return Number(db.prepare('INSERT INTO notes(notebook_id, title, body, created_at, updated_at) VALUES (?, ?, ?, ?, ?)')
        .run(books[n.notebook], n.title ?? '', n.body ?? '', n.createdAt, n.updatedAt).lastInsertRowid);
    });
    importMemories(db, data.memories, data.includesMemoryEvidence);
    for (const s of list(data.sessionModes)) {
      db.prepare('INSERT INTO session_modes(session_id, mode, updated_at, ended_at, hidden) VALUES (?, ?, ?, ?, ?)')
        .run(s.sessionId, s.mode, s.updatedAt, Number.isInteger(s.endedAt) ? s.endedAt : null, s.hidden === true ? 1 : 0);
    }
    for (const o of list(data.learningOwners)) {
      db.prepare('INSERT INTO learning_owners(kind, id, mode, updated_at, ended_at, hidden) VALUES (?, ?, ?, ?, ?, ?)')
        .run(o.kind, o.id, o.mode, o.updatedAt, Number.isInteger(o.endedAt) ? o.endedAt : null, o.hidden === true ? 1 : 0);
    }
    const collections = [];
    if (data.version >= 2) {
      if (!Array.isArray(data.collections)) throw new LearningError('invalid', 'the export is missing its study collections');
      for (const entry of data.collections) {
        if (!entry || !Number.isSafeInteger(entry.createdAt) || !Number.isSafeInteger(entry.updatedAt)) {
          throw new LearningError('invalid', 'a collection has invalid dates in the export');
        }
        const collection = store.createCollection({ name: entry.name, description: entry.description });
        db.prepare('UPDATE kb_collections SET created_at = ?, updated_at = ? WHERE id = ?')
          .run(entry.createdAt, entry.updatedAt, collection.id);
        collections.push(collection.id);
      }
    }
    for (const d of list(data.documents)) {
      let collectionId = null;
      if (data.version >= 2 && d.collection != null) {
        if (!Number.isSafeInteger(d.collection) || d.collection < 0 || d.collection >= collections.length) {
          throw new LearningError('invalid', 'a document refers to a collection that is not in the export');
        }
        collectionId = collections[d.collection];
      }
      const doc = store.importDocument({ title: d.title, kind: d.kind, text: d.text, sourceName: d.sourceName ?? '', collectionId,
        sections: d.sections, parser: d.parser, markdown: ['mineru', 'docling'].includes(d.parser) });
      db.prepare('UPDATE kb_documents SET created_at = ?, updated_at = ? WHERE id = ?').run(d.createdAt, d.createdAt, doc.id);
    }
    const questions = list(data.questions).map((row) => Number(db.prepare(`
      INSERT INTO quiz_questions(kind, prompt, options, answer, explanation, topic, source, session_id, created_at,
        source_ref, difficulty, knowledge_point) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(row.kind, row.prompt, JSON.stringify(row.options ?? []), row.answer, row.explanation ?? '', row.topic ?? '', row.source,
      row.sessionId ?? null, row.createdAt, row.sourceRef ?? '', data.version >= 3 ? row.difficulty : 'medium',
      data.version >= 3 ? row.knowledgePoint : '').lastInsertRowid));
    if (data.version >= 3) importStudyRecords(db, data, books, notes, questions);
    for (const a of list(data.attempts)) {
      db.prepare('INSERT INTO quiz_attempts(question_id, answer, verdict, score, graded_by, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .run(questions[a.question], a.answer, a.verdict, a.score, a.gradedBy, a.createdAt);
    }
    for (const m of list(data.mistakes)) {
      // An export from before review dates (schema 9): due at once.
      const state = data.version >= 3 ? m : {};
      db.prepare(`INSERT INTO quiz_mistakes(question_id, streak, added_at, updated_at, due_at, ease, interval_days,
        lapses, review_count, last_rating) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
        .run(questions[m.question], m.streak, m.addedAt, m.updatedAt, data.version >= 3 ? m.dueAt : (Number.isInteger(m.dueAt) ? m.dueAt : m.updatedAt),
          state.ease ?? 2.5, state.intervalDays ?? 1, state.lapses ?? 0, state.reviewCount ?? 0, state.lastRating ?? '');
    }
    for (const e of list(data.companionEpisodes)) {
      // A superseded one comes back hidden: which one replaced it is not kept.
      db.prepare(`INSERT INTO companion_episodes(bot_id, text, cues, importance, emotion, mood, fact_key, follow_up, happened_at, created_at, recalls, hidden, scope)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`).run(String(e.botId), String(e.text), JSON.stringify(Array.isArray(e.cues) ? e.cues : []),
        Number(e.importance ?? 0.5), Number(e.emotion ?? 0.3), String(e.mood ?? ''), String(e.key ?? ''), String(e.followUp ?? ''),
        e.happenedAt, e.createdAt ?? e.happenedAt, Number.isInteger(e.recalls) ? e.recalls : 0, e.hidden === true || e.superseded === true ? 1 : 0,
        typeof e.scope === 'string' && (e.scope === 'dm' || e.scope.startsWith('room:')) ? e.scope : 'dm');
    }
    for (const t of list(data.companionTraits)) {
      db.prepare('INSERT OR REPLACE INTO companion_traits(bot_id, key, text, evidence, days, first_seen, last_seen, refuted) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
        .run(String(t.botId), String(t.key), String(t.text), String(t.evidence ?? ''), JSON.stringify(Array.isArray(t.days) ? t.days : []), t.firstSeen, t.lastSeen, t.refuted === true ? 1 : 0);
    }
    for (const m of list(data.companionMoods)) {
      db.prepare('INSERT INTO companion_moods(bot_id, word, valence, at) VALUES (?, ?, ?, ?)').run(String(m.botId), String(m.word), Number(m.valence ?? 0), m.at);
    }
    for (const j of list(data.research)) {
      const status = ['done', 'failed', 'cancelled'].includes(j.status) ? j.status : 'cancelled';
      const jobId = Number(db.prepare(`
        INSERT INTO research_jobs(topic, depth, sources, status, phase, report, error, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).run(j.topic, j.depth, JSON.stringify(j.sources ?? ['web']), status, status, j.report ?? null, j.error ?? null, j.createdAt, j.updatedAt).lastInsertRowid);
      list(j.claims).forEach((c, i) => db.prepare('INSERT INTO research_claims(job_id, key, claim, status, note, citations) VALUES (?, ?, ?, ?, ?, ?)')
        .run(jobId, `imported:${i + 1}`, c.claim, c.status, c.note ?? '', JSON.stringify(c.citations ?? [])));
      for (const c of list(j.citations)) {
        db.prepare('INSERT INTO research_citations(job_id, cit_id, tool, query, title, url, label, excerpt, note) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)')
          .run(jobId, c.id, c.tool, c.query, c.title, c.url ?? null, c.label ?? null, c.excerpt, c.note ?? null);
      }
    }
    return { imported: true };
  });
}

// A generated name, not every folder whose name starts with "learning-export-".
const publishedExport = /^learning-export-\d{4}(?:-\d{2}){5}(?:-private)?(?:-\d+)?$/;

/** Publish only a complete export. A failed write must not discard the last usable copy. */
export function exportLibrary(store, dir, now = Date.now(), { local, includeMemoryEvidence } = {}) {
  const data = dumpLibrary(store, { includeMemoryEvidence });
  const exports = path.join(dir, 'exports');
  fs.mkdirSync(exports, { recursive: true, mode: 0o700 });
  const previous = fs.readdirSync(exports, { withFileTypes: true });
  // A pending ordinary share must never resolve to a private export made in the same second.
  const base = path.join(exports, `learning-export-${stamp(now, local)}${data.includesMemoryEvidence ? '-private' : ''}`);
  let root = base;
  for (let i = 2; fs.existsSync(root); ++i) root = `${base}-${i}`;
  const staging = fs.mkdtempSync(path.join(exports, '.learning-pending-'));
  try {
    writeLearningExport(data, staging, now);
    fs.renameSync(staging, root);
  } catch (error) {
    fs.rmSync(staging, { recursive: true, force: true });
    throw error;
  }
  for (const entry of previous) {
    if (entry.isDirectory() && publishedExport.test(entry.name)) {
      fs.rmSync(path.join(exports, entry.name), { recursive: true, force: true });
    }
  }
  return {
    path: root, includesMemoryEvidence: data.includesMemoryEvidence,
    notebooks: data.notebooks.length, notes: data.notes.length, memories: data.memories.length,
    documents: data.documents.length, questions: data.questions.length, research: data.research.length,
  };
}

function writeLearningExport(data, root, now) {
  const used = new Set();
  const notesDir = path.join(root, 'notes');
  data.notebooks.forEach((b, i) => {
    const folder = path.join(notesDir, unique(safeName(b.title, 'notebook'), used));
    fs.mkdirSync(folder, { recursive: true });
    const inBook = new Set();
    for (const n of data.notes.filter((note) => note.notebook === i)) {
      const name = unique(safeName(n.title, 'note'), inBook);
      const head = n.title ? `# ${n.title}\n\n` : '';
      fs.writeFileSync(path.join(folder, `${name}.md`), `${head}${n.body}\n`);
    }
  });
  const researchDir = path.join(root, 'research');
  const reports = data.research.filter((j) => j.report);
  if (reports.length) {
    fs.mkdirSync(researchDir, { recursive: true });
    const names = new Set();
    for (const j of reports) fs.writeFileSync(path.join(researchDir, `${unique(safeName(j.topic, 'research'), names)}.md`), `${j.report}\n`);
  }
  fs.writeFileSync(path.join(root, 'data.json'), `${JSON.stringify(data, null, 2)}\n`);
  fs.writeFileSync(path.join(root, 'README.md'), [
    '# Learning export', '',
    `Exported ${new Date(now).toISOString()} from the app's learning library (schema ${data.schemaVersion}).`, '',
    '- `notes/`: every notebook as a folder, every note as a Markdown file.',
    '- `research/`: finished research reports.',
    '- `data.json` v3 includes notes, flashcards, memories, document text and collections, quizzes, review history, mastery paths and reports. Import it into an empty library with a version that supports v3.',
    data.includesMemoryEvidence
      ? '- This personal transfer includes memory and mastery evidence that may contain private chat excerpts. Labels describe the original records.'
      : '- Memory and mastery evidence was omitted. Other learning content can still be private. Review before sharing.',
    '- Use a learning database backup for original PDFs, indexes, interactive visuals, traces and in-progress research.', '',
  ].join('\n'));
}

/** Read and import `<folder>/data.json` (or a data.json path). */
export function importExport(store, from) {
  const file = fs.statSync(from).isDirectory() ? path.join(from, 'data.json') : from;
  let data;
  try { data = JSON.parse(fs.readFileSync(file, 'utf8')); } catch { throw new LearningError('invalid', 'the export has no readable data.json'); }
  return importLibrary(store, data);
}

/** The tag of the backup taken just before a restore replaces the library. */
export const BEFORE_RESTORE = 'before-restore';

/**
 * A consistent copy of the library under `dir/backups/`, named
 * `learning-YYYY-MM-DD-HH-mm-ss[-tag][-n].db` (`local`: the app's local time, see stamp()).
 */
export function backupLibrary(store, dir, now = Date.now(), { local, tag } = {}) {
  const folder = path.join(dir, 'backups');
  fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
  const base = `learning-${stamp(now, local)}${tag ? `-${tag}` : ''}`;
  let file = path.join(folder, `${base}.db`);
  // Keep incomplete snapshots out of backup.list, even if VACUUM or sync fails.
  const stage = fs.mkdtempSync(path.join(folder, '.backup-'));
  const copy = path.join(stage, 'learning.db');
  try {
    store.db.prepare('VACUUM INTO ?').run(copy);
    const check = new DatabaseSync(copy, { readOnly: true });
    try {
      if (check.prepare('PRAGMA application_id').get().application_id !== APPLICATION_ID
          || check.prepare('PRAGMA quick_check').get()?.quick_check !== 'ok'
          || check.prepare('PRAGMA foreign_key_check').get()) {
        throw new LearningError('unavailable', 'could not verify the learning library backup');
      }
    } finally { check.close(); }
    syncRetained(copy);
    const stat = fs.statSync(copy);
    // Publish a complete file without clobbering a concurrent same-second backup.
    for (let n = 2; ; n++) {
      try { fs.linkSync(copy, file); break; }
      catch (error) {
        if (error.code !== 'EEXIST') throw error;
        file = path.join(folder, base + '-' + n + '.db');
      }
    }
    syncRetained(folder, true);
    syncRetained(dir, true);
    return { path: file, name: path.basename(file), bytes: stat.size, createdAt: Math.round(stat.mtimeMs), kind: tag === BEFORE_RESTORE ? BEFORE_RESTORE : 'manual' };
  } finally { fs.rmSync(stage, { recursive: true, force: true }); }
}

/**
 * The backups, newest first by when the file was written (older names are UTC and sort
 * differently from the newer local ones, so the name cannot order them).
 */
export function listBackups(dir) {
  const folder = path.join(dir, 'backups');
  if (!fs.existsSync(folder)) return [];
  return fs.readdirSync(folder).filter((name) => name.endsWith('.db'))
    .map((name) => {
      const stat = fs.statSync(path.join(folder, name));
      return {
        name, path: path.join(folder, name), bytes: stat.size, createdAt: Math.round(stat.mtimeMs),
        kind: name.includes(`-${BEFORE_RESTORE}`) ? BEFORE_RESTORE : 'manual',
      };
    })
    .sort((a, b) => b.createdAt - a.createdAt || b.name.localeCompare(a.name));
}

/**
 * Delete one backup by its exact name as listBackups() gives it: nothing outside backups/
 * (no paths, no other files) can be named.
 */
export function deleteBackup(dir, name) {
  const wanted = String(name ?? '');
  const found = listBackups(dir).find((b) => b.name === wanted);
  if (!found || path.basename(wanted) !== wanted) throw new LearningError('not-found', `no backup named ${wanted}`);
  fs.rmSync(found.path, { force: true });
  return { deleted: found.name };
}

/** Check a would-be library without changing it: our application_id, a schema we can open. */
export function inspectBackup(file) {
  if (!fs.existsSync(file)) throw new LearningError('not-found', 'no such backup');
  let db;
  try {
    db = new DatabaseSync(file, { readOnly: true });
    const appId = db.prepare('PRAGMA application_id').get().application_id;
    const version = db.prepare('PRAGMA user_version').get().user_version;
    if (appId !== APPLICATION_ID) throw new LearningError('invalid', 'this file is not a learning library backup');
    if (version < 1 || version > SCHEMA_VERSION) throw new LearningError('conflict', `the backup is schema ${version}; this app opens schemas 1 to ${SCHEMA_VERSION}`);
    return { schemaVersion: version };
  } catch (error) {
    if (error instanceof LearningError) throw error;
    throw new LearningError('invalid', 'this file is not a learning library backup');
  } finally {
    db?.close();
  }
}

// Do not silently ignore unsupported directory sync. A readable copy alone
// is not enough to authorize replacing the source.
function syncRetained(file, directory = false) {
  // Windows FlushFileBuffers needs write access even on a directory.
  // POSIX directories must be opened read-only. Both paths must really sync.
  const fd = fs.openSync(file, directory && process.platform !== 'win32' ? 'r' : 'r+');
  try { fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
}

/**
 * Only the explicit restore path calls this, after validating the requested backup,
 * under the plugin's replacement guard. Keep raw files separately as evidence, not
 * as a backup: SQLite must also make a consistent snapshot, including committed WAL
 * pages. A blocked source is not advertised as a directly restorable backup.
 */
export function retainBlockedLibrary(file, previous) {
  let db, dir, locked = false;
  try {
    dir = fs.mkdtempSync(path.join(path.dirname(file), '.learning-recovery-'));
    const syncDirectory = () => {
      syncRetained(dir, true);
      syncRetained(path.dirname(dir), true);
    };
    // Finish these copies before any writable open could retire the original WAL.
    for (const suffix of ['', '-wal', '-shm', '-journal']) {
      const from = file + suffix;
      if (suffix && !fs.existsSync(from)) continue;
      if (!fs.lstatSync(from).isFile()) throw new LearningError('conflict', 'unexpected learning library file');
      const target = path.join(dir, 'learning.db' + suffix);
      fs.copyFileSync(from, target, fs.constants.COPYFILE_EXCL);
      syncRetained(target);
    }
    syncDirectory();
    db = new DatabaseSync(file);
    // Open an existing WAL normally before switching to exclusive locking.
    // Otherwise SQLite bypasses the shared-memory index and can leave it behind.
    db.prepare('PRAGMA user_version').get();
    // EXCLUSIVE locking mode retains the file lock across the end of the transaction;
    // VACUUM INTO cannot execute inside a transaction. Refuse a competing writer.
    if (db.prepare('PRAGMA locking_mode = EXCLUSIVE').get().locking_mode !== 'exclusive') {
      throw new LearningError('conflict', 'cannot lock the learning library');
    }
    db.exec('PRAGMA synchronous = FULL; BEGIN EXCLUSIVE');
    locked = true;
    if (db.prepare('PRAGMA application_id').get().application_id !== APPLICATION_ID
        || db.prepare('PRAGMA user_version').get().user_version !== previous.version
        || Boolean(db.prepare('PRAGMA foreign_key_check').get()) !== previous.hadOrphans
        || Object.keys(explicitOptOuts(db)).some(k => previous.keepDisabled[k] !== false)) {
      throw new LearningError('conflict', 'the learning library changed; check it again');
    }
    db.exec('ROLLBACK');
    const snapshot = path.join(dir, 'snapshot.db');
    db.prepare('VACUUM INTO ?').run(snapshot);
    const check = new DatabaseSync(snapshot, { readOnly: true });
    try {
      if (check.prepare('PRAGMA quick_check').get()?.quick_check !== 'ok'
          || check.prepare('PRAGMA user_version').get().user_version !== previous.version
          || Boolean(check.prepare('PRAGMA foreign_key_check').get()) !== previous.hadOrphans) {
        throw new LearningError('unavailable', 'could not verify the retained learning library');
      }
    } finally { check.close(); }
    syncRetained(snapshot);
    syncDirectory();
    if (db.prepare('PRAGMA journal_mode = DELETE').get().journal_mode !== 'delete') {
      throw new LearningError('conflict', 'could not safely close the learning library');
    }
    return null;
  } catch (error) {
    if (error instanceof LearningError) throw error;
    if (error.code === 'EBUSY' || [5, 6].includes(error.errcode & 255)) {
      throw new LearningError('conflict', 'the learning library is busy');
    }
    throw new LearningError('unavailable', 'could not preserve the original learning library; restore stopped');
  } finally {
    db?.close();
    // Discard only this attempt's incomplete staging files, never a retained source.
    if (dir && !locked) fs.rmSync(dir, { recursive: true, force: true });
  }
}

// Called only after validating the candidate, under the plugin's replacement guard.
// Hold an exclusive SQLite lock across the snapshot. The caller must close this
// connection on both success and failure to release that lock and reset its mode.
export function snapshotBeforeRestore(store, dir, keepDisabled, local) {
  const db = store.db;
  try {
    db.exec('PRAGMA synchronous = FULL');
    if (db.prepare('PRAGMA locking_mode = EXCLUSIVE').get().locking_mode !== 'exclusive') {
      throw new LearningError('conflict', 'cannot lock the learning library');
    }
    // Read under the lock while still in WAL mode. Switching modes first can
    // reuse cached pages from before another connection's last commit.
    db.exec('BEGIN EXCLUSIVE');
    if (Object.keys(explicitOptOuts(db)).some(key => keepDisabled[key] !== false)) {
      throw new LearningError('conflict', 'the learning library settings changed; check them again');
    }
    db.exec('COMMIT');
    // SQLite must retire its own WAL. A separate reader, even one with an
    // older snapshot, must prevent this change of journal mode.
    if (db.prepare('PRAGMA journal_mode = DELETE').get().journal_mode !== 'delete') {
      throw new LearningError('conflict', 'could not safely close the learning library');
    }
    return backupLibrary(store, dir, Date.now(), { local, tag: BEFORE_RESTORE });
  } catch (error) {
    if (error instanceof LearningError) throw error;
    if (error.code === 'EBUSY' || [5, 6].includes(error.errcode & 255)) {
      throw new LearningError('conflict', 'the learning library is busy');
    }
    throw new LearningError('unavailable', 'could not preserve the current learning library; restore stopped');
  }
}

/**
 * Replace the library with a backup only after its staged copy can be opened and migrated.
 * The caller closes the live library before replacement and reopens it afterward.
 * @param {string} libraryFile - the library's path.
 * @param {string} backupFile - a file under backups/ (or anywhere the engine can read).
 * @param {() => object} snapshot - backs the current library up; returns its info.
 */
export function restoreLibrary(libraryFile, backupFile, snapshot, storeOptions, { keepDisabled = {} } = {}) {
  const staging = fs.mkdtempSync(path.join(path.dirname(libraryFile), '.restore-'));
  const copy = path.join(staging, 'learning.db');
  try {
    fs.copyFileSync(backupFile, copy);
    const info = inspectBackup(copy);
    const db = new DatabaseSync(copy, { readOnly: true });
    try {
      if (db.prepare('PRAGMA quick_check').get()?.quick_check !== 'ok') {
        throw new LearningError('invalid', 'the learning library backup is damaged');
      }
    } finally { db.close(); }
    let candidate, canonical;
    try {
      candidate = new LearningStore(copy, storeOptions);
      // A correct application ID/user_version and quick_check are not a schema check.
      // Derive required ordinary tables and columns from the same migrations. Optional
      // FTS shadow tables and their indexes can vary with the SQLite build.
      canonical = new LearningStore(':memory:', { fts: false });
      const columns = (database) => database.prepare(`
        SELECT t.name AS tbl, c.name AS col, c.type AS type FROM pragma_table_list AS t
        JOIN pragma_table_xinfo(t.name, t.schema) AS c
        WHERE t.schema = 'main' AND t.type = 'table' AND t.name NOT LIKE 'sqlite_%'
      `).all();
      const actual = new Set(columns(candidate.db).map(({ tbl, col, type }) => JSON.stringify([tbl, col, type])));
      if (columns(canonical.db).some(({ tbl, col, type }) => !actual.has(JSON.stringify([tbl, col, type])))
          || candidate.db.prepare('PRAGMA foreign_key_check').get()) {
        throw new LearningError('invalid', 'the learning library backup has an incomplete or inconsistent schema');
      }
      if (Object.keys(keepDisabled).length) {
        candidate.transaction(() => candidate.updateSettings(keepDisabled));
      }
      // Move one standalone file only: switch out of WAL after migration so its
      // committed pages cannot be left behind in the temporary directory.
      if (candidate.db.prepare('PRAGMA journal_mode = DELETE').get()?.journal_mode !== 'delete') {
        throw new LearningError('invalid', 'the learning library backup could not be prepared for restore');
      }
    } catch (error) {
      if (error instanceof LearningError && error.kind === 'invalid') throw error;
      throw new LearningError('invalid', 'the learning library backup could not be opened or migrated');
    } finally {
      canonical?.close();
      candidate?.close();
    }
    // Commit the migrated file itself before disturbing the live library.
    try { syncRetained(copy); }
    catch { throw new LearningError('unavailable', 'could not sync the replacement learning library'); }
    const safety = snapshot();
    // Only SQLite may retire a journal. It can hold the only committed copy of
    // user data, including when a different connection is still using this file.
    if (['-wal', '-shm', '-journal'].some(suffix => fs.existsSync(libraryFile + suffix))) {
      throw new LearningError('conflict', 'the learning library is still in use');
    }
    try { fs.renameSync(copy, libraryFile); }
    catch { throw new LearningError('unavailable', 'could not replace the learning library; restore stopped'); }
    return { restored: path.basename(backupFile), schemaVersion: info.schemaVersion, previous: safety?.name ?? null };
  } finally {
    fs.rmSync(staging, { recursive: true, force: true });
  }
}

/** Remove all learning data: the `learning/` folder whole. The caller closes the library first. */
export function deleteLearningData(dir) {
  const existed = fs.existsSync(dir);
  fs.rmSync(dir, { recursive: true, force: true });
  return { deleted: existed };
}
