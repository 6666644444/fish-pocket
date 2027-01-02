// The learning library: notebooks, notes and the learner's long-term memory, in one
// SQLite file of its own (node:sqlite, the same stack as DSH's session search).
//
// Where it lives: `$DSH_HOME/learning/learning.db`, one folder below `$DSH_HOME`. The
// engine's recovery (runtime/recovery.mjs) treats every small file directly in
// `$DSH_HOME` and in `profiles/web` as a setting, checkpoints it at each start, puts it
// back on "restore" and moves it away on "reset". A database there would be rolled back
// or moved away with the settings, so it must stay in a folder of its own.
//
// It never touches what DSH or ds-bot keep (sessions, Bot memory in MEMORY.md): clearing
// the learning memory clears this file's `memories` table and nothing else.
//
// All SQL lives in this file. Callers get plain objects with camelCase fields.
import fs from 'node:fs';
import { randomBytes } from 'node:crypto';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { blobToVector, chunkText, citationOf, cosine, fuseRanks, vectorToBlob } from './kb.mjs';
import { DAY_MS, MASTERY, QuizError, SM2_RATINGS, dayStart, grade, letter, nextMistake, normalizeQuestion, QUIZ_LIMITS, scheduleSM2 } from './quiz.mjs';

/** `PRAGMA application_id`: 'LRN1'. DSH's session search uses 1146308689; this must differ. */
export const APPLICATION_ID = 0x4c524e31;

const SETTING_KEYS = Object.freeze({
  injectMemories: 'inject_memories',
  appleEmbedding: 'kb_apple_embedding',
  researchWeb: 'research_web',
  taskEndSkillProposals: 'task_end_skill_proposals',
});
/** Limits on what one request may store. */
const MAX_KB_PDF_BYTES = 64 * 1024 * 1024;
export const LIMITS = {
  title: 200, body: 1_000_000, memory: 4_000, query: 200, page: 200,
  memoryCategory: 60, memoryEvidence: 12, memoryEvidenceLength: 300,
  // M3: one imported document, a model name, a vector, one vectors.put call.
  document: 5_000_000, model: 200, dims: 4_096, vectorBatch: 256,
};

/** The database file under `$DSH_HOME`. */
export function libraryFile(home = process.env.DSH_HOME) {
  if (!home) throw new LearningError('unavailable', 'DSH_HOME is not set');
  return path.join(home, 'learning', 'learning.db');
}

export class LearningError extends Error {
  /** @param {'invalid'|'not-found'|'unavailable'|'conflict'|'unsupported'} kind */
  constructor(kind, message) {
    super(message);
    this.kind = kind;
  }
}

/**
 * The schema, one step per version. A step only adds; it never drops or rewrites what
 * an earlier step made, so every older library opens with its data intact.
 * Step 2 builds the full-text index; it is optional (see `fts`).
 */
export const MIGRATIONS = [
  // 1: tables.
  (db) => {
    db.exec(`
      CREATE TABLE notebooks (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE notes (
        id INTEGER PRIMARY KEY,
        notebook_id INTEGER NOT NULL REFERENCES notebooks(id) ON DELETE CASCADE,
        title TEXT NOT NULL DEFAULT '',
        body TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX notes_by_notebook ON notes(notebook_id, updated_at DESC);
      CREATE TABLE memories (
        id INTEGER PRIMARY KEY,
        content TEXT NOT NULL,
        source TEXT NOT NULL DEFAULT 'user',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX memories_by_time ON memories(updated_at DESC);
      CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
    `);
  },
  // 2: full-text index over notes, trigram so Chinese can be searched by substring.
  // Without trigram (an SQLite built without it) the step records that and search
  // falls back to LIKE; the version still advances, so the library stays usable.
  (db, options) => {
    let fts = 'none';
    if (options.fts !== false) {
      try {
        db.exec(`
          CREATE VIRTUAL TABLE notes_fts USING fts5(
            title, body, content='notes', content_rowid='id', tokenize='trigram'
          );
          CREATE TRIGGER notes_ai AFTER INSERT ON notes BEGIN
            INSERT INTO notes_fts(rowid, title, body) VALUES (new.id, new.title, new.body);
          END;
          CREATE TRIGGER notes_ad AFTER DELETE ON notes BEGIN
            INSERT INTO notes_fts(notes_fts, rowid, title, body) VALUES ('delete', old.id, old.title, old.body);
          END;
          CREATE TRIGGER notes_au AFTER UPDATE ON notes BEGIN
            INSERT INTO notes_fts(notes_fts, rowid, title, body) VALUES ('delete', old.id, old.title, old.body);
            INSERT INTO notes_fts(rowid, title, body) VALUES (new.id, new.title, new.body);
          END;
          INSERT INTO notes_fts(notes_fts) VALUES ('rebuild');
        `);
        fts = 'trigram';
      } catch (error) {
        if (!/no such tokenizer|no such module/i.test(String(error?.message))) throw error;
      }
    }
    db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run('fts', fts);
  },
  // 3 (M2): the learning mode of each session the app started in one. Only the DSH session
  // id is kept, never the conversation. `announced` is the mode whose full instructions the
  // session has already been given; it is cleared whenever the mode changes.
  (db) => {
    db.exec(`
      CREATE TABLE session_modes (
        session_id TEXT PRIMARY KEY,
        mode TEXT NOT NULL CHECK (mode IN ('qa', 'socratic', 'quiz')),
        announced TEXT,
        updated_at INTEGER NOT NULL
      ) STRICT;
    `);
  },
  // 4 (M3): the light knowledge base. A document is kept as its chunks (the text cut with
  // overlap, kb.mjs chunkText), never as a file; vectors, one per chunk and model, are made
  // by the app and stored as float32 BLOBs. Full-text over chunks is trigram like notes',
  // optional the same way (meta kb_fts).
  (db, options) => {
    db.exec(`
      CREATE TABLE kb_documents (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('txt', 'md', 'pdf')),
        source_name TEXT NOT NULL DEFAULT '',
        chars INTEGER NOT NULL,
        chunk_count INTEGER NOT NULL,
        -- BCP-47 code the engine detected (for Apple's per-language embedding), '' until then.
        language TEXT NOT NULL DEFAULT '',
        -- Apple embedding: '' not tried yet, 'ok', 'unavailable' (no sentence embedding for
        -- for the language on this device), 'failed'.
        embedding_status TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE kb_chunks (
        id INTEGER PRIMARY KEY,
        document_id INTEGER NOT NULL REFERENCES kb_documents(id) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL,
        start INTEGER NOT NULL,
        end INTEGER NOT NULL,
        heading TEXT NOT NULL DEFAULT '',
        text TEXT NOT NULL,
        UNIQUE (document_id, ordinal)
      ) STRICT;
      CREATE TABLE kb_vectors (
        chunk_id INTEGER NOT NULL REFERENCES kb_chunks(id) ON DELETE CASCADE,
        model TEXT NOT NULL,
        dims INTEGER NOT NULL,
        vector BLOB NOT NULL,
        PRIMARY KEY (chunk_id, model)
      ) STRICT;
      CREATE INDEX kb_vectors_by_model ON kb_vectors(model);
    `);
    let fts = 'none';
    if (options.fts !== false) {
      try {
        db.exec(`
          CREATE VIRTUAL TABLE kb_chunks_fts USING fts5(
            heading, text, content='kb_chunks', content_rowid='id', tokenize='trigram'
          );
          CREATE TRIGGER kb_chunks_ai AFTER INSERT ON kb_chunks BEGIN
            INSERT INTO kb_chunks_fts(rowid, heading, text) VALUES (new.id, new.heading, new.text);
          END;
          CREATE TRIGGER kb_chunks_ad AFTER DELETE ON kb_chunks BEGIN
            INSERT INTO kb_chunks_fts(kb_chunks_fts, rowid, heading, text) VALUES ('delete', old.id, old.heading, old.text);
          END;
        `);
        fts = 'trigram';
      } catch (error) {
        if (!/no such tokenizer|no such module/i.test(String(error?.message))) throw error;
      }
    }
    db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run('kb_fts', fts);
  },
  // 5 (M4): the question bank. Questions the model wrote (or the user), every graded answer,
  // and the mistake book (one row per question currently in it, with its run of correct
  // answers since it went in).
  (db) => {
    db.exec(`
      CREATE TABLE quiz_questions (
        id INTEGER PRIMARY KEY,
        kind TEXT NOT NULL CHECK (kind IN ('choice', 'short')),
        prompt TEXT NOT NULL,
        options TEXT NOT NULL DEFAULT '[]',
        answer TEXT NOT NULL,
        explanation TEXT NOT NULL DEFAULT '',
        topic TEXT NOT NULL DEFAULT '',
        source TEXT NOT NULL DEFAULT 'model' CHECK (source IN ('model', 'user')),
        session_id TEXT,
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX quiz_questions_by_topic ON quiz_questions(topic, created_at DESC);
      CREATE TABLE quiz_attempts (
        id INTEGER PRIMARY KEY,
        question_id INTEGER NOT NULL REFERENCES quiz_questions(id) ON DELETE CASCADE,
        answer TEXT NOT NULL,
        verdict TEXT NOT NULL CHECK (verdict IN ('correct', 'partial', 'incorrect')),
        score REAL NOT NULL,
        graded_by TEXT NOT NULL CHECK (graded_by IN ('rule', 'model', 'user')),
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX quiz_attempts_by_question ON quiz_attempts(question_id, created_at DESC);
      CREATE TABLE quiz_mistakes (
        question_id INTEGER PRIMARY KEY REFERENCES quiz_questions(id) ON DELETE CASCADE,
        streak INTEGER NOT NULL DEFAULT 0,
        added_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
    `);
  },
  // 6 (M5): Deep Research. A job, its sub-topic blocks, every finished step's output under a
  // deterministic key (the resume log), the citations the steps produced and the claim checks.
  (db) => {
    db.exec(`
      CREATE TABLE research_jobs (
        id INTEGER PRIMARY KEY,
        session_id TEXT,
        topic TEXT NOT NULL,
        depth TEXT NOT NULL CHECK (depth IN ('quick', 'standard', 'deep')),
        sources TEXT NOT NULL DEFAULT '[]',
        language TEXT,
        model_target TEXT,
        status TEXT NOT NULL CHECK (status IN ('planned', 'running', 'paused', 'done', 'failed', 'cancelled')),
        phase TEXT NOT NULL DEFAULT '',
        progress TEXT NOT NULL DEFAULT '',
        cancel_requested INTEGER NOT NULL DEFAULT 0,
        calls_used INTEGER NOT NULL DEFAULT 0,
        report TEXT,
        error TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE research_blocks (
        id INTEGER PRIMARY KEY,
        job_id INTEGER NOT NULL REFERENCES research_jobs(id) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL,
        title TEXT NOT NULL,
        overview TEXT NOT NULL DEFAULT '',
        origin TEXT NOT NULL CHECK (origin IN ('plan', 'append', 'verify', 'gap')),
        parent_id INTEGER,
        status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'running', 'done')),
        summary TEXT,
        UNIQUE (job_id, ordinal)
      ) STRICT;
      CREATE TABLE research_steps (
        job_id INTEGER NOT NULL REFERENCES research_jobs(id) ON DELETE CASCADE,
        key TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('llm', 'tool', 'mark')),
        output TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (job_id, key)
      ) STRICT;
      CREATE TABLE research_citations (
        job_id INTEGER NOT NULL REFERENCES research_jobs(id) ON DELETE CASCADE,
        cit_id TEXT NOT NULL,
        block_id INTEGER,
        tool TEXT NOT NULL,
        query TEXT NOT NULL,
        title TEXT NOT NULL,
        url TEXT,
        label TEXT,
        chunk_id INTEGER,
        excerpt TEXT NOT NULL,
        note TEXT,
        PRIMARY KEY (job_id, cit_id)
      ) STRICT;
      CREATE TABLE research_claims (
        job_id INTEGER NOT NULL REFERENCES research_jobs(id) ON DELETE CASCADE,
        key TEXT NOT NULL,
        claim TEXT NOT NULL,
        status TEXT NOT NULL CHECK (status IN ('corroborated', 'single-source', 'conflicting', 'refuted')),
        note TEXT NOT NULL DEFAULT '',
        citations TEXT NOT NULL DEFAULT '[]',
        PRIMARY KEY (job_id, key)
      ) STRICT;
    `);
  },
  // 7: a session taken out of learning stays on record (学习记录) instead of being forgotten.
  // ended_at: when its mode was ended (NULL while it is in one); hidden: taken off the record
  // by the user (the session itself stays); left_mode: the mode it left, until the model has
  // been told once that learning is over.
  (db) => {
    db.exec(`
      ALTER TABLE session_modes ADD COLUMN ended_at INTEGER;
      ALTER TABLE session_modes ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE session_modes ADD COLUMN left_mode TEXT;
    `);
  },
  // 8: learning modes that follow a Bot or a group chat (ds-bot) rather than one Session:
  // a Bot's chat moves on to fresh Sessions, and a group runs one Session per member
  // (dsbot.mjs). learning_owner_sessions keeps, per Session the owner spoke in, what full
  // note it was given (mode and role) and which ending it was told about.
  (db) => {
    db.exec(`
      CREATE TABLE learning_owners (
        kind TEXT NOT NULL CHECK (kind IN ('bot', 'room')),
        id TEXT NOT NULL,
        mode TEXT NOT NULL CHECK (mode IN ('qa', 'socratic', 'quiz')),
        updated_at INTEGER NOT NULL,
        ended_at INTEGER,
        hidden INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (kind, id)
      ) STRICT;
      CREATE TABLE learning_owner_sessions (
        kind TEXT NOT NULL,
        id TEXT NOT NULL,
        session_id TEXT NOT NULL,
        announced TEXT,
        told_end_at INTEGER,
        PRIMARY KEY (kind, id, session_id)
      ) STRICT;
    `);
  },
  // 9 (D53): mistake-book reviews spaced out in time. due_at: when the question is next up
  // for review, the start of a local day (quiz.mjs nextMistake). Those already in the book
  // are due at once.
  (db) => {
    db.exec(`
      ALTER TABLE quiz_mistakes ADD COLUMN due_at INTEGER;
      UPDATE quiz_mistakes SET due_at = updated_at;
      CREATE INDEX quiz_mistakes_by_due ON quiz_mistakes(due_at);
    `);
  },
  // 10 (D55): Firefly 伙伴. Episodes (shared experiences, with context and feelings), traits
  // (what the companion has seen of the user, by the days it was seen), moods, which messages of
  // a Session have been digested, what each Session was given, and the reaches (speaking first).
  // D58 retains these tables for older libraries and backups.
  (db) => {
    db.exec(`
      CREATE TABLE companion_episodes (
        id INTEGER PRIMARY KEY,
        bot_id TEXT NOT NULL,
        text TEXT NOT NULL,
        cues TEXT NOT NULL DEFAULT '[]',
        importance REAL NOT NULL DEFAULT 0.5,
        emotion REAL NOT NULL DEFAULT 0.3,
        mood TEXT NOT NULL DEFAULT '',
        fact_key TEXT NOT NULL DEFAULT '',
        follow_up TEXT NOT NULL DEFAULT '',
        happened_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        recalls INTEGER NOT NULL DEFAULT 0,
        last_recalled_at INTEGER,
        followed_up_at INTEGER,
        superseded_by INTEGER,
        hidden INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE INDEX companion_episodes_by_bot ON companion_episodes(bot_id, happened_at DESC);
      CREATE TABLE companion_traits (
        bot_id TEXT NOT NULL,
        key TEXT NOT NULL,
        text TEXT NOT NULL,
        evidence TEXT NOT NULL DEFAULT '',
        days TEXT NOT NULL DEFAULT '[]',
        first_seen INTEGER NOT NULL,
        last_seen INTEGER NOT NULL,
        refuted INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (bot_id, key)
      ) STRICT;
      CREATE TABLE companion_moods (
        id INTEGER PRIMARY KEY,
        bot_id TEXT NOT NULL,
        word TEXT NOT NULL,
        valence REAL NOT NULL DEFAULT 0,
        at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE companion_cursors (
        session_id TEXT PRIMARY KEY,
        digested INTEGER NOT NULL DEFAULT 0,
        last_turn_at INTEGER,
        announced INTEGER NOT NULL DEFAULT 0,
        shown TEXT NOT NULL DEFAULT '[]'
      ) STRICT;
      CREATE TABLE companion_reaches (
        id INTEGER PRIMARY KEY,
        bot_id TEXT NOT NULL,
        fire_at INTEGER NOT NULL,
        text TEXT NOT NULL,
        status TEXT NOT NULL CHECK (status IN ('planned', 'delivered', 'cancelled', 'expired')),
        created_at INTEGER NOT NULL,
        delivered_at INTEGER,
        answered_at INTEGER,
        ignored INTEGER NOT NULL DEFAULT 0
      ) STRICT;
    `);
  },
  // 11 (D56): 伙伴 in group chats. An episode's scope: 'dm' (the companion's own chat) or
  // 'room:<id>' (a group); a reach that a group's admin posts in its group. New columns only.
  (db) => {
    db.exec(`
      ALTER TABLE companion_episodes ADD COLUMN scope TEXT NOT NULL DEFAULT 'dm';
      ALTER TABLE companion_reaches ADD COLUMN room_id TEXT;
    `);
  },
  // 12 (DeepTutor full-strength upgrade): expanded modes (solve/mastery), 5 quiz kinds + SM-2
  // review fields & audit log, multi-KB collections + docx/ocr kinds, L1/L2/L3 memory tables,
  // Mastery Path DAG, Notebook flashcards (Anki), interactive visual artifacts, research outline confirm.
  (db) => {
    // Rebuild tables whose CHECK constraints expand (foreign_keys toggled off outside transaction).
    db.exec(`
      CREATE TABLE session_modes_v12 (
        session_id TEXT PRIMARY KEY,
        mode TEXT NOT NULL CHECK (mode IN ('qa', 'socratic', 'quiz', 'solve', 'mastery')),
        announced TEXT,
        updated_at INTEGER NOT NULL,
        ended_at INTEGER,
        hidden INTEGER NOT NULL DEFAULT 0,
        left_mode TEXT
      ) STRICT;
      INSERT INTO session_modes_v12(session_id, mode, announced, updated_at, ended_at, hidden, left_mode)
        SELECT session_id, mode, announced, updated_at, ended_at, hidden, left_mode FROM session_modes;
      DROP TABLE session_modes;
      ALTER TABLE session_modes_v12 RENAME TO session_modes;

      CREATE TABLE learning_owners_v12 (
        kind TEXT NOT NULL CHECK (kind IN ('bot', 'room')),
        id TEXT NOT NULL,
        mode TEXT NOT NULL CHECK (mode IN ('qa', 'socratic', 'quiz', 'solve', 'mastery')),
        updated_at INTEGER NOT NULL,
        ended_at INTEGER,
        hidden INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (kind, id)
      ) STRICT;
      INSERT INTO learning_owners_v12(kind, id, mode, updated_at, ended_at, hidden)
        SELECT kind, id, mode, updated_at, ended_at, hidden FROM learning_owners;
      DROP TABLE learning_owners;
      ALTER TABLE learning_owners_v12 RENAME TO learning_owners;

      CREATE TABLE kb_collections (
        id INTEGER PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        description TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;

      CREATE TABLE kb_documents_v12 (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('txt', 'md', 'pdf', 'docx', 'ocr')),
        source_name TEXT NOT NULL DEFAULT '',
        chars INTEGER NOT NULL,
        chunk_count INTEGER NOT NULL,
        language TEXT NOT NULL DEFAULT '',
        embedding_status TEXT NOT NULL DEFAULT '',
        collection_id INTEGER REFERENCES kb_collections(id) ON DELETE SET NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      INSERT INTO kb_documents_v12(id, title, kind, source_name, chars, chunk_count, language, embedding_status, created_at, updated_at)
        SELECT id, title, kind, source_name, chars, chunk_count, language, embedding_status, created_at, updated_at FROM kb_documents;
      DROP TABLE kb_documents;
      ALTER TABLE kb_documents_v12 RENAME TO kb_documents;

      CREATE TABLE quiz_questions_v12 (
        id INTEGER PRIMARY KEY,
        kind TEXT NOT NULL CHECK (kind IN ('choice', 'multi', 'boolean', 'blank', 'short')),
        prompt TEXT NOT NULL,
        options TEXT NOT NULL DEFAULT '[]',
        answer TEXT NOT NULL,
        explanation TEXT NOT NULL DEFAULT '',
        topic TEXT NOT NULL DEFAULT '',
        source TEXT NOT NULL DEFAULT 'model' CHECK (source IN ('model', 'user')),
        session_id TEXT,
        difficulty TEXT NOT NULL DEFAULT 'medium',
        knowledge_point TEXT NOT NULL DEFAULT '',
        source_ref TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
      ) STRICT;
      INSERT INTO quiz_questions_v12(id, kind, prompt, options, answer, explanation, topic, source, session_id, created_at)
        SELECT id, kind, prompt, options, answer, explanation, topic, source, session_id, created_at FROM quiz_questions;
      DROP TABLE quiz_questions;
      ALTER TABLE quiz_questions_v12 RENAME TO quiz_questions;
      CREATE INDEX quiz_questions_by_topic ON quiz_questions(topic, created_at DESC);

      ALTER TABLE quiz_mistakes ADD COLUMN ease REAL NOT NULL DEFAULT 2.5;
      ALTER TABLE quiz_mistakes ADD COLUMN interval_days REAL NOT NULL DEFAULT 1.0;
      ALTER TABLE quiz_mistakes ADD COLUMN lapses INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE quiz_mistakes ADD COLUMN review_count INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE quiz_mistakes ADD COLUMN last_rating TEXT NOT NULL DEFAULT '';

      CREATE TABLE quiz_review_events (
        id INTEGER PRIMARY KEY,
        question_id INTEGER NOT NULL REFERENCES quiz_questions(id) ON DELETE CASCADE,
        rating TEXT NOT NULL CHECK (rating IN ('again', 'hard', 'good', 'easy')),
        ease REAL NOT NULL,
        interval_days REAL NOT NULL,
        due_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX quiz_review_events_by_question ON quiz_review_events(question_id, created_at DESC);

      ALTER TABLE memories ADD COLUMN tier TEXT NOT NULL DEFAULT 'L2';
      ALTER TABLE memories ADD COLUMN category TEXT NOT NULL DEFAULT 'general';
      ALTER TABLE memories ADD COLUMN confidence REAL NOT NULL DEFAULT 0.8;
      ALTER TABLE memories ADD COLUMN evidence_json TEXT NOT NULL DEFAULT '[]';

      CREATE TABLE memory_traces (
        id INTEGER PRIMARY KEY,
        surface TEXT NOT NULL,
        kind TEXT NOT NULL,
        label TEXT NOT NULL,
        payload_json TEXT NOT NULL DEFAULT '{}',
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX memory_traces_by_time ON memory_traces(created_at DESC);

      CREATE TABLE memory_syntheses (
        id INTEGER PRIMARY KEY,
        summary TEXT NOT NULL,
        strengths_json TEXT NOT NULL DEFAULT '[]',
        gaps_json TEXT NOT NULL DEFAULT '[]',
        plan_json TEXT NOT NULL DEFAULT '[]',
        trace_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      ) STRICT;

      CREATE TABLE mastery_paths (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        goal TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'completed', 'archived')),
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE mastery_nodes (
        id INTEGER PRIMARY KEY,
        path_id INTEGER NOT NULL REFERENCES mastery_paths(id) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL,
        title TEXT NOT NULL,
        description TEXT NOT NULL DEFAULT '',
        prerequisites_json TEXT NOT NULL DEFAULT '[]',
        status TEXT NOT NULL DEFAULT 'available' CHECK (status IN ('locked', 'available', 'learning', 'mastered')),
        mastery_score REAL NOT NULL DEFAULT 0,
        evidence_json TEXT NOT NULL DEFAULT '[]',
        updated_at INTEGER NOT NULL,
        UNIQUE (path_id, ordinal)
      ) STRICT;

      CREATE TABLE note_flashcards (
        id INTEGER PRIMARY KEY,
        notebook_id INTEGER NOT NULL REFERENCES notebooks(id) ON DELETE CASCADE,
        note_id INTEGER REFERENCES notes(id) ON DELETE SET NULL,
        front TEXT NOT NULL,
        back TEXT NOT NULL,
        tags TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX note_flashcards_by_notebook ON note_flashcards(notebook_id, created_at DESC);

      CREATE TABLE learning_visuals (
        id INTEGER PRIMARY KEY,
        session_id TEXT,
        title TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('html', 'svg', 'mermaid', 'chart')),
        code TEXT NOT NULL,
        summary TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
      ) STRICT;

      ALTER TABLE research_jobs ADD COLUMN outline_json TEXT;
      ALTER TABLE research_jobs ADD COLUMN awaiting_outline INTEGER NOT NULL DEFAULT 0;
    `);
  },
  // 13 (Deep Research parity): 4 report modes (report / notes / comparison / learning_path),
  // Phase 0 clarification (Rephrase) state, and per-call token/cost accounting (`research_usage`).
  (db) => {
    db.exec(`
      ALTER TABLE research_jobs ADD COLUMN mode TEXT NOT NULL DEFAULT 'report';
      ALTER TABLE research_jobs ADD COLUMN clarification_json TEXT;
      ALTER TABLE research_jobs ADD COLUMN awaiting_clarification INTEGER NOT NULL DEFAULT 0;
      CREATE TABLE research_usage (
        id INTEGER PRIMARY KEY,
        job_id INTEGER NOT NULL REFERENCES research_jobs(id) ON DELETE CASCADE,
        step_key TEXT NOT NULL,
        phase TEXT NOT NULL DEFAULT '',
        provider TEXT NOT NULL DEFAULT '',
        model TEXT NOT NULL DEFAULT '',
        input_tokens INTEGER NOT NULL DEFAULT 0,
        output_tokens INTEGER NOT NULL DEFAULT 0,
        cache_read_tokens INTEGER NOT NULL DEFAULT 0,
        cache_write_tokens INTEGER NOT NULL DEFAULT 0,
        estimated_cost_cny REAL NOT NULL DEFAULT 0,
        estimated INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX research_usage_by_job ON research_usage(job_id, created_at);
    `);
  },
  (db) => {
    db.exec(`
      ALTER TABLE kb_documents ADD COLUMN parser TEXT NOT NULL DEFAULT '';
      ALTER TABLE kb_chunks ADD COLUMN page_start INTEGER;
      ALTER TABLE kb_chunks ADD COLUMN page_end INTEGER;
      CREATE TABLE kb_pdf_sources (
        document_id INTEGER PRIMARY KEY REFERENCES kb_documents(id) ON DELETE CASCADE,
        data BLOB NOT NULL
      ) STRICT;
    `);
  },
  (db) => {
    db.exec(`
      ALTER TABLE kb_documents ADD COLUMN source_revision TEXT NOT NULL DEFAULT '';
      UPDATE kb_documents SET source_revision = lower(hex(randomblob(16)));
    `);
  },
];
export const SCHEMA_VERSION = MIGRATIONS.length;

const codepoints = (text) => [...text].length;

function text(value, field, max, { required = true } = {}) {
  if (value === undefined && !required) return undefined;
  if (typeof value !== 'string') throw new LearningError('invalid', `${field} must be a string`);
  if (codepoints(value) > max) throw new LearningError('invalid', `${field} is longer than ${max} characters`);
  return value;
}

function id(value, field = 'id') {
  if (!Number.isSafeInteger(value) || value <= 0) throw new LearningError('invalid', `${field} must be a positive integer`);
  return value;
}

function checkedDocumentIds(documentIds) {
  if (!Array.isArray(documentIds) || documentIds.length > 200) throw new LearningError('invalid', 'documentIds must be an array of at most 200 ids');
  return documentIds.map(value => id(value, 'documentIds'));
}

const notebookRow = (row) => row && ({
  id: row.id, title: row.title, noteCount: row.note_count ?? 0, createdAt: row.created_at, updatedAt: row.updated_at,
});
const noteRow = (row) => row && ({
  id: row.id, notebookId: row.notebook_id, title: row.title, body: row.body, createdAt: row.created_at, updatedAt: row.updated_at,
});
const memoryRow = (row) => row && ({
  id: row.id, content: row.content, source: row.source, createdAt: row.created_at, updatedAt: row.updated_at,
  ...(row.tier ? { tier: row.tier } : {}),
  ...(row.category ? { category: row.category } : {}),
  ...(typeof row.confidence === 'number' ? { confidence: row.confidence } : {}),
  ...(row.evidence_json ? { evidence: JSON.parse(row.evidence_json) } : {}),
});

/** Up to `size` characters of `body` around the first place one of `terms` occurs. */
export function excerpt(body, terms, size = 80) {
  const chars = [...body];
  const lower = body.toLowerCase();
  let at = -1;
  for (const term of terms) {
    const found = lower.indexOf(term.toLowerCase());
    if (found >= 0 && (at < 0 || found < at)) at = found;
  }
  const start = at < 0 ? 0 : Math.max(0, codepoints(body.slice(0, at)) - Math.floor(size / 4));
  const piece = chars.slice(start, start + size).join('');
  return (start > 0 ? '…' : '') + piece + (start + size < chars.length ? '…' : '');
}

/** The words of a query: split on whitespace, empty ones dropped, at most 8. */
export function queryTerms(query) {
  return query.trim().split(/\s+/u).filter(Boolean).slice(0, 8);
}

// A narrowly scoped retry for common definition questions. Never search a
// fragment of arbitrary prose or weaken the filters on the original request.
function definitionSubject(query) {
  const prompt = query.trim().replace(/^请问[，,\s]*/u, '').replace(/[?？]$/u, '').trim();
  const subject = prompt.startsWith('什么是') ? prompt.slice(3).trim()
    : prompt.endsWith('是什么') ? prompt.slice(0, -3).trim() : '';
  return /^[\p{L}\p{N}][\p{L}\p{N}+#·-]{1,63}$/u.test(subject) ? subject : '';
}

// This is the only open failure for which an explicitly selected backup can replace
// the library. A missing parent cannot safely be inferred from a future numeric ID.
export class LearningReferenceConflict extends LearningError {
  constructor(db, beforeRebuild) {
    super('conflict', beforeRebuild
      ? 'The learning library upgrade was rolled back. Choose a backup that this version can open.'
      : 'Some learning records are missing their parent. The data is retained; restore a known good backup.');
    this.hadOrphans = !beforeRebuild;
    this.version = beforeRebuild?.version ?? db.prepare('PRAGMA user_version').get().user_version;
    this.keepDisabled = beforeRebuild?.keepDisabled ?? explicitOptOuts(db);
  }
}

export function explicitOptOuts(db) {
  const read = db.prepare('SELECT value FROM meta WHERE key = ?');
  return Object.fromEntries(Object.entries(SETTING_KEYS)
    .filter(([, key]) => read.get(key)?.value === 'off').map(([name]) => [name, false]));
}

function checkReferences(db, beforeRebuild) {
  if (db.prepare('PRAGMA foreign_key_check').get()) throw new LearningReferenceConflict(db, beforeRebuild);
}

// A completed descendant keeps its history after a reset, but cannot unlock further
// work until the full prerequisite chain is satisfied again. Paths contain at most 40 nodes.
export function readyMasteryNodes(nodes, { validateGraph = false } = {}) {
  const ready = new Set(), satisfied = new Set();
  let pending = nodes;
  while (pending.length) {
    const blocked = [];
    for (const node of pending) {
      if (node.prerequisites.every(p => satisfied.has(p))) {
        ready.add(node.ordinal);
        if (validateGraph || (node.status === 'mastered' && node.masteryScore > 0)) satisfied.add(node.ordinal);
      } else blocked.push(node);
    }
    if (blocked.length === pending.length) break;
    pending = blocked;
  }
  return ready;
}

export class LearningStore {
  /**
   * @param {string} file - the database, or ':memory:'.
   * @param {{ now?: () => number, fts?: boolean }} [options] - `fts: false` builds no
   *   full-text index (what an SQLite without trigram ends up with); `now` for tests.
   */
  constructor(file, options = {}) {
    this.file = file;
    this.now = options.now ?? Date.now;
    if (file !== ':memory:') fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    // Closing even an unused writable handle may checkpoint and discard the WAL.
    // Inspect committed WAL rows via SQLite before taking that handle.
    if (file !== ':memory:' && fs.existsSync(file + '-wal')) {
      const reader = new DatabaseSync(file, { readOnly: true });
      try {
        const version = reader.prepare('PRAGMA user_version').get().user_version;
        if (version >= 1 && version <= SCHEMA_VERSION &&
            reader.prepare('PRAGMA application_id').get().application_id === APPLICATION_ID) checkReferences(reader);
      } finally { reader.close(); }
    }
    this.db = new DatabaseSync(file);
    try {
      this.db.exec('PRAGMA foreign_keys = ON');
      // Check what the file is before changing anything about it: switching to WAL
      // rewrites the header, and a file that is not ours must be left as it was.
      this.#migrate(options);
      if (file !== ':memory:') this.db.exec('PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL');
    } catch (error) {
      this.db.close();
      throw error;
    }
  }

  #migrate(options) {
    const { application_id: appId } = this.db.prepare('PRAGMA application_id').get();
    const { user_version: version } = this.db.prepare('PRAGMA user_version').get();
    if (appId !== 0 && appId !== APPLICATION_ID) {
      throw new LearningError('conflict', `${this.file} is not a learning library (application_id ${appId})`);
    }
    if (appId === 0) {
      const tables = this.db.prepare("SELECT count(*) AS n FROM sqlite_schema WHERE type = 'table'").get().n;
      if (tables > 0) throw new LearningError('conflict', `${this.file} holds tables that are not a learning library's`);
    }
    if (version > SCHEMA_VERSION) {
      throw new LearningError('conflict', `${this.file} is schema ${version}, newer than this app's ${SCHEMA_VERSION}`);
    }
    // Also cover v12+ databases left by older builds that checked after COMMIT.
    if (version > 0) checkReferences(this.db);
    for (let step = version; step < SCHEMA_VERSION; step += 1) {
      // Migration step 11 (v12) rebuilds tables referenced by foreign keys; SQLite requires
      // toggling enforcement outside the transaction. Validate the rebuilt rows inside it.
      const rebuildsTables = step === 11;
      if (rebuildsTables) this.db.exec('PRAGMA foreign_keys = OFF');
      try {
        this.transaction(() => {
          // A failed rebuild rolls back. A restore must protect the source's
          // opt-outs and integrity state, not the transient state inside the transaction.
          const before = rebuildsTables ? { version: step, keepDisabled: explicitOptOuts(this.db) } : null;
          MIGRATIONS[step](this.db, options);
          if (rebuildsTables) checkReferences(this.db, before);
          this.db.exec(`PRAGMA application_id = ${APPLICATION_ID}; PRAGMA user_version = ${step + 1}`);
        });
      } finally {
        if (rebuildsTables) this.db.exec('PRAGMA foreign_keys = ON');
      }
    }
  }

  get version() { return this.db.prepare('PRAGMA user_version').get().user_version; }

  /** 'trigram' when notes have a full-text index, 'none' when search scans with LIKE. */
  get fts() { return this.db.prepare("SELECT value FROM meta WHERE key = 'fts'").get()?.value ?? 'none'; }

  /** Run `work` in one transaction: all of it is kept, or none of it if it throws. */
  transaction(work) { return this.#runTransaction(work, 'BEGIN IMMEDIATE'); }

  #runTransaction(work, begin) {
    if (this.db.isTransaction) return work();
    const previousRevision = this.#memoryRevision;
    this.db.exec(begin);
    try {
      const result = work();
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      this.db.exec('ROLLBACK');
      this.#memoryRevision = previousRevision;
      throw error;
    }
  }

  close() { if (this.db.isOpen) this.db.close(); }

  // Editor snapshots are valid only for this open library. TEMP state is not
  // copied into backups or exports, does not migrate old databases, and rolls
  // back with the write. Triggers also observe edits by the co-editing tool,
  // imports and cascades. A different connection's commit is a conservative
  // conflict (data_version); same-connection edits retire only affected tags.
  #editTags;

  withNoteEdits(work, { readOnly = false } = {}) {
    if (!this.#editTags) {
      let sql = `CREATE TEMP TABLE editor_tags (
        kind TEXT NOT NULL, target INTEGER NOT NULL, tag TEXT NOT NULL,
        PRIMARY KEY(kind, target)
      ) WITHOUT ROWID;`;
      for (const op of ['INSERT', 'UPDATE', 'DELETE']) {
        const row = op === 'DELETE' ? 'OLD' : 'NEW';
        sql += `
          CREATE TEMP TRIGGER editor_book_${op} AFTER ${op} ON main.notebooks BEGIN
            DELETE FROM editor_tags WHERE kind = 'book' AND target = ${row}.id;
            DELETE FROM editor_tags WHERE kind = 'deck' AND target = ${row}.id${op === 'UPDATE' ? ' AND NEW.title IS NOT OLD.title' : ''};
            ${op === 'UPDATE' ? '' : `DELETE FROM editor_tags WHERE kind = 'parent' AND target = ${row}.id;`}
          END;
          CREATE TEMP TRIGGER editor_note_${op} AFTER ${op} ON main.notes BEGIN
            DELETE FROM editor_tags WHERE kind = 'note' AND target = ${row}.id;
            DELETE FROM editor_tags WHERE kind = 'book' AND target = ${row}.notebook_id;
          END;
          CREATE TEMP TRIGGER editor_memory_${op} AFTER ${op} ON main.memories BEGIN
            DELETE FROM editor_tags WHERE kind = 'memory' AND target = ${row}.id;
            DELETE FROM editor_tags WHERE kind = 'memories' AND target = 1;
          END;
          CREATE TEMP TRIGGER editor_quiz_${op} AFTER ${op} ON main.quiz_questions BEGIN
            DELETE FROM editor_tags WHERE kind = 'quiz' AND target = ${row}.id;
          END;
          CREATE TEMP TRIGGER editor_card_${op} AFTER ${op} ON main.note_flashcards BEGIN
            DELETE FROM editor_tags WHERE kind IN ('book', 'deck') AND target = ${row}.notebook_id;
            ${op === 'UPDATE' ? "DELETE FROM editor_tags WHERE kind IN ('book', 'deck') AND target = OLD.notebook_id;" : ''}
          END;
          CREATE TEMP TRIGGER editor_visual_${op} AFTER ${op} ON main.learning_visuals BEGIN
            DELETE FROM editor_tags WHERE kind = 'visual' AND target = ${row}.id;
          END;
          CREATE TEMP TRIGGER editor_path_${op} AFTER ${op} ON main.mastery_paths BEGIN
            DELETE FROM editor_tags WHERE kind = 'path' AND target = ${row}.id;
            ${op === 'UPDATE' ? '' : `DELETE FROM editor_tags WHERE kind = 'pathIdentity' AND target = ${row}.id;`}
          END;
          CREATE TEMP TRIGGER editor_node_${op} AFTER ${op} ON main.mastery_nodes BEGIN
            DELETE FROM editor_tags WHERE kind = 'path' AND target = ${row}.path_id;
            ${op === 'UPDATE' ? "DELETE FROM editor_tags WHERE kind = 'path' AND target = OLD.path_id;" : ''}
          END;`;
      }
      // An answer, correction or rating consumes the practice snapshot, even for
      // a write by an older app or a tool. Trigger and touch roll back together.
      for (const table of ['quiz_attempts', 'quiz_review_events']) {
        sql += `
          CREATE TEMP TRIGGER editor_${table}_write AFTER INSERT ON main.${table} BEGIN
            DELETE FROM editor_tags WHERE kind = 'quiz' AND target = NEW.question_id;
          END;`;
      }
      this.#runTransaction(() => this.db.exec(sql), 'BEGIN');
      this.#editTags = {
        read: this.db.prepare('SELECT tag FROM temp.editor_tags WHERE kind = ? AND target = ?'),
        issue: this.db.prepare('INSERT INTO temp.editor_tags VALUES (?, ?, lower(hex(randomblob(16)))) RETURNING tag'),
        version: this.db.prepare('PRAGMA main.data_version'),
      };
    }
    // Reading may write TEMP tags but must not block a WAL writer. A checked
    // mutation locks main before checking, so nobody can write until it commits.
    return this.#runTransaction(() => {
      const { read, issue, version } = this.#editTags;
      const generation = version.get().data_version;
      const stamp = (kind, target) => `${generation}:${(read.get(kind, target) ?? issue.get(kind, target)).tag}`;
      const check = (kind, target, expected) => {
        const tag = read.get(kind, id(target))?.tag;
        if (!tag || expected !== `${generation}:${tag}`) {
          if (kind === 'memory' || kind === 'memories') {
            throw new LearningError('conflict', 'learning memories changed; review the list before trying again');
          }
          if (['path', 'pathIdentity', 'visual', 'deck'].includes(kind)) {
            throw new LearningError('conflict', 'the learning item changed; refresh and check the current item');
          }
          throw new LearningError('conflict', kind === 'quiz'
            ? 'the question or practice record changed; check the question before submitting again'
            : 'the note or notebook changed; refresh before editing');
        }
      };
      return work({
        check,
        book: (row) => ({ ...row, editIdentity: stamp('parent', row.id), editRevision: stamp('book', row.id) }),
        note: (row) => ({ ...row, editRevision: stamp('note', row.id) }),
        memory: (row) => ({ ...row, editRevision: stamp('memory', row.id) }),
        memorySnapshot: () => ({
          total: this.db.prepare('SELECT count(*) AS n FROM memories').get().n,
          revision: stamp('memories', 1),
        }),
        visual: (row) => ({ ...row, editRevision: stamp('visual', row.id) }),
        path: (row) => ({ ...row, editIdentity: stamp('pathIdentity', row.id), editRevision: stamp('path', row.id) }),
        deckRevision: (notebookId) => stamp('deck', notebookId),
        quizTarget: (questionId) => stamp('quiz', questionId),
      });
    }, readOnly ? 'BEGIN' : 'BEGIN IMMEDIATE');
  }

  // Notebooks

  listNotebooks() {
    return this.db.prepare(`
      SELECT b.*, (SELECT count(*) FROM notes n WHERE n.notebook_id = b.id) AS note_count
      FROM notebooks b ORDER BY b.updated_at DESC, b.id DESC
    `).all().map(notebookRow);
  }

  getNotebook(notebookId) {
    const row = this.db.prepare(`
      SELECT b.*, (SELECT count(*) FROM notes n WHERE n.notebook_id = b.id) AS note_count
      FROM notebooks b WHERE b.id = ?
    `).get(id(notebookId));
    if (!row) throw new LearningError('not-found', `no notebook ${notebookId}`);
    return notebookRow(row);
  }

  createNotebook({ title }) {
    const name = text(title, 'title', LIMITS.title).trim();
    if (!name) throw new LearningError('invalid', 'title is empty');
    const now = this.now();
    const { lastInsertRowid } = this.db.prepare(
      'INSERT INTO notebooks(title, created_at, updated_at) VALUES (?, ?, ?)',
    ).run(name, now, now);
    return this.getNotebook(Number(lastInsertRowid));
  }

  updateNotebook({ id: notebookId, title }) {
    const name = text(title, 'title', LIMITS.title).trim();
    if (!name) throw new LearningError('invalid', 'title is empty');
    const { changes } = this.db.prepare('UPDATE notebooks SET title = ?, updated_at = ? WHERE id = ?')
      .run(name, this.now(), id(notebookId));
    if (!changes) throw new LearningError('not-found', `no notebook ${notebookId}`);
    return this.getNotebook(notebookId);
  }

  /** Deletes the notebook and every note in it. */
  deleteNotebook({ id: notebookId }) {
    const { changes } = this.db.prepare('DELETE FROM notebooks WHERE id = ?').run(id(notebookId));
    if (!changes) throw new LearningError('not-found', `no notebook ${notebookId}`);
    return { deleted: true };
  }

  // Notes

  listNotes({ notebookId, limit = 100, offset = 0 }) {
    this.getNotebook(notebookId);
    const page = Math.min(Math.max(1, Number(limit) || 100), LIMITS.page);
    return this.db.prepare(`
      SELECT * FROM notes WHERE notebook_id = ? ORDER BY updated_at DESC, id DESC LIMIT ? OFFSET ?
    `).all(notebookId, page, Math.max(0, Number(offset) || 0)).map(noteRow);
  }

  getNote({ id: noteId }) {
    const row = this.db.prepare('SELECT * FROM notes WHERE id = ?').get(id(noteId));
    if (!row) throw new LearningError('not-found', `no note ${noteId}`);
    return noteRow(row);
  }

  createNote({ notebookId, title = '', body = '' }) {
    text(title, 'title', LIMITS.title);
    text(body, 'body', LIMITS.body);
    return this.transaction(() => {
      this.getNotebook(notebookId);
      const now = this.now();
      const { lastInsertRowid } = this.db.prepare(
        'INSERT INTO notes(notebook_id, title, body, created_at, updated_at) VALUES (?, ?, ?, ?, ?)',
      ).run(notebookId, title, body, now, now);
      this.db.prepare('UPDATE notebooks SET updated_at = ? WHERE id = ?').run(now, notebookId);
      return this.getNote({ id: Number(lastInsertRowid) });
    });
  }

  updateNote({ id: noteId, title, body }) {
    text(title, 'title', LIMITS.title, { required: false });
    text(body, 'body', LIMITS.body, { required: false });
    return this.transaction(() => {
      const note = this.getNote({ id: noteId });
      const now = this.now();
      this.db.prepare('UPDATE notes SET title = ?, body = ?, updated_at = ? WHERE id = ?')
        .run(title ?? note.title, body ?? note.body, now, noteId);
      this.db.prepare('UPDATE notebooks SET updated_at = ? WHERE id = ?').run(now, note.notebookId);
      return this.getNote({ id: noteId });
    });
  }

  deleteNote({ id: noteId }) {
    const { changes } = this.db.prepare('DELETE FROM notes WHERE id = ?').run(id(noteId));
    if (!changes) throw new LearningError('not-found', `no note ${noteId}`);
    return { deleted: true };
  }

  /**
   * Notes whose title or body holds every word of `query`, best first.
   * Trigram matches substrings of three characters or more, so a query with a shorter
   * word (most two-character Chinese words: 函数) scans with LIKE instead; so does every
   * query when the library has no full-text index.
   */
  searchNotes({ query, notebookId, limit = 50 }) {
    const terms = queryTerms(text(query, 'query', LIMITS.query));
    if (!terms.length) return { mode: 'none', results: [] };
    if (notebookId !== undefined) id(notebookId, 'notebookId');
    const page = Math.min(Math.max(1, Number(limit) || 50), LIMITS.page);
    const inBook = notebookId === undefined ? '' : ' AND n.notebook_id = ?';
    const extra = notebookId === undefined ? [] : [notebookId];
    let rows;
    let mode;
    if (this.fts === 'trigram' && terms.every((term) => codepoints(term) >= 3)) {
      mode = 'fts';
      const match = terms.map((term) => `"${term.replaceAll('"', '""')}"`).join(' AND ');
      rows = this.db.prepare(`
        SELECT n.* FROM notes_fts f JOIN notes n ON n.id = f.rowid
        WHERE notes_fts MATCH ?${inBook} ORDER BY bm25(notes_fts), n.updated_at DESC LIMIT ?
      `).all(match, ...extra, page);
    } else {
      mode = 'like';
      const escape = (term) => `%${term.replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
      const where = terms.map(() => "(n.title LIKE ? ESCAPE '\\' OR n.body LIKE ? ESCAPE '\\')").join(' AND ');
      const args = terms.flatMap((term) => [escape(term), escape(term)]);
      rows = this.db.prepare(`
        SELECT n.* FROM notes n WHERE ${where}${inBook} ORDER BY n.updated_at DESC, n.id DESC LIMIT ?
      `).all(...args, ...extra, page);
    }
    return {
      mode,
      results: rows.map((row) => ({
        id: row.id, notebookId: row.notebook_id, title: row.title, excerpt: excerpt(row.body, terms), updatedAt: row.updated_at,
      })),
    };
  }

  // Memories (the learner's long-term memory; not ds-bot's MEMORY.md)

  // A granted snapshot expires on successful memory changes or opt-out, even
  // if the setting is switched back on before the next request. A replacement
  // closes this connection. An external commit conservatively ends the grant.
  #memoryRevision = 0;
  memoryGrant() {
    const revision = this.#memoryRevision;
    try {
      const version = this.db.prepare('PRAGMA data_version');
      const initial = version.get().data_version;
      if (this.getSettings().injectMemories) return () => {
        if (!this.db.isOpen || revision !== this.#memoryRevision) return false;
        try { return version.get().data_version === initial; } catch { return false; }
      };
    } catch { /* A failed check must not suppress the mode or fail the turn. */ }
    return () => false;
  }

  listMemories({ limit = 200, offset = 0 } = {}) {
    const page = Math.min(Math.max(1, Number(limit) || 200), LIMITS.page);
    return this.db.prepare('SELECT * FROM memories ORDER BY updated_at DESC, id DESC LIMIT ? OFFSET ?')
      .all(page, Math.max(0, Number(offset) || 0)).map(memoryRow);
  }

  getMemory({ id: memoryId }) {
    const row = this.db.prepare('SELECT * FROM memories WHERE id = ?').get(id(memoryId));
    if (!row) throw new LearningError('not-found', `no memory ${memoryId}`);
    return memoryRow(row);
  }

  createMemory({ content, source = 'user', tier = 'L2', category = 'general', confidence = 0.8, evidence = [] }) {
    const value = text(content, 'content', LIMITS.memory).trim();
    if (!value) throw new LearningError('invalid', 'content is empty');
    if (!['user', 'agent'].includes(source)) throw new LearningError('invalid', "source must be 'user' or 'agent'");
    const tierVal = ['L1', 'L2', 'L3'].includes(tier) ? tier : 'L2';
    const catVal = text(String(category || 'general'), 'category', LIMITS.memoryCategory).trim() || 'general';
    const confVal = confidence === 0 ? 0 : Math.max(0, Math.min(1, Number(confidence) || 0.8));
    // Keep the existing UTF-16 limit without creating a lone high surrogate for Swift to repair.
    const evList = Array.isArray(evidence) ? evidence.slice(0, LIMITS.memoryEvidence).map((e) =>
      String(e).slice(0, LIMITS.memoryEvidenceLength).replace(/[\uD800-\uDBFF]$/, '')) : [];
    const now = this.now();
    const { lastInsertRowid } = this.db.prepare(
      'INSERT INTO memories(content, source, tier, category, confidence, evidence_json, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
    ).run(value, source, tierVal, catVal, confVal, JSON.stringify(evList), now, now);
    this.#memoryRevision++;
    return this.getMemory({ id: Number(lastInsertRowid) });
  }

  // L1 traces & L3 syntheses (DeepTutor multi-resolution memory)

  recordTrace({ surface, kind, label, payload = {} }) {
    const s = text(String(surface ?? ''), 'surface', 40).trim();
    const k = text(String(kind ?? ''), 'kind', 40).trim();
    const l = text(String(label ?? ''), 'label', 200).trim();
    if (!s || !k || !l) return null;
    const now = this.now();
    const rawPayload = JSON.stringify(payload ?? {}).slice(0, 2_000);
    const { lastInsertRowid } = this.db.prepare(
      'INSERT INTO memory_traces(surface, kind, label, payload_json, created_at) VALUES (?, ?, ?, ?, ?)',
    ).run(s, k, l, rawPayload, now);
    return { id: Number(lastInsertRowid), surface: s, kind: k, label: l, createdAt: now };
  }

  recentTraces({ days = 14, limit = 30, surface } = {}) {
    const span = Math.max(1, Math.min(Number(days) || 14, 90));
    const cap = Math.max(1, Math.min(Number(limit) || 30, 100));
    const now = this.now();
    const cutoff = now - span * DAY_MS;
    const rows = surface
      ? this.db.prepare('SELECT * FROM memory_traces WHERE created_at >= ? AND surface = ? ORDER BY created_at DESC, id DESC LIMIT ?').all(cutoff, String(surface), cap)
      : this.db.prepare('SELECT * FROM memory_traces WHERE created_at >= ? ORDER BY created_at DESC, id DESC LIMIT ?').all(cutoff, cap);
    return rows.map((row) => ({
      id: row.id,
      surface: row.surface,
      kind: row.kind,
      label: row.label,
      payload: JSON.parse(row.payload_json || '{}'),
      createdAt: row.created_at,
      daysAgo: Math.max(0, Math.floor((now - row.created_at) / DAY_MS)),
    }));
  }

  saveSynthesis({ summary, strengths = [], gaps = [], plan = [], traceCount = 0 }) {
    const body = text(String(summary ?? ''), 'summary', 4_000).trim();
    if (!body) throw new LearningError('invalid', 'summary is empty');
    const clean = (arr) => (Array.isArray(arr) ? arr.slice(0, 12).map((x) => String(x).slice(0, 240)) : []);
    const now = this.now();
    const { lastInsertRowid } = this.db.prepare(
      'INSERT INTO memory_syntheses(summary, strengths_json, gaps_json, plan_json, trace_count, created_at) VALUES (?, ?, ?, ?, ?, ?)',
    ).run(body, JSON.stringify(clean(strengths)), JSON.stringify(clean(gaps)), JSON.stringify(clean(plan)), Math.max(0, Number(traceCount) || 0), now);
    return this.latestSynthesis();
  }

  latestSynthesis() {
    const row = this.db.prepare('SELECT * FROM memory_syntheses ORDER BY created_at DESC, id DESC LIMIT 1').get();
    if (!row) return null;
    return {
      id: row.id,
      summary: row.summary,
      strengths: JSON.parse(row.strengths_json || '[]'),
      gaps: JSON.parse(row.gaps_json || '[]'),
      plan: JSON.parse(row.plan_json || '[]'),
      traceCount: row.trace_count,
      createdAt: row.created_at,
    };
  }

  // Knowledge collections (multi-KB grouping)

  listCollections() {
    return this.db.prepare(`
      SELECT c.*, (SELECT count(*) FROM kb_documents d WHERE d.collection_id = c.id) AS document_count
      FROM kb_collections c ORDER BY c.updated_at DESC, c.id DESC
    `).all().map((row) => ({
      id: row.id, name: row.name, description: row.description, documentCount: row.document_count ?? 0,
      createdAt: row.created_at, updatedAt: row.updated_at,
    }));
  }

  createCollection({ name, description = '' }) {
    const title = text(name, 'name', 100).trim();
    if (!title) throw new LearningError('invalid', 'name is empty');
    const desc = text(String(description ?? ''), 'description', 400).trim();
    const now = this.now();
    try {
      const { lastInsertRowid } = this.db.prepare(
        'INSERT INTO kb_collections(name, description, created_at, updated_at) VALUES (?, ?, ?, ?)',
      ).run(title, desc, now, now);
      return this.listCollections().find((c) => c.id === Number(lastInsertRowid));
    } catch (error) {
      if (/UNIQUE/i.test(String(error?.message))) throw new LearningError('conflict', `collection "${title}" already exists`);
      throw error;
    }
  }

  deleteCollection({ id: collectionId }) {
    const { changes } = this.db.prepare('DELETE FROM kb_collections WHERE id = ?').run(id(collectionId));
    if (!changes) throw new LearningError('not-found', `no collection ${collectionId}`);
    return { deleted: true };
  }

  updateMemory({ id: memoryId, content }) {
    const value = text(content, 'content', LIMITS.memory).trim();
    if (!value) throw new LearningError('invalid', 'content is empty');
    const { changes } = this.db.prepare('UPDATE memories SET content = ?, updated_at = ? WHERE id = ?')
      .run(value, this.now(), id(memoryId));
    if (!changes) throw new LearningError('not-found', `no memory ${memoryId}`);
    this.#memoryRevision++;
    return this.getMemory({ id: memoryId });
  }

  deleteMemory({ id: memoryId }) {
    const { changes } = this.db.prepare('DELETE FROM memories WHERE id = ?').run(id(memoryId));
    if (!changes) throw new LearningError('not-found', `no memory ${memoryId}`);
    this.#memoryRevision++;
    return { deleted: true };
  }

  /** Every learning memory, and nothing else: notes, notebooks and Bot memory stay. */
  clearMemories() {
    const { changes } = this.db.prepare('DELETE FROM memories').run();
    if (changes) this.#memoryRevision++;
    return { deleted: Number(changes) };
  }

  /** The newest `limit` memories, for picking what a turn gets (modes.mjs pickMemories). */
  recentMemories(limit = 500) {
    return this.db.prepare('SELECT * FROM memories ORDER BY updated_at DESC, id DESC LIMIT ?')
      .all(Math.max(1, Math.min(Number(limit) || 500, 5_000))).map(memoryRow);
  }

  // Settings (M2): kept in `meta`, inside the learning library, so the engine's settings
  // reset never moves them away and deleting learning data takes them too.

  taskEndSkillProposalPreference() {
    const value = this.db.prepare('SELECT value FROM meta WHERE key = ?').get('task_end_skill_proposals')?.value;
    return value === 'on' ? true : value === 'off' ? false : null;
  }

  getSettings() {
    const value = (key) => this.db.prepare('SELECT value FROM meta WHERE key = ?').get(key)?.value;
    return {
      injectMemories: value('inject_memories') !== 'off',
      appleEmbedding: value('kb_apple_embedding') !== 'off',
      researchWeb: value('research_web') !== 'off',
      taskEndSkillProposals: this.taskEndSkillProposalPreference(),
    };
  }

  /** Stored local choice, distinct from a default or an absent setting. */
  hasExplicitSetting(name) {
    return Object.hasOwn(SETTING_KEYS, name)
      && this.db.prepare('SELECT 1 FROM meta WHERE key = ?').get(SETTING_KEYS[name]) !== undefined;
  }

  /** Change the settings given; the rest keep their value. */
  updateSettings({ injectMemories, appleEmbedding, researchWeb, taskEndSkillProposals }) {
    const changes = Object.entries({ injectMemories, appleEmbedding, researchWeb, taskEndSkillProposals })
      .filter(([, value]) => value !== undefined);
    if (!changes.length) throw new LearningError('invalid', 'nothing to change: pass injectMemories, appleEmbedding, researchWeb or taskEndSkillProposals');
    for (const [name, value] of changes) {
      if (typeof value !== 'boolean') throw new LearningError('invalid', `${name} must be true or false`);
    }
    const put = this.db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)');
    for (const [name, value] of changes) {
      put.run(SETTING_KEYS[name], value ? 'on' : 'off');
      if (name === 'injectMemories' && !value) this.#memoryRevision++;
    }
    return this.getSettings();
  }

  /**
   * Minutes east of UTC of the phone's clock (480 in China), as the app last sent it with a
   * review or stats call; the engine's own until then. Review days and stats days are its
   * local days, also when the model grades (the engine may not know the phone's zone).
   */
  get tzOffset() {
    const saved = Number(this.db.prepare("SELECT value FROM meta WHERE key = 'tz_offset'").get()?.value);
    return Number.isInteger(saved) ? saved : -new Date(this.now()).getTimezoneOffset();
  }

  /** The offset to use for a call: the one given (kept for later), or the last one. */
  #clock(tzOffset) {
    if (tzOffset === undefined || tzOffset === null) return this.tzOffset;
    if (!Number.isInteger(tzOffset) || Math.abs(tzOffset) > 14 * 60) {
      throw new LearningError('invalid', 'tzOffset must be whole minutes east of UTC, from -840 to 840');
    }
    if (this.db.prepare("SELECT value FROM meta WHERE key = 'tz_offset'").get()?.value !== String(tzOffset)) {
      this.db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)').run('tz_offset', String(tzOffset));
    }
    return tzOffset;
  }

  // Session modes (M2)

  /** The learning mode of a session, or null for one not in a mode (never, or ended). */
  getSessionMode({ sessionId }) {
    const row = this.db.prepare('SELECT * FROM session_modes WHERE session_id = ? AND ended_at IS NULL').get(sessionKey(sessionId));
    return row ? { sessionId: row.session_id, mode: row.mode, announced: row.announced ?? null, updatedAt: row.updated_at } : null;
  }

  /**
   * Put a session in `mode` (again), or take it out of learning with `mode: null`: it then
   * stays on the learning record, and its next turn is told once that learning is over.
   */
  setSessionMode({ sessionId, mode }) {
    const key = sessionKey(sessionId);
    if (mode === null) {
      const now = this.now();
      this.db.prepare('UPDATE session_modes SET ended_at = ?, left_mode = mode, announced = NULL, updated_at = ? WHERE session_id = ? AND ended_at IS NULL')
        .run(now, now, key);
      return null;
    }
    if (!SESSION_MODES.includes(mode)) throw new LearningError('invalid', `mode must be one of ${SESSION_MODES.join(', ')} or null`);
    this.db.prepare(`
      INSERT INTO session_modes(session_id, mode, announced, updated_at) VALUES (?, ?, NULL, ?)
      ON CONFLICT(session_id) DO UPDATE SET
        announced = CASE WHEN session_modes.mode = excluded.mode AND session_modes.ended_at IS NULL THEN session_modes.announced ELSE NULL END,
        mode = excluded.mode,
        updated_at = excluded.updated_at,
        ended_at = NULL,
        hidden = 0,
        left_mode = NULL
    `).run(key, mode, this.now());
    return this.getSessionMode({ sessionId: key });
  }

  /** The mode an ended session left, if its model has not been told yet; telling is this call. */
  takeLeftMode({ sessionId }) {
    const key = sessionKey(sessionId);
    const row = this.db.prepare('SELECT left_mode FROM session_modes WHERE session_id = ? AND ended_at IS NOT NULL').get(key);
    if (!row?.left_mode) return null;
    this.db.prepare('UPDATE session_modes SET left_mode = NULL WHERE session_id = ?').run(key);
    return row.left_mode;
  }

  /** Record that the session has been given `mode`'s full instructions. */
  markAnnounced({ sessionId, mode }) {
    this.db.prepare('UPDATE session_modes SET announced = ? WHERE session_id = ? AND mode = ?')
      .run(mode, sessionKey(sessionId), mode);
  }

  /** The sessions in a learning mode, most recently set first. */
  listSessionModes({ limit = 100 } = {}) {
    const page = Math.min(Math.max(1, Number(limit) || 100), LIMITS.page);
    return this.db.prepare('SELECT * FROM session_modes WHERE ended_at IS NULL ORDER BY updated_at DESC, session_id LIMIT ?').all(page)
      .map((row) => ({ sessionId: row.session_id, mode: row.mode, announced: row.announced ?? null, updatedAt: row.updated_at }));
  }

  /** The learning record: sessions whose mode was ended, most recently ended first. */
  listLearningHistory({ limit = 100 } = {}) {
    const page = Math.min(Math.max(1, Number(limit) || 100), LIMITS.page);
    return this.db.prepare('SELECT * FROM session_modes WHERE ended_at IS NOT NULL AND hidden = 0 ORDER BY ended_at DESC, session_id LIMIT ?').all(page)
      .map((row) => ({ sessionId: row.session_id, mode: row.mode, endedAt: row.ended_at, updatedAt: row.updated_at }));
  }

  /** Take a session off the learning record. The session itself is not touched. */
  hideLearningHistory({ sessionId }) {
    const { changes } = this.db.prepare('UPDATE session_modes SET hidden = 1 WHERE session_id = ? AND ended_at IS NOT NULL AND hidden = 0').run(sessionKey(sessionId));
    if (!changes) throw new LearningError('not-found', 'that session is not on the learning record');
    return { hidden: true };
  }

  // Learning modes of Bots and group chats (schema 8)

  /** A Bot's or a group's learning mode, or null when it is not in one. */
  getOwnerMode({ kind, id: ownerId }) {
    const row = this.db.prepare('SELECT * FROM learning_owners WHERE kind = ? AND id = ? AND ended_at IS NULL').get(ownerKind(kind), sessionKey(ownerId));
    return row ? ownerRow(row) : null;
  }

  /** Put a Bot or a group in `mode`, or end it with `mode: null` (it stays on the record). */
  setOwnerMode({ kind, id: ownerId, mode }) {
    const k = ownerKind(kind);
    const key = sessionKey(ownerId);
    const now = this.now();
    if (mode === null) {
      this.db.prepare('UPDATE learning_owners SET ended_at = ?, updated_at = ? WHERE kind = ? AND id = ? AND ended_at IS NULL').run(now, now, k, key);
      return null;
    }
    if (!SESSION_MODES.includes(mode)) throw new LearningError('invalid', `mode must be one of ${SESSION_MODES.join(', ')} or null`);
    this.db.prepare(`
      INSERT INTO learning_owners(kind, id, mode, updated_at) VALUES (?, ?, ?, ?)
      ON CONFLICT(kind, id) DO UPDATE SET mode = excluded.mode, updated_at = excluded.updated_at, ended_at = NULL, hidden = 0
    `).run(k, key, mode, now);
    return this.getOwnerMode({ kind: k, id: key });
  }

  /** Bots and groups in a learning mode, most recently set first. */
  listOwnerModes() {
    return this.db.prepare('SELECT * FROM learning_owners WHERE ended_at IS NULL ORDER BY updated_at DESC, kind, id').all().map(ownerRow);
  }

  /** Bots and groups whose learning mode was ended, most recently ended first. */
  listOwnerHistory() {
    return this.db.prepare('SELECT * FROM learning_owners WHERE ended_at IS NOT NULL AND hidden = 0 ORDER BY ended_at DESC, kind, id').all().map(ownerRow);
  }

  hideOwnerHistory({ kind, id: ownerId }) {
    const { changes } = this.db.prepare('UPDATE learning_owners SET hidden = 1 WHERE kind = ? AND id = ? AND ended_at IS NOT NULL AND hidden = 0').run(ownerKind(kind), sessionKey(ownerId));
    if (!changes) throw new LearningError('not-found', 'that Bot or group is not on the learning record');
    return { hidden: true };
  }

  /**
   * What one Session of an owner was given: `announced` ("<mode>:<role>" of the full note it
   * had) and `toldEndAt` (the ending it was told about). Null for a Session never seen.
   */
  ownerSession({ kind, id: ownerId, sessionId }) {
    const row = this.db.prepare('SELECT announced, told_end_at FROM learning_owner_sessions WHERE kind = ? AND id = ? AND session_id = ?')
      .get(ownerKind(kind), sessionKey(ownerId), sessionKey(sessionId));
    return row ? { announced: row.announced ?? null, toldEndAt: row.told_end_at ?? null } : null;
  }

  markOwnerSession({ kind, id: ownerId, sessionId, announced, toldEndAt }) {
    this.db.prepare(`
      INSERT INTO learning_owner_sessions(kind, id, session_id, announced, told_end_at) VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(kind, id, session_id) DO UPDATE SET announced = excluded.announced, told_end_at = excluded.told_end_at
    `).run(ownerKind(kind), sessionKey(ownerId), sessionKey(sessionId), announced ?? null, toldEndAt ?? null);
  }

  /** The owner's row whatever its state (for the ending note), or null. */
  ownerRecord({ kind, id: ownerId }) {
    const row = this.db.prepare('SELECT * FROM learning_owners WHERE kind = ? AND id = ?').get(ownerKind(kind), sessionKey(ownerId));
    return row ? ownerRow(row) : null;
  }

  // Knowledge base (M3)

  /** 'trigram' when chunks have a full-text index, 'none' when keyword search scans with LIKE. */
  get kbFts() { return this.db.prepare("SELECT value FROM meta WHERE key = 'kb_fts'").get()?.value ?? 'none'; }

  listDocuments() {
    return this.db.prepare('SELECT d.*, EXISTS(SELECT 1 FROM kb_pdf_sources p WHERE p.document_id = d.id) AS has_pdf FROM kb_documents d ORDER BY updated_at DESC, id DESC').all().map(documentRow);
  }

  getDocument({ id: documentId, sourceRevision }) {
    const row = this.db.prepare('SELECT d.*, EXISTS(SELECT 1 FROM kb_pdf_sources p WHERE p.document_id = d.id) AS has_pdf FROM kb_documents d WHERE id = ?').get(id(documentId));
    if (!row) throw new LearningError('not-found', `no document ${documentId}`);
    checkSourceRevision(row, sourceRevision);
    return documentRow(row);
  }

  /**
   * Store a document as its chunks. `text` is the document's text: the file itself for
   * txt and md, or the text already extracted by PDFKit or OCR for a PDF.
   */
  importDocument({ title, kind, text: body, sourceName = '', collectionId = null, markdown = false, sections, parser = '', sourceToken }) {
    const name = text(title, 'title', LIMITS.title).trim();
    if (!name) throw new LearningError('invalid', 'title is empty');
    if (!DOCUMENT_KINDS.includes(kind)) throw new LearningError('invalid', `kind must be one of ${DOCUMENT_KINDS.join(', ')}`);
    text(sourceName, 'sourceName', LIMITS.title);
    const colId = collectionId === null || collectionId === undefined ? null : id(collectionId, 'collectionId');
    const content = text(body ?? '', 'text', LIMITS.document).replace(/\r\n?/g, '\n');
    if (!content.trim() && sections === undefined) {
      if (kind === 'pdf') throw new LearningError('unsupported', 'no text was supplied or extracted for this PDF');
      throw new LearningError('invalid', 'the document has no text');
    }
    const useMarkdown = kind === 'md' || markdown === true;
    const chunks = sections === undefined ? chunkText(content, { markdown: useMarkdown }) : pdfSectionChunks(sections, useMarkdown);
    const parserName = text(parser, 'parser', 40);
    const original = sourceToken === undefined ? null : this.#readStagedPDF(sourceToken);
    return this.transaction(() => {
      const now = this.now();
      const { lastInsertRowid } = this.db.prepare(`
        INSERT INTO kb_documents(title, kind, source_name, chars, chunk_count, collection_id, created_at, updated_at, parser, source_revision)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).run(name, kind, sourceName, sections === undefined ? codepoints(content) : (chunks.at(-1)?.end ?? 0),
        chunks.length, colId, now, now, parserName, randomBytes(16).toString('hex'));
      const documentId = Number(lastInsertRowid);
      const insert = this.db.prepare(
        'INSERT INTO kb_chunks(document_id, ordinal, start, end, heading, text, page_start, page_end) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      );
      for (const chunk of chunks) {
        insert.run(documentId, chunk.ordinal, chunk.start, chunk.end, chunk.heading, chunk.text, chunk.pageStart ?? null, chunk.pageEnd ?? null);
      }
      if (original) this.db.prepare('INSERT INTO kb_pdf_sources(document_id, data) VALUES (?, ?)').run(documentId, original);
      return this.getDocument({ id: documentId });
    });
  }

  #readStagedPDF(token) {
    if (typeof token !== 'string' || !/^[a-f0-9-]{36}$/i.test(token)) throw new LearningError('invalid', 'invalid PDF source token');
    const file = path.join(path.dirname(this.file), 'pdf-imports', `${token}.pdf`);
    let data;
    try {
      const stat = fs.lstatSync(file);
      if (!stat.isFile() || stat.size > MAX_KB_PDF_BYTES) throw new Error('invalid file size');
      data = fs.readFileSync(file);
    } catch {
      throw new LearningError('invalid', '无法保存原始 PDF，请重新选择文件。');
    }
    if (data.byteLength > MAX_KB_PDF_BYTES || !data.subarray(0, 1024).includes(Buffer.from('%PDF-'))) {
      throw new LearningError('invalid', '无效的原始 PDF。');
    }
    return data;
  }

  documentPDF({ id: documentId, sourceRevision }) {
    const row = this.db.prepare(`
      SELECT p.data, d.source_revision FROM kb_pdf_sources p JOIN kb_documents d ON d.id = p.document_id WHERE d.id = ?
    `).get(id(documentId));
    if (!row) throw new LearningError('not-found', '这份资料没有保存原始 PDF。');
    checkSourceRevision(row, sourceRevision);
    return row.data;
  }

  /** Deletes the document, its chunks and their vectors. */
  deleteDocument({ id: documentId }) {
    const { changes } = this.db.prepare('DELETE FROM kb_documents WHERE id = ?').run(id(documentId));
    if (!changes) throw new LearningError('not-found', `no document ${documentId}`);
    return { deleted: true };
  }

  getChunk({ id: chunkId, documentId, sourceRevision }) {
    const row = this.db.prepare(`
      SELECT c.*, d.title AS document_title, d.chunk_count, d.source_revision FROM kb_chunks c JOIN kb_documents d ON d.id = c.document_id
      WHERE c.id = ?
    `).get(id(chunkId));
    if (!row) throw new LearningError('not-found', `no chunk ${chunkId}`);
    if (documentId !== undefined && id(documentId, 'documentId') !== row.document_id) {
      throw new LearningError('conflict', 'the cited knowledge source has changed');
    }
    checkSourceRevision(row, sourceRevision);
    return chunkHit(row);
  }

  /**
   * Chunks that have no vector for `model` yet (or, with `modelPrefix`, for any model
   * starting with it), oldest first, for whoever makes vectors. `documentId` narrows it.
   */
  pendingVectors({ model, modelPrefix, documentId, sourceRevision, limit = 64 }) {
    const page = Math.min(Math.max(1, Number(limit) || 64), LIMITS.vectorBatch);
    let match;
    let key;
    if (modelPrefix !== undefined) {
      key = `${modelName(modelPrefix).replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
      match = "v.model LIKE ? ESCAPE '\\'";
    } else {
      key = modelName(model);
      match = 'v.model = ?';
    }
    const inDoc = documentId === undefined ? '' : ' AND c.document_id = ?';
    const extra = documentId === undefined ? [] : [id(documentId, 'documentId')];
    if (sourceRevision !== undefined) {
      validateSourceRevision(sourceRevision);
      extra.push(sourceRevision);
    }
    return this.db.prepare(`
      SELECT c.id, c.text, d.source_revision FROM kb_chunks c JOIN kb_documents d ON d.id = c.document_id
      WHERE NOT EXISTS (SELECT 1 FROM kb_vectors v WHERE v.chunk_id = c.id AND ${match})${inDoc}${sourceRevision === undefined ? '' : ' AND d.source_revision = ?'}
      ORDER BY c.id LIMIT ?
    `).all(key, ...extra, page).map((row) => ({ chunkId: row.id, text: row.text, sourceRevision: row.source_revision }));
  }

  /** Record what the engine found out about a document for Apple's embedding. */
  setDocumentEmbedding({ id: documentId, language, status }) {
    if (language !== undefined && (typeof language !== 'string' || language.length > 35)) {
      throw new LearningError('invalid', 'language must be a BCP-47 code');
    }
    if (status !== undefined && !['', 'ok', 'unavailable', 'failed'].includes(status)) {
      throw new LearningError('invalid', 'status must be "", ok, unavailable or failed');
    }
    const current = this.getDocument({ id: documentId });
    this.db.prepare('UPDATE kb_documents SET language = ?, embedding_status = ? WHERE id = ?')
      .run(language ?? current.language, status ?? current.embeddingStatus, documentId);
    return this.getDocument({ id: documentId });
  }

  /** Documents whose chunks still lack an Apple vector and that are worth trying. */
  documentsToEmbed(prefix) {
    const key = `${modelName(prefix).replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
    return this.db.prepare(`
      SELECT d.* FROM kb_documents d
      WHERE d.embedding_status NOT IN ('unavailable', 'failed') AND EXISTS (
        SELECT 1 FROM kb_chunks c WHERE c.document_id = d.id AND NOT EXISTS (
          SELECT 1 FROM kb_vectors v WHERE v.chunk_id = c.id AND v.model LIKE ? ESCAPE '\\'))
      ORDER BY d.id
    `).all(key).map(documentRow);
  }

  /** The models that have vectors, with their length. */
  vectorModels() {
    return this.db.prepare('SELECT model, dims FROM kb_vectors GROUP BY model, dims ORDER BY model').all()
      .map((row) => ({ model: row.model, dims: row.dims }));
  }

  /**
   * Store vectors made by `model`. Every vector of one model has the same length; the
   * first stored fixes it. Skip deleted chunks and mismatched document revisions.
   */
  putVectors({ model, items }) {
    const key = modelName(model);
    if (!Array.isArray(items) || items.length > LIMITS.vectorBatch) {
      throw new LearningError('invalid', `items must be an array of at most ${LIMITS.vectorBatch}`);
    }
    return this.transaction(() => {
      let dims = this.db.prepare('SELECT dims FROM kb_vectors WHERE model = ? LIMIT 1').get(key)?.dims;
      const current = this.db.prepare('SELECT d.source_revision FROM kb_chunks c JOIN kb_documents d ON d.id = c.document_id WHERE c.id = ?');
      const put = this.db.prepare('INSERT OR REPLACE INTO kb_vectors(chunk_id, model, dims, vector) VALUES (?, ?, ?, ?)');
      let stored = 0;
      for (const item of items) {
        const chunkId = id(item?.chunkId, 'chunkId');
        const row = current.get(chunkId);
        if (item.sourceRevision !== undefined) {
          validateSourceRevision(item.sourceRevision);
          if (item.sourceRevision !== row?.source_revision) continue;
        }
        const vector = item?.vector;
        if (!Array.isArray(vector) || !vector.length || vector.length > LIMITS.dims) {
          throw new LearningError('invalid', `vector must be an array of 1 to ${LIMITS.dims} numbers`);
        }
        dims ??= vector.length;
        if (vector.length !== dims) throw new LearningError('invalid', `${key} vectors have ${dims} dimensions, not ${vector.length}`);
        let blob;
        try { blob = vectorToBlob(vector); } catch (error) { throw new LearningError('invalid', error.message); }
        if (!row) continue;
        put.run(chunkId, key, dims, blob);
        stored += 1;
      }
      return { stored, dims: dims ?? null };
    });
  }

  /** Vector coverage per model: how many chunks have one, out of all chunks. */
  vectorStatus() {
    const chunks = this.db.prepare('SELECT count(*) AS n FROM kb_chunks').get().n;
    const models = this.db.prepare('SELECT model, dims, count(*) AS n FROM kb_vectors GROUP BY model, dims ORDER BY model').all()
      .map((row) => ({ model: row.model, dims: row.dims, chunks: row.n }));
    return { chunks, models };
  }

  /** Forget every vector of `model` (a model the user no longer uses, or one that changed). */
  clearVectors({ model }) {
    const { changes } = this.db.prepare('DELETE FROM kb_vectors WHERE model = ?').run(modelName(model));
    return { deleted: Number(changes) };
  }

  /** Pin only identities (not excerpts) for scoped searches that wait for embeddings. */
  knowledgeScopeRevisions({ documentIds, collectionId }) {
    const params = [], clauses = [];
    if (documentIds !== undefined) {
      const docs = checkedDocumentIds(documentIds);
      if (!docs.length) return new Map();
      params.push(...docs);
      clauses.push(`id IN (${docs.map(() => '?').join(', ')})`);
    }
    if (collectionId != null) {
      params.push(id(collectionId, 'collectionId'));
      clauses.push('collection_id = ?');
    }
    if (!clauses.length) return null;
    const revisions = new Map();
    const sql = 'SELECT id, source_revision FROM kb_documents WHERE ' + clauses.join(' AND ');
    for (const doc of this.db.prepare(sql).iterate(...params)) revisions.set(doc.id, doc.source_revision);
    return revisions;
  }

  /**
   * Chunks for `query`, best first, each with its citation. Keyword search always runs
   * (trigram FTS when every word has three characters or more, LIKE otherwise, the same
   * rule as notes). When `vector` and `model` are given and chunks have vectors for that
   * model, a cosine ranking runs too and the two are fused by reciprocal rank.
   */
  searchKnowledge({ query, vector, model, queryVectors, documentIds, collectionId, limit = 8 }, { researchFallback = false, scopeRevisions } = {}) {
    const terms = queryTerms(text(query, 'query', LIMITS.query));
    const page = Math.min(Math.max(1, Number(limit) || 8), 50);
    let inDocs = '';
    let docArgs = [];
    if (documentIds !== undefined) {
      docArgs = checkedDocumentIds(documentIds);
      if (!docArgs.length) return { mode: 'none', results: [] };
      inDocs = ` AND c.document_id IN (${docArgs.map(() => '?').join(', ')})`;
    }
    if (collectionId !== undefined && collectionId !== null) {
      inDocs += ' AND c.document_id IN (SELECT id FROM kb_documents WHERE collection_id = ?)';
      docArgs.push(id(collectionId, 'collectionId'));
    }
    const pool = 50;
    let keywordMode = 'none';
    const lookup = words => {
      if (this.kbFts === 'trigram' && words.every((term) => codepoints(term) >= 3)) {
        keywordMode = 'fts';
        const match = words.map((term) => `"${term.replaceAll('"', '""')}"`).join(' AND ');
        return this.db.prepare(`
          SELECT c.id FROM kb_chunks_fts f JOIN kb_chunks c ON c.id = f.rowid
          WHERE kb_chunks_fts MATCH ?${inDocs} ORDER BY bm25(kb_chunks_fts), c.id LIMIT ?
        `).all(match, ...docArgs, pool).map((row) => row.id);
      } else {
        keywordMode = 'like';
        const escape = (term) => `%${term.replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
        const where = words.map(() => "(c.text LIKE ? ESCAPE '\\' OR c.heading LIKE ? ESCAPE '\\')").join(' AND ');
        return this.db.prepare(`SELECT c.id FROM kb_chunks c WHERE ${where}${inDocs} ORDER BY c.document_id, c.ordinal LIMIT ?`)
          .all(...words.flatMap((term) => [escape(term), escape(term)]), ...docArgs, pool).map((row) => row.id);
      }
    };
    let keyword = terms.length ? lookup(terms) : [];
    if (!keyword.length) {
      const subject = definitionSubject(query);
      if (subject) keyword = lookup([subject]);
    }
    // Model queries often combine the names of several sources. Keep exact hits
    // first; only a research miss may relax the conjunction, within the same scope.
    if (researchFallback && !keyword.length && terms.length >= 3) {
      const words = [...new Set(terms.map(t => t.toLowerCase()))]
        .filter(t => codepoints(t) >= 2 && /[\p{L}\p{N}]/u.test(t));
      if (words.length >= 3) {
        const indexed = this.kbFts === 'trigram' && words.every(t => codepoints(t) >= 3);
        const match = words.map(t => `"${t.replaceAll('"', '""')}"`).join(' OR ');
        const filter = indexed ? 'c.id IN (SELECT rowid FROM kb_chunks_fts WHERE kb_chunks_fts MATCH ?)' : '1';
        const hits = words.map(() => `(c.text LIKE ? ESCAPE '\\' OR coalesce(c.heading,'') LIKE ? ESCAPE '\\')`).join(' + ');
        const patterns = words.map(t => `%${t.replace(/[\\%_]/g, c => `\\${c}`)}%`);
        keyword = this.db.prepare(`
          SELECT c.id, ${hits} AS matched_terms FROM kb_chunks c WHERE ${filter}${inDocs}
          AND matched_terms >= 2 ORDER BY matched_terms DESC, c.id LIMIT ?
        `).all(...patterns.flatMap(t => [t, t]), ...(indexed ? [match] : []), ...docArgs, pool).map(row => row.id);
      }
    }
    let semantic = [];
    const queries = [];
    if (vector !== undefined) queries.push({ model, vector });
    if (queryVectors !== undefined) {
      if (!Array.isArray(queryVectors) || queryVectors.length > 8) throw new LearningError('invalid', 'queryVectors must be an array of at most 8');
      queries.push(...queryVectors);
    }
    const rankings = [];
    for (const entry of queries) {
      const key = modelName(entry?.model);
      if (!Array.isArray(entry.vector) || !entry.vector.length) throw new LearningError('invalid', 'vector must be a non-empty array of numbers');
      const query32 = Float32Array.from(entry.vector, Number);
      const rows = this.db.prepare(`
        SELECT v.chunk_id, v.dims, v.vector FROM kb_vectors v JOIN kb_chunks c ON c.id = v.chunk_id WHERE v.model = ?${inDocs}
      `).all(key, ...docArgs);
      if (rows.length && rows[0].dims !== query32.length) {
        throw new LearningError('invalid', `${key} vectors have ${rows[0].dims} dimensions, the query has ${query32.length}`);
      }
      rankings.push(rows
        .map((row) => ({ id: row.chunk_id, score: cosine(query32, blobToVector(row.vector)) }))
        .filter((ranked) => ranked.score > 0)
        .sort((a, b) => b.score - a.score || a.id - b.id)
        .slice(0, pool)
        .map((ranked) => ranked.id));
    }
    semantic = rankings.flat();
    const mode = queries.length ? 'hybrid' : keywordMode;
    if (!keyword.length && !semantic.length) return { mode, results: [] };
    const fused = !queries.length ? keyword.map((chunkId, i) => ({ id: chunkId, score: 1 / (60 + i + 1) }))
      : fuseRanks([keyword, ...rankings]);
    const get = this.db.prepare(`
      SELECT c.*, d.title AS document_title, d.chunk_count, d.source_revision FROM kb_chunks c JOIN kb_documents d ON d.id = c.document_id
      WHERE c.id = ?
    `);
    // Only publish sources that were selected before awaiting embeddings.
    // A deleted document's integer ID can already belong to another file.
    const results = [];
    for (const { id: chunkId, score } of fused) {
      const row = get.get(chunkId);
      if (scopeRevisions && scopeRevisions.get(row.document_id) !== row.source_revision) continue;
      results.push({ ...citationOf(chunkHit(row)), score: Number(score.toFixed(6)) });
      if (results.length >= page) break;
    }
    return { mode, results };
  }

  // Question bank (M4)

  /** Wrap quiz.mjs's validation errors as library errors. */
  #quiz(work) {
    try {
      return work();
    } catch (error) {
      if (error instanceof QuizError) throw new LearningError('invalid', error.message);
      throw error;
    }
  }

  /** Save questions in one transaction: all of them or none. */
  saveQuestions({ questions, source = 'model', sessionId }) {
    if (!Array.isArray(questions) || !questions.length || questions.length > QUIZ_LIMITS.batch) {
      throw new LearningError('invalid', `questions must be an array of 1 to ${QUIZ_LIMITS.batch}`);
    }
    if (!['model', 'user'].includes(source)) throw new LearningError('invalid', "source must be 'model' or 'user'");
    const session = sessionId === undefined ? null : sessionKey(sessionId);
    const normalized = this.#quiz(() => questions.map((q, i) => {
      try { return normalizeQuestion(q); } catch (error) { throw new QuizError(`question ${i + 1}: ${error.message}`); }
    }));
    return this.transaction(() => {
      const now = this.now();
      const insert = this.db.prepare(`
        INSERT INTO quiz_questions(kind, prompt, options, answer, explanation, topic, source, session_id, difficulty, knowledge_point, source_ref, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `);
      return normalized.map((q) => {
        const { lastInsertRowid } = insert.run(
          q.kind, q.prompt, JSON.stringify(q.options), q.answer, q.explanation, q.topic, source, session,
          q.difficulty ?? 'medium', q.knowledgePoint ?? '', q.sourceRef ?? '', now,
        );
        return this.getQuestion({ id: Number(lastInsertRowid) });
      });
    });
  }

  practiceQuestion({ id: questionId, withAnswer }) {
    return this.withNoteEdits((edits) => {
      const question = this.getQuestion({ id: questionId, withAnswer });
      return { ...question, writeTarget: edits.quizTarget(question.id) };
    }, { readOnly: true });
  }

  getQuestion({ id: questionId, withAnswer = true }) {
    const row = this.db.prepare(`
      SELECT q.*, m.streak AS mistake_streak, m.due_at AS mistake_due, m.ease AS mistake_ease,
        m.interval_days AS mistake_interval, m.lapses AS mistake_lapses, m.last_rating AS mistake_rating,
        m.question_id IS NOT NULL AS in_mistakes,
        (SELECT count(*) FROM quiz_attempts a WHERE a.question_id = q.id) AS attempts,
        (SELECT a.verdict FROM quiz_attempts a WHERE a.question_id = q.id ORDER BY a.created_at DESC, a.id DESC LIMIT 1) AS last_verdict
      FROM quiz_questions q LEFT JOIN quiz_mistakes m ON m.question_id = q.id WHERE q.id = ?
    `).get(id(questionId));
    if (!row) throw new LearningError('not-found', `no question ${questionId}`);
    return questionRow(row, withAnswer);
  }

  /**
   * Questions newest first; `topic` filters, `mistakes: true` lists the mistake book, `due:
   * true` only its questions up for review now, the longest due first.
   */
  listQuestions({ topic, mistakes = false, due = false, limit = 100, offset = 0, withAnswer = false } = {}, asOf) {
    const page = Math.min(Math.max(1, Number(limit) || 100), LIMITS.page);
    const where = [];
    const args = [];
    if (topic !== undefined) { where.push('q.topic = ?'); args.push(text(topic, 'topic', QUIZ_LIMITS.topic).trim()); }
    if (mistakes || due) where.push('m.question_id IS NOT NULL');
    if (due) { where.push('coalesce(m.due_at, 0) <= ?'); args.push(asOf ?? this.now()); }
    const order = due ? 'coalesce(m.due_at, 0), m.added_at, q.id,' : mistakes ? 'm.added_at DESC,' : '';
    return this.db.prepare(`
      SELECT q.*, m.streak AS mistake_streak, m.due_at AS mistake_due, m.ease AS mistake_ease,
        m.interval_days AS mistake_interval, m.lapses AS mistake_lapses, m.last_rating AS mistake_rating,
        m.question_id IS NOT NULL AS in_mistakes,
        (SELECT count(*) FROM quiz_attempts a WHERE a.question_id = q.id) AS attempts,
        (SELECT a.verdict FROM quiz_attempts a WHERE a.question_id = q.id ORDER BY a.created_at DESC, a.id DESC LIMIT 1) AS last_verdict
      FROM quiz_questions q LEFT JOIN quiz_mistakes m ON m.question_id = q.id
      ${where.length ? `WHERE ${where.join(' AND ')}` : ''}
      ORDER BY ${order} q.created_at DESC, q.id DESC LIMIT ? OFFSET ?
    `).all(...args, page, Math.max(0, Number(offset) || 0)).map((row) => questionRow(row, withAnswer));
  }

  /**
   * Today's review (D53): the mistake-book questions due now (no answers), how many there
   * are, and when every question in the book comes due (`dueTimes`, soonest first), which the
   * widget counts from as the days go by. `tzOffset`: the phone's (`tzOffset` getter).
   */
  reviewPlan({ tzOffset, limit = 50 } = {}) {
    const zone = this.#clock(tzOffset);
    const now = this.now();
    // Page the prompts, never the widget's calendar. Use the same instant
    // for the count and the page even when a review comes due mid-request.
    const dueTimes = this.db.prepare('SELECT coalesce(due_at, 0) AS t FROM quiz_mistakes ORDER BY t').all().map(row => row.t);
    const firstFuture = dueTimes.findIndex(t => t > now);
    return {
      now,
      tzOffset: zone,
      due: firstFuture < 0 ? dueTimes.length : firstFuture,
      total: dueTimes.length,
      dueTimes,
      questions: this.listQuestions({ due: true, limit }, now),
    };
  }

  /**
   * 学习统计: graded answers per local day over the last `days` (14), days studied in a row,
   * totals, and the most practised topics. A day counts as studied when a question was
   * answered, a note written, a learning memory saved or a research started on it.
   */
  learningStats({ tzOffset, days = 14 } = {}) {
    const zone = this.#clock(tzOffset);
    const span = Math.min(Math.max(1, Number.isInteger(days) ? days : 14), 90);
    const now = this.now();
    const today = dayStart(now, zone);
    const from = today - (span - 1) * DAY_MS;
    const perDay = Array.from({ length: span }, (_, i) => ({ day: from + i * DAY_MS, attempts: 0, correct: 0 }));
    for (const row of this.db.prepare('SELECT verdict, created_at FROM quiz_attempts WHERE created_at >= ?').all(from)) {
      const slot = perDay[Math.round((dayStart(row.created_at, zone) - from) / DAY_MS)];
      if (!slot) continue;
      slot.attempts += 1;
      if (row.verdict === 'correct') slot.correct += 1;
    }
    const since = today - 400 * DAY_MS;
    const studied = new Set();
    for (const sql of [
      'SELECT created_at AS t FROM quiz_attempts WHERE created_at >= ?',
      'SELECT updated_at AS t FROM notes WHERE updated_at >= ?',
      'SELECT created_at AS t FROM memories WHERE created_at >= ?',
      'SELECT created_at AS t FROM research_jobs WHERE created_at >= ?',
    ]) for (const row of this.db.prepare(sql).all(since)) studied.add(dayStart(row.t, zone));
    // Today not studied yet does not break the run: it counts up to yesterday.
    let day = studied.has(today) ? today : today - DAY_MS;
    let streak = 0;
    while (studied.has(day)) { streak += 1; day -= DAY_MS; }
    const count = (sql, ...args) => this.db.prepare(sql).get(...args).n;
    const totals = {
      questions: count('SELECT count(*) AS n FROM quiz_questions'),
      attempts: count('SELECT count(*) AS n FROM quiz_attempts'),
      correct: count("SELECT count(*) AS n FROM quiz_attempts WHERE verdict = 'correct'"),
      mistakes: count('SELECT count(*) AS n FROM quiz_mistakes'),
      dueNow: count('SELECT count(*) AS n FROM quiz_mistakes WHERE coalesce(due_at, 0) <= ?', now),
      dueThisWeek: count('SELECT count(*) AS n FROM quiz_mistakes WHERE coalesce(due_at, 0) < ?', today + 7 * DAY_MS),
      // Once answered short of correct and out of the mistake book now.
      mastered: count(`SELECT count(*) AS n FROM quiz_questions q
        WHERE EXISTS (SELECT 1 FROM quiz_attempts a WHERE a.question_id = q.id AND a.verdict <> 'correct')
          AND NOT EXISTS (SELECT 1 FROM quiz_mistakes m WHERE m.question_id = q.id)`),
      notes: count('SELECT count(*) AS n FROM notes'),
      memories: count('SELECT count(*) AS n FROM memories'),
      documents: count('SELECT count(*) AS n FROM kb_documents'),
      research: count("SELECT count(*) AS n FROM research_jobs WHERE status = 'done'"),
    };
    const topics = this.db.prepare(`
      SELECT q.topic, count(DISTINCT q.id) AS questions, count(a.id) AS attempts,
        coalesce(sum(a.verdict = 'correct'), 0) AS correct,
        (SELECT count(*) FROM quiz_mistakes m JOIN quiz_questions q2 ON q2.id = m.question_id WHERE q2.topic = q.topic) AS mistakes
      FROM quiz_questions q LEFT JOIN quiz_attempts a ON a.question_id = q.id
      GROUP BY q.topic ORDER BY attempts DESC, questions DESC, q.topic LIMIT 12
    `).all().map((row) => ({ topic: row.topic, questions: row.questions, attempts: row.attempts, correct: row.correct, mistakes: row.mistakes }));
    return { now, tzOffset: zone, days: perDay, streakDays: streak, studiedToday: studied.has(today), totals, topics };
  }

  /** Topics with their question and mistake counts. */
  quizTopics() {
    return this.db.prepare(`
      SELECT q.topic, count(*) AS questions, count(m.question_id) AS mistakes
      FROM quiz_questions q LEFT JOIN quiz_mistakes m ON m.question_id = q.id GROUP BY q.topic ORDER BY q.topic
    `).all().map((row) => ({ topic: row.topic, questions: row.questions, mistakes: row.mistakes }));
  }

  deleteQuestion({ id: questionId }) {
    const { changes } = this.db.prepare('DELETE FROM quiz_questions WHERE id = ?').run(id(questionId));
    if (!changes) throw new LearningError('not-found', `no question ${questionId}`);
    return { deleted: true };
  }

  /**
   * Grade an answer, record it, and move the question in or out of the mistake book, in
   * one transaction. `judged` is the model's own verdict for a short answer;
   * `gradedBy: 'user'` with `judged` is the learner overruling the grade in the app.
   */
  answerQuestion({ id: questionId, answer, judged, gradedBy, tzOffset, modelScore, writeTarget }) {
    if (writeTarget !== undefined) {
      return this.withNoteEdits((edits) => {
        edits.check('quiz', questionId, writeTarget);
        const result = this.answerQuestion({ id: questionId, answer, judged, gradedBy, tzOffset, modelScore });
        return { ...result, writeTarget: edits.quizTarget(result.questionId) };
      });
    }
    return this.transaction(() => {
      const zone = this.#clock(tzOffset);
      const question = this.getQuestion({ id: questionId });
      if (gradedBy !== undefined && gradedBy !== 'user') throw new LearningError('invalid', "gradedBy can only be 'user'");
      const result = this.#quiz(() => {
        if (gradedBy === 'user') {
          if (!['correct', 'partial', 'incorrect'].includes(judged)) throw new QuizError('judged must be correct, partial or incorrect');
          return { verdict: judged, score: judged === 'correct' ? 1 : judged === 'partial' ? 0.5 : 0, gradedBy: 'user' };
        }
        const scored = grade(question, answer, { judged: question.kind === 'short' || question.kind === 'blank' ? judged : undefined });
        if (modelScore === undefined) return scored;
        if (scored.gradedBy !== 'model' || !Number.isFinite(modelScore) || modelScore < 0 || modelScore > 1) {
          throw new QuizError('invalid model score');
        }
        return { ...scored, score: modelScore };
      });
      const given = typeof answer === 'string' ? answer.trim().slice(0, QUIZ_LIMITS.answer) : String(answer ?? '');
      const now = this.now();
      this.db.prepare('INSERT INTO quiz_attempts(question_id, answer, verdict, score, graded_by, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .run(question.id, result.chosen ?? given, result.verdict, result.score, result.gradedBy, now);
      const row = this.db.prepare('SELECT streak, due_at FROM quiz_mistakes WHERE question_id = ?').get(question.id);
      const entry = row ? { streak: row.streak, dueAt: row.due_at ?? null } : null;
      // The learner overruling a grade says how the answer went, not when: it counts.
      const next = nextMistake(entry, result.verdict, { now, tzOffset: zone, mastery: this.mastery, counts: result.gradedBy === 'user' });
      if (next.action === 'add') {
        this.db.prepare('INSERT INTO quiz_mistakes(question_id, streak, added_at, updated_at, due_at) VALUES (?, 0, ?, ?, ?)').run(question.id, now, now, next.dueAt);
      } else if (next.action === 'reset' || next.action === 'progress') {
        this.db.prepare('UPDATE quiz_mistakes SET streak = ?, updated_at = ?, due_at = ? WHERE question_id = ?').run(next.streak, now, next.dueAt, question.id);
      } else if (next.action === 'remove') {
        this.db.prepare('DELETE FROM quiz_mistakes WHERE question_id = ?').run(question.id);
      }
      // No field is ever undefined: the model tool hands this on as lossless JSON (wire.mjs).
      return {
        questionId: question.id,
        verdict: result.verdict,
        score: result.score,
        gradedBy: result.gradedBy,
        ...(result.chosen !== undefined ? { chosen: result.chosen } : {}),
        correctAnswer: question.answer,
        explanation: question.explanation ?? null,
        mistakeBook: next.action === 'none' ? 'not-in' : next.action === 'remove' ? 'removed'
          : next.action === 'add' ? 'added' : 'in',
        ...(next.action === 'remove' || next.action === 'none' ? {} : { streak: next.streak, dueAt: next.dueAt }),
        // Right, but before its review day: it does not count toward leaving the book.
        ...(next.action === 'early' ? { early: true } : {}),
        mastery: this.mastery,
      };
    });
  }

  /** Upstream DeepTutor SM-2 recall rating (`again` | `hard` | `good` | `easy`). */
  rateQuestion({ id: questionId, rating, writeTarget }) {
    if (writeTarget !== undefined) {
      return this.withNoteEdits((edits) => {
        edits.check('quiz', questionId, writeTarget);
        const result = this.rateQuestion({ id: questionId, rating });
        return { ...result, writeTarget: edits.quizTarget(result.questionId) };
      });
    }
    if (!SM2_RATINGS.includes(rating)) throw new LearningError('invalid', `rating must be one of ${SM2_RATINGS.join(', ')}`);
    return this.transaction(() => {
      const question = this.getQuestion({ id: questionId });
      const now = this.now();
      const row = this.db.prepare('SELECT streak, ease, interval_days, lapses, review_count FROM quiz_mistakes WHERE question_id = ?').get(question.id);
      // SM-2 controls cadence, not the number of verified correct answers. A self-rating
      // after an answer must not count as another attempt toward mistake-book graduation.
      const next = { ...this.#quiz(() => scheduleSM2(row ?? {}, rating, now)), streak: row?.streak ?? 0 };
      if (!row) {
        this.db.prepare(
          'INSERT INTO quiz_mistakes(question_id, streak, added_at, updated_at, due_at, ease, interval_days, lapses, review_count, last_rating) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        ).run(question.id, next.streak, now, now, next.dueAt, next.ease, next.intervalDays, next.lapses, next.reviewCount, rating);
      } else {
        this.db.prepare(
          'UPDATE quiz_mistakes SET streak = ?, updated_at = ?, due_at = ?, ease = ?, interval_days = ?, lapses = ?, review_count = ?, last_rating = ? WHERE question_id = ?',
        ).run(next.streak, now, next.dueAt, next.ease, next.intervalDays, next.lapses, next.reviewCount, rating, question.id);
      }
      this.db.prepare(
        'INSERT INTO quiz_review_events(question_id, rating, ease, interval_days, due_at, created_at) VALUES (?, ?, ?, ?, ?, ?)',
      ).run(question.id, rating, next.ease, next.intervalDays, next.dueAt, now);
      this.recordTrace({ surface: 'quiz', kind: 'rate', label: `${question.topic || '练习'}: ${rating}`, payload: { questionId: question.id, rating } });
      return { questionId: question.id, ...next };
    });
  }

  /** How many correct answers in a row take a question out of the mistake book. */
  get mastery() { return MASTERY; }

  /** One question's attempts, newest first. */
  listAttempts({ questionId, limit = 50 }) {
    this.getQuestion({ id: questionId });
    return this.db.prepare('SELECT * FROM quiz_attempts WHERE question_id = ? ORDER BY created_at DESC, id DESC LIMIT ?')
      .all(questionId, Math.min(Math.max(1, Number(limit) || 50), LIMITS.page))
      .map((row) => ({ id: row.id, answer: row.answer, verdict: row.verdict, score: row.score, gradedBy: row.graded_by, createdAt: row.created_at }));
  }

  // Deep Research (M5)

  createResearchJob({ topic, depth = 'standard', sources = ['web', 'kb'], sessionId, language, mode = 'report' }) {
    const subject = text(topic, 'topic', 2_000).trim();
    if (!subject) throw new LearningError('invalid', 'topic is empty');
    if (!RESEARCH_DEPTHS.includes(depth)) throw new LearningError('invalid', `depth must be one of ${RESEARCH_DEPTHS.join(', ')}`);
    const reportMode = mode ?? 'report';
    if (!RESEARCH_MODES.includes(reportMode)) throw new LearningError('invalid', `mode must be one of ${RESEARCH_MODES.join(', ')}`);
    if (!Array.isArray(sources) || !sources.length || sources.some((s) => !['web', 'kb'].includes(s))) {
      throw new LearningError('invalid', "sources must be a non-empty list of 'web' and 'kb'");
    }
    if (language !== undefined) text(language, 'language', 50);
    const now = this.now();
    const { lastInsertRowid } = this.db.prepare(`
      INSERT INTO research_jobs(id, session_id, topic, depth, mode, sources, language, status, created_at, updated_at)
      VALUES (1 + max(coalesce((SELECT max(id) FROM research_jobs), 0),
                      coalesce((SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'research_deleted_max'), 0)),
              ?, ?, ?, ?, ?, ?, 'planned', ?, ?)
    `).run(sessionId === undefined ? null : sessionKey(sessionId), subject, depth, reportMode, JSON.stringify([...new Set(sources)]), language ?? null, now, now);
    return this.getResearchJob({ id: Number(lastInsertRowid) });
  }

  getResearchJob({ id: jobId, withReport = true }) {
    const row = this.db.prepare(`
      SELECT j.*, (SELECT count(*) FROM research_blocks b WHERE b.job_id = j.id) AS blocks,
        (SELECT count(*) FROM research_blocks b WHERE b.job_id = j.id AND b.status = 'done') AS blocks_done,
        (SELECT count(*) FROM research_citations c WHERE c.job_id = j.id) AS citations
      FROM research_jobs j WHERE j.id = ?
    `).get(id(jobId));
    if (!row) throw new LearningError('not-found', `no research job ${jobId}`);
    const usage = this.getResearchUsageSummary({ jobId: row.id });
    return researchRow(row, withReport, usage);
  }

  listResearchJobs({ limit = 50, offset = 0 } = {}, includeSession) {
    const page = Math.min(Math.max(1, Number(limit) || 50), LIMITS.page);
    let skip = Number.isSafeInteger(offset) && offset > 0 ? offset : 0;
    if (includeSession) {
      // Filter identifiers before pagination: unrelated jobs must not crowd
      // out this conversation's history or require loading their reports.
      const jobs = [];
      for (const { id, session_id } of this.db.prepare(
        'SELECT id, session_id FROM research_jobs ORDER BY updated_at DESC, id DESC',
      ).iterate()) {
        if (!includeSession(session_id)) continue;
        if (skip > 0) { skip--; continue; }
        jobs.push(this.getResearchJob({ id, withReport: false }));
        if (jobs.length >= page) break;
      }
      return jobs;
    }
    return this.db.prepare(`
      SELECT j.*, (SELECT count(*) FROM research_blocks b WHERE b.job_id = j.id) AS blocks,
        (SELECT count(*) FROM research_blocks b WHERE b.job_id = j.id AND b.status = 'done') AS blocks_done,
        (SELECT count(*) FROM research_citations c WHERE c.job_id = j.id) AS citations
      FROM research_jobs j ORDER BY j.updated_at DESC, j.id DESC LIMIT ? OFFSET ?
    `).all(page, skip).map((row) => researchRow(row, false, this.getResearchUsageSummary({ jobId: row.id })));
  }

  reopenFailedResearch(jobId) {
    this.db.prepare("UPDATE research_jobs SET status = 'paused', error = NULL, cancel_requested = 0 WHERE id = ? AND status = 'failed'").run(id(jobId));
  }

  setResearchStatus({ id: jobId, status, phase, progress, error }) {
    this.db.prepare(`
      UPDATE research_jobs SET status = ?, phase = coalesce(?, phase), progress = coalesce(?, progress), error = ?, updated_at = ?
      WHERE id = ? AND status NOT IN ('done', 'failed', 'cancelled')
    `).run(status, phase ?? null, progress ?? null, error ?? null, this.now(), id(jobId));
  }

  finishResearch({ id: jobId, status, report, error }) {
    this.db.prepare(`
      UPDATE research_jobs SET status = ?, report = coalesce(?, report), error = ?, phase = ?, progress = '', updated_at = ?
      WHERE id = ? AND status NOT IN ('done', 'failed', 'cancelled')
    `).run(status, report ?? null, error ?? null, status, this.now(), id(jobId));
  }

  /** Ask a job to stop: it ends `cancelled` after the step in progress. A job not running stops now. */
  cancelResearch({ id: jobId }) {
    const job = this.getResearchJob({ id: jobId, withReport: false });
    if (['done', 'failed', 'cancelled'].includes(job.status)) return job;
    if (job.status === 'running') {
      this.db.prepare('UPDATE research_jobs SET cancel_requested = 1, updated_at = ? WHERE id = ?').run(this.now(), job.id);
    } else {
      this.finishResearch({ id: job.id, status: 'cancelled' });
    }
    return this.getResearchJob({ id: job.id, withReport: false });
  }

  /** The model a job runs with (kept so the app can resume it without a session turn). */
  setResearchTarget({ id: jobId, target }) {
    this.db.prepare('UPDATE research_jobs SET model_target = ? WHERE id = ?').run(JSON.stringify({ provider: target.provider, model: target.model }), id(jobId));
  }

  /** At startup, recover interrupted jobs without losing a recorded cancellation. */
  pauseInterruptedResearch() {
    const recovered = this.db.prepare(`
      UPDATE research_jobs
      SET status = CASE WHEN cancel_requested = 1 THEN 'cancelled' ELSE 'paused' END,
          phase = CASE WHEN cancel_requested = 1 THEN 'cancelled' ELSE phase END,
          progress = CASE WHEN cancel_requested = 1 THEN '' ELSE progress END,
          updated_at = ?
      WHERE status = 'running' OR (status = 'paused' AND cancel_requested = 1)
      RETURNING status
    `).all(this.now());
    return { paused: recovered.filter((row) => row.status === 'paused').length };
  }

  deleteResearchJob({ id: jobId }) {
    // Keep the high-water mark in the same transaction. SQLite would otherwise
    // reuse the last deleted id, including for a different conversation.
    return this.transaction(() => {
      const { changes } = this.db.prepare('DELETE FROM research_jobs WHERE id = ?').run(id(jobId));
      if (!changes) throw new LearningError('not-found', `no research job ${jobId}`);
      this.db.prepare(`
        INSERT INTO meta(key, value) VALUES ('research_deleted_max', ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value
        WHERE CAST(meta.value AS INTEGER) < CAST(excluded.value AS INTEGER)
      `).run(String(jobId));
      return { deleted: true };
    });
  }

  getResearchStep({ jobId, key }) {
    const row = this.db.prepare('SELECT * FROM research_steps WHERE job_id = ? AND key = ?').get(jobId, key);
    return row ? { key: row.key, kind: row.kind, output: row.output } : null;
  }

  /** Store a step's output and count a model call, in one transaction; a key already there is kept. */
  putResearchStep({ jobId, key, kind, output }) {
    this.transaction(() => {
      const { changes } = this.db.prepare('INSERT OR IGNORE INTO research_steps(job_id, key, kind, output, created_at) VALUES (?, ?, ?, ?, ?)')
        .run(jobId, key, kind, output, this.now());
      if (changes && kind === 'llm') this.db.prepare('UPDATE research_jobs SET calls_used = calls_used + 1, updated_at = ? WHERE id = ?').run(this.now(), jobId);
    });
  }

  listResearchSteps({ jobId }) {
    return this.db.prepare('SELECT key, kind FROM research_steps WHERE job_id = ? ORDER BY rowid').all(jobId).map((row) => ({ key: row.key, kind: row.kind }));
  }

  /**
   * Add blocks at the end of the queue. With `stepKey` this happens once: the key is stored
   * in the same transaction, and a second call with it adds nothing.
   */
  addResearchBlocks({ jobId, origin, blocks, parentId = null, stepKey }) {
    return this.transaction(() => {
      if (stepKey && this.getResearchStep({ jobId, key: stepKey })) return [];
      let ordinal = this.db.prepare('SELECT coalesce(max(ordinal), 0) AS n FROM research_blocks WHERE job_id = ?').get(jobId).n;
      const insert = this.db.prepare('INSERT INTO research_blocks(job_id, ordinal, title, overview, origin, parent_id) VALUES (?, ?, ?, ?, ?, ?)');
      const ids = blocks.map((b) => {
        ordinal += 1;
        return Number(insert.run(jobId, ordinal, b.title.slice(0, 300), (b.overview ?? '').slice(0, 1_000), origin, parentId).lastInsertRowid);
      });
      if (stepKey) this.db.prepare('INSERT INTO research_steps(job_id, key, kind, output, created_at) VALUES (?, ?, \'mark\', ?, ?)').run(jobId, stepKey, JSON.stringify(ids), this.now());
      return ids;
    });
  }

  listResearchBlocks({ jobId }) {
    return this.db.prepare('SELECT * FROM research_blocks WHERE job_id = ? ORDER BY ordinal').all(jobId).map((row) => ({
      id: row.id, ordinal: row.ordinal, title: row.title, overview: row.overview, origin: row.origin,
      parentId: row.parent_id ?? null, status: row.status, summary: row.summary ?? null,
    }));
  }

  setResearchBlock({ id: blockId, status, summary }) {
    this.db.prepare('UPDATE research_blocks SET status = ?, summary = coalesce(?, summary) WHERE id = ?').run(status, summary ?? null, blockId);
  }

  /**
   * Record citations for one tool step. Ids are derived from the step key, so the same step
   * replayed on resume records nothing new. Returns the citations with the raw text to note.
   */
  addCitations({ jobId, blockId, tool, query, stepKey, items }) {
    const base = `CIT-${stepKey.replace(/[^A-Za-z0-9]+/g, '-').replace(/^-|-$/g, '')}`;
    const insert = this.db.prepare(`
      INSERT OR IGNORE INTO research_citations(job_id, cit_id, block_id, tool, query, title, url, label, chunk_id, excerpt)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `);
    return this.transaction(() => items.map((item, i) => {
      const citId = `${base}-${i + 1}`;
      insert.run(jobId, citId, blockId ?? null, tool, String(query).slice(0, 500), String(item.title ?? '').slice(0, 300) || tool,
        item.url ?? null, item.label ?? null, item.chunkId ?? null, String(item.raw).slice(0, 2_000));
      return { citId, raw: String(item.raw) };
    }));
  }

  setCitationNote({ jobId, citId, note }) {
    this.db.prepare('UPDATE research_citations SET note = ? WHERE job_id = ? AND cit_id = ?').run(String(note).slice(0, 4_000), jobId, citId);
  }

  listCitations({ jobId }) {
    return this.db.prepare('SELECT * FROM research_citations WHERE job_id = ? ORDER BY rowid').all(jobId).map((row) => ({
      citId: row.cit_id, blockId: row.block_id ?? null, tool: row.tool, query: row.query, title: row.title,
      url: row.url ?? null, label: row.label ?? null, chunkId: row.chunk_id ?? null, excerpt: row.excerpt, note: row.note ?? null,
    }));
  }

  /** A block's evidence as the research loop shows it (or how many citations it has). */
  blockEvidence({ jobId, blockId, count = false }) {
    const rows = this.db.prepare('SELECT * FROM research_citations WHERE job_id = ? AND block_id = ? ORDER BY rowid').all(jobId, blockId);
    if (count) return rows.length;
    return rows.map((row) => `[${row.cit_id}] ${row.title}${row.url ? ` (${row.url})` : row.label ? ` (${row.label})` : ''}: ${(row.note || row.excerpt).slice(0, 700)}`).join('\n');
  }

  putClaim({ jobId, key, claim, status, note, citations }) {
    this.db.prepare('INSERT OR REPLACE INTO research_claims(job_id, key, claim, status, note, citations) VALUES (?, ?, ?, ?, ?, ?)')
      .run(jobId, key, claim.slice(0, 1_000), status, String(note ?? '').slice(0, 1_000), JSON.stringify(citations ?? []));
  }

  listClaims({ jobId }) {
    return this.db.prepare('SELECT * FROM research_claims WHERE job_id = ? ORDER BY rowid').all(jobId)
      .map((row) => ({ key: row.key, claim: row.claim, status: row.status, note: row.note, citations: JSON.parse(row.citations) }));
  }

  setResearchOutline({ id: jobId, outline, awaiting = true }) {
    this.db.prepare('UPDATE research_jobs SET outline_json = ?, awaiting_outline = ?, updated_at = ? WHERE id = ?')
      .run(JSON.stringify(outline ?? []), awaiting ? 1 : 0, this.now(), id(jobId));
    return this.getResearchJob({ id: jobId, withReport: false });
  }

  confirmResearchOutline({ id: jobId, subtopics }) {
    const job = this.getResearchJob({ id: jobId, withReport: false });
    if (job.status !== 'paused' || !job.awaitingOutline || job.cancelRequested) throw new LearningError('conflict', 'this research is not awaiting outline confirmation');
    const list = researchOutline(Array.isArray(subtopics) && subtopics.length ? subtopics : job.outline, job.topic);
    if (!list.length) throw new LearningError('invalid', 'outline has no subtopics');
    return this.transaction(() => {
      this.db.prepare('UPDATE research_jobs SET outline_json = ?, awaiting_outline = 0, status = \'paused\', phase = \'outline-confirmed\', updated_at = ? WHERE id = ?')
        .run(JSON.stringify(list), this.now(), job.id);
      this.db.prepare('DELETE FROM research_blocks WHERE job_id = ?').run(job.id);
      this.addResearchBlocks({
        jobId: job.id,
        origin: 'plan',
        blocks: list.map((b) => ({ title: String(b.title ?? '').trim() || job.topic, overview: String(b.overview ?? '') })),
        stepKey: 'plan-blocks',
      });
      return this.getResearchJob({ id: job.id, withReport: false });
    });
  }

  setResearchClarification({ id: jobId, questions, awaiting = true }) {
    const clean = (Array.isArray(questions) ? questions : [])
      .map((q) => String(q ?? '').trim())
      .filter(Boolean)
      .slice(0, 4);
    const payload = { questions: clean };
    this.db.prepare('UPDATE research_jobs SET clarification_json = ?, awaiting_clarification = ?, updated_at = ? WHERE id = ?')
      .run(JSON.stringify(payload), awaiting ? 1 : 0, this.now(), id(jobId));
    return this.getResearchJob({ id: jobId, withReport: false });
  }

  confirmResearchClarification({ id: jobId, answers = '', refinedTopic = '' }) {
    const job = this.getResearchJob({ id: jobId, withReport: false });
    if (job.status !== 'paused' || !job.awaitingClarification || job.cancelRequested) throw new LearningError('conflict', 'this research is not awaiting clarification');
    const prev = job.clarification ?? { questions: [] };
    const cleanAnswers = String(answers ?? '').trim().slice(0, 2_000);
    const cleanRefined = String(refinedTopic ?? '').trim().slice(0, 2_000);
    const nextTopic = cleanRefined
      || (cleanAnswers ? `${job.topic}\n\n补充说明：${cleanAnswers}`.slice(0, 2_000) : job.topic);
    const nextPayload = {
      questions: Array.isArray(prev.questions) ? prev.questions : [],
      answers: cleanAnswers,
      refinedTopic: nextTopic,
      confirmedAt: this.now(),
    };
    this.db.prepare(`
      UPDATE research_jobs
      SET topic = ?, clarification_json = ?, awaiting_clarification = 0, status = 'paused', phase = 'clarified', updated_at = ?
      WHERE id = ?
    `).run(nextTopic, JSON.stringify(nextPayload), this.now(), job.id);
    return this.getResearchJob({ id: job.id, withReport: false });
  }

  recordResearchUsage({
    jobId, stepKey = '', phase = '', provider = '', model = '',
    inputTokens = 0, outputTokens = 0, cacheReadTokens = 0, cacheWriteTokens = 0,
    estimatedCostCny = 0, estimated = false,
  }) {
    this.db.prepare(`
      INSERT INTO research_usage(
        job_id, step_key, phase, provider, model,
        input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
        estimated_cost_cny, estimated, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      id(jobId, 'jobId'),
      String(stepKey).slice(0, 200),
      String(phase).slice(0, 60),
      String(provider).slice(0, 100),
      String(model).slice(0, 200),
      Math.max(0, Math.round(Number(inputTokens) || 0)),
      Math.max(0, Math.round(Number(outputTokens) || 0)),
      Math.max(0, Math.round(Number(cacheReadTokens) || 0)),
      Math.max(0, Math.round(Number(cacheWriteTokens) || 0)),
      estimatedCostCny === null ? -1 : Math.max(0, Number(estimatedCostCny) || 0),
      estimated ? 1 : 0,
      this.now(),
    );
  }

  getResearchUsageSummary({ jobId }) {
    const row = this.db.prepare(`
      SELECT count(*) AS calls,
        coalesce(sum(input_tokens), 0) AS input_tokens,
        coalesce(sum(output_tokens), 0) AS output_tokens,
        coalesce(sum(cache_read_tokens), 0) AS cache_read_tokens,
        coalesce(sum(cache_write_tokens), 0) AS cache_write_tokens,
        coalesce(sum(max(estimated_cost_cny, 0)), 0) AS cost_cny,
        max(estimated_cost_cny < 0 OR (estimated_cost_cny = 0 AND (input_tokens > 0 OR output_tokens > 0))) AS unpriced,
        coalesce(max(estimated), 0) AS has_estimated
      FROM research_usage WHERE job_id = ?
    `).get(id(jobId, 'jobId'));
    if (!row || !row.calls) return null;
    return {
      calls: Number(row.calls),
      inputTokens: Number(row.input_tokens),
      outputTokens: Number(row.output_tokens),
      cacheReadTokens: Number(row.cache_read_tokens),
      cacheWriteTokens: Number(row.cache_write_tokens),
      estimatedCostCny: row.unpriced ? null : Number(Number(row.cost_cny).toFixed(4)),
      estimated: Boolean(row.has_estimated),
    };
  }

  // Mastery Paths (DeepTutor mastery_path DAG)

  createMasteryPath({ title, goal = '', nodes = [] }) {
    const name = text(title, 'title', 200).trim();
    if (!name) throw new LearningError('invalid', 'title is empty');
    if (!Array.isArray(nodes) || !nodes.length || nodes.length > 40) {
      throw new LearningError('invalid', 'nodes must have 1 to 40 items');
    }
    const graph = nodes.map((n, i) => {
      if (!n || typeof n !== 'object' || (n.prerequisites !== undefined && !Array.isArray(n.prerequisites))) {
        throw new LearningError('invalid', 'invalid mastery node or prerequisite list');
      }
      return { ordinal: i + 1, prerequisites: [...new Set(n.prerequisites)] };
    });
    if (readyMasteryNodes(graph, { validateGraph: true }).size !== nodes.length) {
      throw new LearningError('invalid', 'mastery prerequisites must reference existing nodes without cycles');
    }
    return this.transaction(() => {
      const now = this.now();
      const { lastInsertRowid } = this.db.prepare(
        'INSERT INTO mastery_paths(title, goal, status, created_at, updated_at) VALUES (?, ?, \'active\', ?, ?)',
      ).run(name, text(String(goal ?? ''), 'goal', 1_000).trim(), now, now);
      const pathId = Number(lastInsertRowid);
      const ins = this.db.prepare(`
        INSERT INTO mastery_nodes(path_id, ordinal, title, description, prerequisites_json, status, mastery_score, evidence_json, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, 0, '[]', ?)
      `);
      nodes.forEach((n, idx) => {
        const prereqs = graph[idx].prerequisites;
        const status = prereqs.length === 0 ? 'available' : 'locked';
        ins.run(pathId, idx + 1, text(String(n.title ?? `节点 ${idx + 1}`), 'node.title', 200).trim(), text(String(n.description ?? ''), 'node.description', 1_000).trim(), JSON.stringify(prereqs), status, now);
      });
      this.recordTrace({ surface: 'mastery', kind: 'create', label: name, payload: { pathId, count: nodes.length } });
      return this.getMasteryPath({ id: pathId });
    });
  }

  listMasteryPaths() {
    const rows = this.db.prepare(`
      SELECT p.*,
        (SELECT count(*) FROM mastery_nodes n WHERE n.path_id = p.id) AS total_nodes,
        (SELECT count(*) FROM mastery_nodes n WHERE n.path_id = p.id AND n.status = 'mastered') AS mastered_nodes
      FROM mastery_paths p ORDER BY p.updated_at DESC, p.id DESC
    `).all();
    return rows.map((r) => ({
      id: r.id, title: r.title, goal: r.goal, status: r.status,
      totalNodes: r.total_nodes ?? 0, masteredNodes: r.mastered_nodes ?? 0,
      createdAt: r.created_at, updatedAt: r.updated_at,
    }));
  }

  getMasteryPath({ id: pathId }) {
    const row = this.db.prepare('SELECT * FROM mastery_paths WHERE id = ?').get(id(pathId));
    if (!row) throw new LearningError('not-found', `no mastery path ${pathId}`);
    const nodes = this.db.prepare('SELECT * FROM mastery_nodes WHERE path_id = ? ORDER BY ordinal').all(row.id).map((n) => ({
      id: n.id, pathId: n.path_id, ordinal: n.ordinal, title: n.title, description: n.description,
      prerequisites: JSON.parse(n.prerequisites_json || '[]'),
      status: n.status, masteryScore: n.mastery_score, evidence: JSON.parse(n.evidence_json || '[]'),
      updatedAt: n.updated_at,
    }));
    return {
      id: row.id, title: row.title, goal: row.goal, status: row.status,
      totalNodes: nodes.length, masteredNodes: nodes.filter((n) => n.status === 'mastered').length,
      nodes, createdAt: row.created_at, updatedAt: row.updated_at,
    };
  }

  updateMasteryNode({ pathId, nodeId, ordinal, status, masteryScore, evidence }) {
    return this.transaction(() => {
      const pathObj = this.getMasteryPath({ id: pathId });
      const node = nodeId !== undefined
        ? pathObj.nodes.find((n) => n.id === id(nodeId, 'nodeId'))
        : pathObj.nodes.find((n) => n.ordinal === Number(ordinal));
      if (!node) throw new LearningError('not-found', 'mastery node not found');
      const nextStatus = status ?? node.status;
      if (!['locked', 'available', 'learning', 'mastered'].includes(nextStatus)) {
        throw new LearningError('invalid', 'invalid mastery status');
      }
      if (['learning', 'mastered'].includes(nextStatus) && !readyMasteryNodes(pathObj.nodes).has(node.ordinal)) {
        throw new LearningError('conflict', 'master the prerequisites before advancing this node');
      }
      const nextScore = masteryScore !== undefined ? masteryScore : node.masteryScore;
      if (!Number.isFinite(nextScore) || nextScore < 0 || nextScore > 1 || (nextStatus === 'mastered' && nextScore === 0)) {
        throw new LearningError('invalid', 'mastery score must be within 0–1 and positive for mastery');
      }
      const nextEv = evidence !== undefined
        ? [...node.evidence, ...(Array.isArray(evidence) ? evidence : [evidence]).slice(-20)
          .map(e => [...String(e)].slice(0, 300).join(''))].slice(-20)
        : node.evidence;
      const now = this.now();
      this.db.prepare('UPDATE mastery_nodes SET status = ?, mastery_score = ?, evidence_json = ?, updated_at = ? WHERE id = ?')
        .run(nextStatus, nextScore, JSON.stringify(nextEv), now, node.id);

      const updated = this.getMasteryPath({ id: pathId });
      const ready = readyMasteryNodes(updated.nodes);
      for (const n of updated.nodes) {
        if (n.status !== 'locked' && n.status !== 'available') continue;
        const access = ready.has(n.ordinal) ? 'available' : 'locked';
        if (access !== n.status) {
          this.db.prepare('UPDATE mastery_nodes SET status = ?, updated_at = ? WHERE id = ?').run(access, now, n.id);
        }
      }
      const allMastered = ready.size === updated.nodes.length && updated.nodes.every((n) => n.status === 'mastered' && n.masteryScore > 0);
      this.db.prepare('UPDATE mastery_paths SET status = ?, updated_at = ? WHERE id = ?')
        .run(allMastered ? 'completed' : 'active', now, pathId);
      this.recordTrace({ surface: 'mastery', kind: nextStatus, label: `${pathObj.title} · ${node.title}`, payload: { pathId, ordinal: node.ordinal, score: nextScore } });
      return this.getMasteryPath({ id: pathId });
    });
  }

  deleteMasteryPath({ id: pathId }) {
    const { changes } = this.db.prepare('DELETE FROM mastery_paths WHERE id = ?').run(id(pathId));
    if (!changes) throw new LearningError('not-found', `no mastery path ${pathId}`);
    return { deleted: true };
  }

  // Notebook Flashcards & Anki Export (DeepTutor notebook spec)

  createFlashcard({ notebookId, noteId = null, front, back, tags = '' }) {
    this.getNotebook(notebookId);
    if (noteId !== null && this.getNote({ id: noteId }).notebookId !== notebookId) {
      throw new LearningError('invalid', 'flashcard note belongs to a different notebook');
    }
    const f = text(front, 'front', 2_000).trim();
    const b = text(back, 'back', 4_000).trim();
    if (!f || !b) throw new LearningError('invalid', 'front and back are required');
    const t = text(String(tags ?? ''), 'tags', 200).trim();
    const now = this.now();
    const { lastInsertRowid } = this.db.prepare(
      'INSERT INTO note_flashcards(notebook_id, note_id, front, back, tags, created_at) VALUES (?, ?, ?, ?, ?, ?)',
    ).run(id(notebookId, 'notebookId'), noteId === null ? null : id(noteId, 'noteId'), f, b, t, now);
    const r = this.db.prepare('SELECT * FROM note_flashcards WHERE id = ?').get(Number(lastInsertRowid));
    return { id: r.id, notebookId: r.notebook_id, noteId: r.note_id ?? null, front: r.front, back: r.back, tags: r.tags, createdAt: r.created_at };
  }

  flashcardCount({ notebookId }) {
    this.getNotebook(notebookId);
    return this.db.prepare('SELECT count(*) AS n FROM note_flashcards WHERE notebook_id = ?').get(notebookId).n;
  }

  listFlashcards({ notebookId }) {
    this.getNotebook(notebookId);
    return this.db.prepare('SELECT * FROM note_flashcards WHERE notebook_id = ? ORDER BY created_at DESC, id DESC')
      .all(id(notebookId, 'notebookId'))
      .map((r) => ({ id: r.id, notebookId: r.notebook_id, noteId: r.note_id ?? null, front: r.front, back: r.back, tags: r.tags, createdAt: r.created_at }));
  }

  deleteFlashcardFromBook({ id: cardId, notebookId }) {
    const { changes } = this.db.prepare('DELETE FROM note_flashcards WHERE id = ? AND notebook_id = ?')
      .run(id(cardId), id(notebookId, 'notebookId'));
    if (!changes) throw new LearningError('conflict', 'the card is no longer in this notebook');
    return { deleted: true };
  }

  deleteFlashcard({ id: cardId }) {
    const { changes } = this.db.prepare('DELETE FROM note_flashcards WHERE id = ?').run(id(cardId));
    if (!changes) throw new LearningError('not-found', `no flashcard ${cardId}`);
    return { deleted: true };
  }

  exportAnki({ notebookId }) {
    const book = this.getNotebook(notebookId);
    const cards = this.listFlashcards({ notebookId });
    // Flashcards are plain text. Escape markup before adding HTML line
    // breaks. A leading '#' otherwise turns an entire card into a comment.
    const cleanField = (s) => String(s ?? '').replace(/\t/g, ' ')
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/^#/, '&#35;').replace(/\r\n?|\n/g, '<br>');
    const lines = [
      '#separator:tab',
      '#html:true',
      '#tags column:3',
      `#deck:DeepTutor::${book.title.replace(/[\r\n\t]/g, ' ')}`,
      ...cards.map((c) => `${cleanField(c.front)}\t${cleanField(c.back)}\t${String(c.tags || '').replace(/[\r\n\t]/g, ' ')}`),
    ];
    return { deck: `DeepTutor::${book.title}`, count: cards.length, text: `${lines.join('\n')}\n` };
  }

  // Interactive Visual Teaching Artifacts (DeepTutor visualize)

  saveVisual({ sessionId = null, title, kind, code, summary = '' }) {
    const name = text(title, 'title', 200).trim();
    if (!name) throw new LearningError('invalid', 'title is empty');
    if (!['html', 'svg', 'mermaid', 'chart'].includes(kind)) throw new LearningError('invalid', 'kind must be html, svg, mermaid or chart');
    const body = text(code, 'code', 200_000).trim();
    if (!body) throw new LearningError('invalid', 'code is empty');
    const now = this.now();
    const { lastInsertRowid } = this.db.prepare(
      'INSERT INTO learning_visuals(session_id, title, kind, code, summary, created_at) VALUES (?, ?, ?, ?, ?, ?)',
    ).run(sessionId ? sessionKey(sessionId) : null, name, kind, body, text(String(summary ?? ''), 'summary', 600).trim(), now);
    this.recordTrace({ surface: 'visualize', kind, label: name, payload: { visualId: Number(lastInsertRowid) } });
    return this.getVisual({ id: Number(lastInsertRowid) });
  }

  listVisuals({ limit = 50, offset = 0 } = {}) {
    return this.db.prepare('SELECT id, session_id, title, kind, summary, created_at FROM learning_visuals ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?')
      .all(Math.min(Math.max(1, Number(limit) || 50), LIMITS.page), Number.isSafeInteger(offset) && offset > 0 ? offset : 0)
      .map((r) => ({ id: r.id, sessionId: r.session_id ?? null, title: r.title, kind: r.kind, summary: r.summary, createdAt: r.created_at }));
  }

  getVisual({ id: visualId }) {
    const r = this.db.prepare('SELECT * FROM learning_visuals WHERE id = ?').get(id(visualId));
    if (!r) throw new LearningError('not-found', `no visual ${visualId}`);
    return { id: r.id, sessionId: r.session_id ?? null, title: r.title, kind: r.kind, code: r.code, summary: r.summary, createdAt: r.created_at };
  }

  deleteVisual({ id: visualId }) {
    const { changes } = this.db.prepare('DELETE FROM learning_visuals WHERE id = ?').run(id(visualId));
    if (!changes) throw new LearningError('not-found', `no visual ${visualId}`);
    return { deleted: true };
  }
}

/** Research depths; the table's CHECK holds the same list. */
export const RESEARCH_DEPTHS = ['quick', 'standard', 'deep'];
export const RESEARCH_MODES = ['report', 'notes', 'comparison', 'learning_path'];

// Older confirmed outlines may have only a title. Swift requires both fields.
const researchOutline = (items, topic) => Array.isArray(items) ? items.map(item => ({
  title: String(item?.title ?? '').trim() || topic, overview: String(item?.overview ?? '').trim(),
})) : [];
const researchRow = (row, withReport, usage = null) => row && ({
  id: row.id, sessionId: row.session_id ?? null, topic: row.topic, depth: row.depth, mode: row.mode || 'report', sources: JSON.parse(row.sources),
  language: row.language ?? null, target: row.model_target ? JSON.parse(row.model_target) : null, status: row.status, phase: row.phase, progress: row.progress,
  cancelRequested: Boolean(row.cancel_requested), callsUsed: row.calls_used, blocks: row.blocks ?? 0,
  blocksDone: row.blocks_done ?? 0, citations: row.citations ?? 0, error: row.error ?? null,
  ...(row.outline_json ? { outline: researchOutline(JSON.parse(row.outline_json), row.topic) } : {}),
  ...(row.status === 'paused' && row.awaiting_outline ? { awaitingOutline: true } : {}),
  ...(row.clarification_json ? { clarification: JSON.parse(row.clarification_json) } : {}),
  ...(row.status === 'paused' && row.awaiting_clarification ? { awaitingClarification: true } : {}),
  ...(usage ? { usage } : {}),
  ...(withReport ? { report: row.report ?? null } : {}), createdAt: row.created_at, updatedAt: row.updated_at,
});

const questionRow = (row, withAnswer) => row && ({
  id: row.id, kind: row.kind, prompt: row.prompt, options: JSON.parse(row.options),
  ...(withAnswer ? { answer: row.answer, explanation: row.explanation } : {}),
  ...(withAnswer && row.source_ref ? { sourceRef: row.source_ref } : {}),
  topic: row.topic, source: row.source, sessionId: row.session_id ?? null, createdAt: row.created_at,
  ...(row.difficulty && row.difficulty !== 'medium' ? { difficulty: row.difficulty } : {}),
  ...(row.knowledge_point ? { knowledgePoint: row.knowledge_point } : {}),
  attempts: row.attempts ?? 0, lastVerdict: row.last_verdict ?? null,
  inMistakes: Boolean(row.in_mistakes), mistakeStreak: row.in_mistakes ? row.mistake_streak : null,
  reviewAt: row.in_mistakes ? (row.mistake_due ?? 0) : null,
  ...(row.in_mistakes && typeof row.mistake_ease === 'number' ? { ease: row.mistake_ease, intervalDays: row.mistake_interval, lapses: row.mistake_lapses, lastRating: row.mistake_rating || undefined } : {}),
});

/** The document kinds the knowledge base takes; the table's CHECK holds the same list. */
export const DOCUMENT_KINDS = ['txt', 'md', 'pdf', 'docx', 'ocr'];

function pdfSectionChunks(sections, markdown) {
  if (!Array.isArray(sections) || sections.length > 5_000) throw new LearningError('invalid', 'invalid PDF sections');
  const chunks = [];
  let offset = 0;
  let characters = 0;
  let lastPage = 0;
  for (const section of sections) {
    const start = id(section?.pageStart, 'pageStart');
    const end = id(section?.pageEnd ?? start, 'pageEnd');
    if (start <= lastPage || end < start) throw new LearningError('invalid', 'invalid PDF page order');
    lastPage = end;
    const body = text(section.text, 'text', LIMITS.document).replace(/\r\n?/g, '\n');
    if (!body.trim()) continue;
    characters += codepoints(body);
    if (characters > LIMITS.document) throw new LearningError('invalid', 'PDF text exceeds the document limit');
    for (const chunk of chunkText(body, { markdown })) {
      chunks.push({ ...chunk, ordinal: chunks.length, start: offset + chunk.start, end: offset + chunk.end, pageStart: start, pageEnd: end });
    }
    offset += body.length + 2;
    characters += 2;
  }
  return chunks;
}

const documentRow = (row) => row && ({
  id: row.id, title: row.title, kind: row.kind, sourceName: row.source_name, chars: row.chars,
  chunkCount: row.chunk_count, language: row.language, embeddingStatus: row.embedding_status,
  ...(row.parser ? { parser: row.parser } : {}), ...(row.has_pdf ? { hasPDF: true } : {}),
  ...(row.collection_id != null ? { collectionId: row.collection_id } : {}),
  createdAt: row.created_at, updatedAt: row.updated_at,
  sourceRevision: row.source_revision,
});

function validateSourceRevision(value) {
  if (typeof value !== 'string' || !/^[a-f0-9]{32}$/.test(value)) throw new LearningError('invalid', 'invalid knowledge source revision');
}

function checkSourceRevision(row, expected) {
  if (expected === undefined) return; // Existing engine callers can still use a current numeric ID.
  validateSourceRevision(expected);
  if (expected !== row.source_revision) throw new LearningError('conflict', 'the cited knowledge source has changed');
}

const chunkHit = (row) => row && ({
  chunkId: row.id, documentId: row.document_id, documentTitle: row.document_title, chunkCount: row.chunk_count,
  ordinal: row.ordinal, start: row.start, end: row.end, heading: row.heading, text: row.text,
  sourceRevision: row.source_revision,
  ...(row.page_start == null ? {} : { pageStart: row.page_start, pageEnd: row.page_end }),
});

function modelName(value) {
  if (typeof value !== 'string' || !value.trim() || value.length > LIMITS.model) {
    throw new LearningError('invalid', `model must be a non-empty string of at most ${LIMITS.model} characters`);
  }
  return value.trim();
}

/** The modes a session can be in; the table's CHECK holds the same list. */
export const SESSION_MODES = ['qa', 'socratic', 'quiz', 'solve', 'mastery'];

/** The kinds of learning owner other than a single Session (dsbot.mjs). */
export const OWNER_KINDS = ['bot', 'room'];

function ownerKind(value) {
  if (!OWNER_KINDS.includes(value)) throw new LearningError('invalid', `kind must be one of ${OWNER_KINDS.join(', ')}`);
  return value;
}

const ownerRow = (row) => ({
  kind: row.kind, id: row.id, mode: row.mode, updatedAt: row.updated_at, endedAt: row.ended_at ?? null,
});

function sessionKey(value) {
  if (typeof value !== 'string' || !value.trim() || value.length > 200) {
    throw new LearningError('invalid', 'sessionId must be a non-empty string of at most 200 characters');
  }
  return value.trim();
}
