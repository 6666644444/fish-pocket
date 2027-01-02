// Learning: the app's notebooks and the learner's long-term memory (store.mjs), the
// learning modes (modes.mjs) and the user's own skills (skills.mjs), offered to the app's
// own screens as JSON routes beside the engine's, the way the other iOS plugins offer
// theirs (ios-voice-message, ios-speech):
//
//   POST /api/learning/<method>   body: the method's parameters as a JSON object
//     → 200 { ok: true, result }
//     → 400 / 404 / 409 / 503 { error: { kind, message } }
//
// Methods (METHODS below): notebooks.list|get|create|update|delete,
// notes.list|get|create|update|delete|search, memories.list|get|create|update|delete|clear,
// status, and from M2 settings.get|update, modes.list, sessions.getMode|setMode|list,
// skills.list|get|create|update|delete, and from M3 kb.status, kb.documents.list|get|import|delete,
// kb.chunks.get, kb.vectors.pending|put|clear, kb.search and kb.parse.cloud.
//
// A session the app put in a learning mode gets, at the first step of each turn, one note
// with the mode's instructions and a few learning memories (modes.mjs). Other sessions are
// left exactly as they were. A failure there never stops the turn: the turn goes on without
// the note.
//
// The library opens on the first request (or the first step of a turn), not at start-up,
// so an engine start never waits on it or fails because of it; it closes when the plugin
// is disposed.
import { LearningError, LearningStore, libraryFile, SCHEMA_VERSION, LearningReferenceConflict } from './store.mjs';
import { extractPdfBuffer, MAX_PDF_BYTES } from './pdf.mjs';
import { researchPauseReason, researchResult } from './research.mjs';
import { MODES, MODE_IDS, botSections, learnerTextOf, leftSections, memberSections, modeInstructions, noteMessage, noteSections, pickMemories, teacherSections, userTextOf } from './modes.mjs';
import { TeamIndex, learningOwner, learningTurn, ownerKey, teamFile } from './dsbot.mjs';
import { chatPluginPreferences, installChatPluginPolicies, setChatPluginPreference, setTonePreference, tonePreference } from './chat-plugin-policy.mjs';
import { createCompanionBridge } from './companion-bridge.mjs';
import { createCompanionMemoryShadow } from './companion-memory-shadow.mjs';
import { kbTool, masteryTool, memoryTool, notebookTool, paperSearchTool, smartSearchKnowledge, visualizeTool } from './deeptutor-tools.mjs';
import { SkillFiles, skillsDir } from './skills.mjs';
import { appleEmbedder, appleQueryVectors, embedPending } from './embed.mjs';
import { quizTool } from './quiz-tool.mjs';
import { gradePhotoQuiz, photoQuizModels } from './quiz-photo.mjs';
import { isBotContext, roomUserText } from '../../runtime/bot-compatibility.mjs';
import { admitLearningNote, projectLearningMemory } from '../../runtime/learning-memory.mjs';
import { learnerCanSwitch, learningModeTool, switchOwner } from './mode-tool.mjs';
import { botPdfTool } from '../ios-documents/index.mjs';
import { skillProposalRoute } from './skill-proposal-tool.mjs';
import { ResearchRunner, researchTool } from './research-tool.mjs';
import { describeResearchConfig, listProfileModels, testCustomProfile, updateResearchConfig } from './research-config.mjs';
import {
  backupLibrary, deleteBackup, deleteLearningData, exportLibrary, importExport, importLibrary, listBackups, restoreLibrary, retainBlockedLibrary, snapshotBeforeRestore,
} from './portable.mjs';
import path from 'node:path';

/** A backup as the app sees it: no engine path. */
const publicBackup = ({ name, bytes, createdAt, kind }) => ({ name, bytes, createdAt, kind });

/** What the library holds, for the deletion dialog. */
function summary(store, full = false) {
  const count = (table) => store.db.prepare(`SELECT count(*) AS n FROM ${table}`).get().n;
  return {
    notebooks: count('notebooks'), notes: count('notes'), memories: count('memories'), documents: count('kb_documents'),
    questions: count('quiz_questions'), mistakes: count('quiz_mistakes'), research: count('research_jobs'),
    ...(full && { flashcards: count('note_flashcards'), paths: count('mastery_paths'), visuals: count('learning_visuals') }),
  };
}

const ROOM_LEARNER_LABELS = ['new message in the group', 'new message from the user', 'the user mentioned you'];

function currentRoomLearnerText(room, { role, source, content }) {
  if (typeof room?.name !== 'string' || role !== 'user' || source?.kind !== 'bot' || source.form !== 'relay'
      || source.role !== 'room' || source.roomId !== room.id || source.userOriginated !== true || isBotContext(source)
      || source.askedBy || source.resumed || source.deferred || source.retried || source.resumedUpstream
      || source.abandoned || source.work || source.batchKey || source.resultRef || source.taskId) return '';
  const text = content?.[0]?.text;
  if (typeof text !== 'string') return '';
  // A compact ds-bot delivery can start the current transcript immediately
  // after this single-line header. Strip only an exact trusted-room user label.
  for (const label of ROOM_LEARNER_LABELS) {
    const header = `[Group chat "${room.name}" · ${label}]\n`;
    if (text.startsWith(header)) return roomUserText(source, text.slice(header.length));
  }
  return '';
}

function roomLearnerTurn(room, messages) {
  return messages.some((message) => currentRoomLearnerText(room, message));
}

function admittedMemoryQuery(team, owner, claimed) {
  if (owner?.kind === 'room') {
    const room = team.room(owner.id);
    if (!room?.admin || room.admin !== owner.botId) return null;
    return claimed.map((message) => currentRoomLearnerText(room, message)).filter(Boolean).join('\n') || null;
  }
  if (!['session', 'bot'].includes(owner?.kind)) return null;
  const direct = claimed.filter((m) =>
    m?.role === 'user' && m.source?.kind === 'user' && !m.source.handoff && !isBotContext(m.source));
  return direct.length ? userTextOf(direct) : null; // a directly admitted image can have no plain text
}

export const ROUTE = '/api/learning';

async function parseKnowledgePDF(params) {
  const data = typeof params?.data === 'string' ? params.data.trim() : '';
  const raw = data || (typeof params?.base64 === 'string' ? params.base64.trim() : '');
  if (!raw) throw new LearningError('unsupported', 'reading scanned PDFs requires non-empty base64 PDF data');
  if (raw.length > Math.ceil(MAX_PDF_BYTES / 3) * 4) throw new LearningError('invalid', 'PDF data exceeds the 20 MB limit');
  const maxPages = 200;
  try {
    const parsed = await extractPdfBuffer(Buffer.from(raw, 'base64'), { ocr: true, maxPages, maxOcrPages: 80 });
    const inspectedPages = Math.min(parsed.pageCount, maxPages);
    const readable = new Set(parsed.pages.filter((page) => page.text).map((page) => page.page));
    const emptyPages = Array.from({ length: inspectedPages }, (_, i) => i + 1).filter((page) => !readable.has(page));
    return { text: parsed.text, pageCount: parsed.pageCount, ocrPages: parsed.ocrPages,
      backend: parsed.backend, title: parsed.title, emptyPages, unprocessedPages: parsed.pageCount - inspectedPages };
  } catch (error) {
    throw new LearningError('unsupported', error?.message ?? 'failed to extract PDF text');
  }
}

// Native editor writes use separate routes: older engines must not silently
// ignore a precondition and perform a legacy unconditional update.
const editor = (work, options = { readOnly: true }) => ({ store }, p) =>
  store.withNoteEdits((edits) => work(store, p, edits), options);
const quizSnapshot = (question, edits) => ({ ...question, writeTarget: edits.quizTarget(question.id) });
const checked = (kind, work) => editor((store, p, edits) => {
  if (kind === 'parent') edits.check(kind, p.notebookId, p.expectedNotebook);
  else edits.check(kind, p.id, p.expectedRevision);
  return work(store, p, edits);
}, { readOnly: false });

/** method → what it does with the library (`store`), the skill folder (`skills`) and the parameters. */
export const METHODS = {
  status: ({ store }) => ({ schemaVersion: store.version, latestSchemaVersion: SCHEMA_VERSION, search: store.fts }),
  'notebooks.list': editor((s, p, e) => s.listNotebooks().map(e.book)),
  'notebooks.get': ({ store }, p) => store.getNotebook(p.id),
  'notebooks.create': ({ store }, p) => store.createNotebook(p),
  'notebooks.update': ({ store }, p) => store.updateNotebook(p),
  'notebooks.delete': ({ store }, p) => store.deleteNotebook(p),
  'notebooks.updateChecked': checked('book', (s, p, e) => e.book(s.updateNotebook(p))),
  'notebooks.deleteChecked': checked('book', (s, p) => s.deleteNotebook(p)),
  'notes.list': editor((s, p, e) => {
    if (p.expectedNotebook !== undefined) e.check('parent', p.notebookId, p.expectedNotebook);
    return s.listNotes(p).map(e.note);
  }),
  'notes.get': editor((s, p, e) => {
    if (p.expectedRevision !== undefined) e.check('note', p.id, p.expectedRevision);
    return e.note(s.getNote(p));
  }),
  'notes.create': ({ store }, p) => store.createNote(p),
  'notes.update': ({ store }, p) => store.updateNote(p),
  'notes.delete': ({ store }, p) => store.deleteNote(p),
  'notes.createChecked': checked('parent', (s, p, e) => e.note(s.createNote(p))),
  'notes.updateChecked': checked('note', (s, p, e) => e.note(s.updateNote(p))),
  'notes.deleteChecked': checked('note', (s, p) => s.deleteNote(p)),
  'notes.search': editor((s, p, e) => {
    if (p.expectedNotebook !== undefined) e.check('parent', p.notebookId, p.expectedNotebook);
    const found = s.searchNotes(p);
    return { ...found, results: found.results.map(e.note) };
  }),
  // A page and the total used by the confirmation are one read. A change
  // anywhere in the list, including beyond the visible page, retires that total.
  'memories.page': editor((s, p, e) => ({
    items: s.listMemories(p).map(e.memory),
    snapshot: e.memorySnapshot(),
  })),
  'memories.updateChecked': checked('memory', (s, p, e) => e.memory(s.updateMemory(p))),
  'memories.deleteChecked': checked('memory', (s, p) => s.deleteMemory(p)),
  'memories.clearChecked': editor((s, p, e) => {
    e.check('memories', 1, p.expectedRevision);
    if (p.expectedCount !== e.memorySnapshot().total || !p.expectedCount) {
      throw new LearningError('conflict', 'memory count changed; confirm the new total before clearing');
    }
    return s.clearMemories();
  }, { readOnly: false }),
  'memories.list': ({ store }, p) => store.listMemories(p),
  'memories.get': ({ store }, p) => store.getMemory(p),
  'memories.create': ({ store }, p) => store.createMemory(p),
  'memories.update': ({ store }, p) => store.updateMemory(p),
  'memories.delete': ({ store }, p) => store.deleteMemory(p),
  'memories.clear': ({ store }) => store.clearMemories(),
  'memories.traces': ({ store }, p) => store.recentTraces(p),
  'memories.synthesis': ({ store }) => store.latestSynthesis(),
  'memories.synthesize': ({ store }, p) => store.saveSynthesis(p),
  // A deck token covers the cards and the notebook title used in the export.
  // The checked writes are separate routes so older engines cannot ignore them.
  'flashcards.count': editor((s, p, e) => {
    e.check('parent', p.notebookId, p.expectedNotebook);
    return s.flashcardCount(p);
  }),
  'flashcards.deck': editor((s, p, e) => {
    e.check('parent', p.notebookId, p.expectedNotebook);
    return { items: s.listFlashcards(p), revision: e.deckRevision(p.notebookId) };
  }),
  'flashcards.createChecked': checked('parent', (s, { notebookId, front, back, tags }) =>
    s.createFlashcard({ notebookId, front, back, tags })),
  'flashcards.deleteChecked': checked('parent', (s, p, e) => {
    e.check('deck', p.notebookId, p.expectedRevision);
    return s.deleteFlashcardFromBook(p);
  }),
  'flashcards.exportAnkiChecked': editor((s, p, e) => {
    e.check('parent', p.notebookId, p.expectedNotebook);
    e.check('deck', p.notebookId, p.expectedRevision);
    return s.exportAnki(p);
  }),
  'flashcards.list': ({ store }, p) => store.listFlashcards(p),
  'flashcards.create': ({ store }, p) => store.createFlashcard(p),
  'flashcards.delete': ({ store }, p) => store.deleteFlashcard(p),
  'flashcards.exportAnki': ({ store }, p) => store.exportAnki(p),
  'mastery.listChecked': editor((s, p, e) => s.listMasteryPaths().map(e.path)),
  'mastery.getChecked': editor((s, p, e) => {
    e.check('pathIdentity', p.id, p.expectedIdentity);
    return e.path(s.getMasteryPath(p));
  }),
  'mastery.updateNodeChecked': checked('path', (s, { id, ordinal, status, masteryScore }, e) =>
    e.path(s.updateMasteryNode({ pathId: id, ordinal, status, masteryScore }))),
  'mastery.deleteChecked': checked('path', (s, p) => s.deleteMasteryPath(p)),
  'mastery.list': ({ store }) => store.listMasteryPaths(),
  'mastery.get': ({ store }, p) => store.getMasteryPath(p),
  'mastery.create': ({ store }, p) => store.createMasteryPath(p),
  'mastery.updateNode': ({ store }, p) => store.updateMasteryNode(p),
  'mastery.delete': ({ store }, p) => store.deleteMasteryPath(p),
  'visuals.page': editor((s, p, e) => s.listVisuals(p).map(e.visual)),
  'visuals.getChecked': editor((s, p, e) => {
    e.check('visual', p.id, p.expectedRevision);
    return e.visual(s.getVisual(p));
  }),
  'visuals.deleteChecked': checked('visual', (s, p) => s.deleteVisual(p)),
  'visuals.list': ({ store }, p) => store.listVisuals(p),
  'visuals.get': ({ store }, p) => store.getVisual(p),
  'visuals.create': ({ store }, p) => store.saveVisual(p),
  'visuals.delete': ({ store }, p) => store.deleteVisual(p),
  'settings.get': ({ store }) => store.getSettings(),
  'settings.update': ({ store, index, runner }, p) => {
    const settings = store.updateSettings(p);
    if (p.researchWeb === false) runner.pauseWebRuns();
    if (p.appleEmbedding === true) index();
    return settings;
  },
  'modes.list': () => MODE_IDS.map((id) => ({ id, skill: MODES[id].skill })),
  'sessions.getMode': ({ store }, p) => store.getSessionMode(p),
  'sessions.setMode': ({ store }, p) => store.setSessionMode(p),
  'sessions.list': ({ store }, p) => store.listSessionModes(p),
  // The learning record: sessions whose mode was ended (学习记录), and taking one off it.
  'sessions.history': ({ store }, p) => store.listLearningHistory(p),
  'sessions.hide': ({ store }, p) => store.hideLearningHistory(p),
  // Learning modes of Bots and group chats (dsbot.mjs): `kind` 'bot' or 'room', `id` the
  // Bot's or the group's id. A group needs an admin: the admin teaches.
  'owners.get': ({ store, team }, p) => ownerStatus(store, team, p, store.getOwnerMode(p)),
  'owners.set': ({ store, team }, p) => {
    if (p?.kind === 'room' && p?.mode !== null && !team?.room(String(p?.id ?? ''))?.admin) {
      throw new LearningError('conflict', 'the group has no admin; set one in the group\'s details first');
    }
    return ownerStatus(store, team, p, store.setOwnerMode(p));
  },
  'owners.list': ({ store, team }) => store.listOwnerModes().map((o) => ownerStatus(store, team, o, o)),
  'owners.history': ({ store, team }) => store.listOwnerHistory().map((o) => ownerStatus(store, team, o, o)),
  'owners.hide': ({ store }, p) => store.hideOwnerHistory(p),
  'chatPlugins.tone.get': ({ store }, p) => tonePreference(store, p),
  'chatPlugins.tone.set': ({ store }, p) => setTonePreference(store, p),
  'chatPlugins.preferences.get': ({ store }) => chatPluginPreferences(store),
  'chatPlugins.preferences.set': ({ store }, p) => setChatPluginPreference(store, p),
  'companion.lifecycle': ({ companion }, p) => (companion ? companion.setLifecycle(p) : { state: 'foreground' }),
  'companion.meta': ({ companion }) => (companion ? companion.meta() : { fishHomeSessionId: null, fishSessionIds: [], fishBoundBotId: null, fishBoundBotName: '', fishBoundSessionId: null, hiddenFishSessionIds: [], hiddenFishWorkspaceIds: [], heartbeatEngineIds: [], appState: 'foreground' }),
  'companion.fishBind': ({ companion }, p) => (companion ? companion.bindFishBot(p) : { ok: false, bound: false, botId: null, botName: '', sessionId: null }),
  'companion.fishBinding': ({ companion }) => (companion ? companion.fishBinding() : { bound: false, botId: null, botName: '', sessionId: null }),
  'companion.heartbeatBook': ({ companion }, p) => (companion ? companion.readHeartbeatBook(p) : { exists: false, name: '', content: '' }),
  'skills.list': ({ skills }) => skills().list(),
  'skills.get': ({ skills }, p) => skills().get(p),
  'skills.create': ({ skills }, p) => skills().create(p),
  'skills.update': ({ skills }, p) => skills().update(p),
  'skills.delete': ({ skills }, p) => skills().delete(p),
  // M3: the light knowledge base. Vectors come from the app (NLEmbedding or an OpenAI-compatible
  // provider whose key stays in the Keychain); the engine stores and compares them.
  'kb.status': ({ store, embedder }) => ({
    search: store.kbFts,
    vectors: store.vectorStatus(),
    appleEmbedding: { available: Boolean(embedder), enabled: store.getSettings().appleEmbedding },
  }),
  'kb.collections.list': ({ store }) => store.listCollections(),
  'kb.collections.create': ({ store }, p) => store.createCollection(p),
  'kb.collections.delete': ({ store }, p) => store.deleteCollection(p),
  'kb.documents.list': ({ store }) => store.listDocuments(),
  'kb.documents.get': ({ store }, p) => store.getDocument(p),
  'kb.documents.source': ({ store }, p) => new Response(store.documentPDF(p), {
    headers: { 'content-type': 'application/pdf', 'cache-control': 'no-store' },
  }),
  'kb.documents.import': async ({ store, index, requireCurrentLibrary }, p) => {
    const hasText = typeof p.text === 'string' && p.text.trim().length > 0;
    const pdf = p.kind === 'pdf' && !hasText && (p.data || p.base64) ? await parseKnowledgePDF(p) : null;
    requireCurrentLibrary?.(store);
    const document = store.importDocument(pdf ? {
      ...p, kind: pdf.ocrPages ? 'ocr' : 'pdf', text: pdf.text,
    } : p);
    index();
    return pdf ? {
      ...document, pageCount: pdf.pageCount, emptyPages: pdf.emptyPages, unprocessedPages: pdf.unprocessedPages,
    } : document;
  },
  'kb.documents.delete': ({ store }, p) => store.deleteDocument(p),
  'kb.chunks.get': ({ store }, p) => store.getChunk(p),
  'kb.vectors.pending': ({ store }, p) => store.pendingVectors(p),
  'kb.vectors.put': ({ store }, p) => store.putVectors(p),
  'kb.vectors.clear': ({ store }, p) => store.clearVectors(p),
  // Embeds any chunk still lacking an Apple vector; answers at once, the work runs on.
  'kb.vectors.index': ({ embedder, index }) => ({ started: Boolean(embedder && index()) }),
  'kb.smartSearch': ({ store, embedder, requireCurrentLibrary }, p) => smartSearchKnowledge(store, { ...p, embedder, requireCurrentLibrary }),
  // With Apple's embedding on, the query is embedded for each Apple model that has vectors
  // and searched beside the keyword ranking; vectors the app sends (`queryVectors`, from an
  // OpenAI-compatible provider) join in. Without it, keyword search only.
  'kb.search': async ({ store, embedder, requireCurrentLibrary }, p) => {
    let extra = [];
    let scopeRevisions;
    if (embedder && store.getSettings().appleEmbedding && typeof p.query === 'string' && p.query.trim()) {
      scopeRevisions = store.knowledgeScopeRevisions(p);
      try { extra = await appleQueryVectors(store, embedder, p.query); } catch { extra = []; }
    }
    requireCurrentLibrary?.(store);
    const queryVectors = [...(Array.isArray(p.queryVectors) ? p.queryVectors : []), ...extra];
    return store.searchKnowledge({ ...p, queryVectors: queryVectors.length ? queryVectors : undefined }, { scopeRevisions });
  },
  // Scanned PDFs: decode base64 PDF bytes via local PDFKit + VisionKit OCR (on iOS) or unpdf.
  // Returns `unsupported` when bytes are missing or contain no extractable text without OCR.
  'kb.parse.cloud': (_ctx, p) => parseKnowledgePDF(p),
  // M4: the question bank and the mistake book. The model saves and grades through the
  // learning_quiz tool; the app lists, redoes and deletes through these routes.
  'quiz.questions.list': ({ store }, p) => store.listQuestions(p),
  // Keep the row and its practice state together, including for today's due
  // list. SQLite may reuse an old ID even within the same millisecond.
  'quiz.questions.page': editor((s, p, e) =>
    s.listQuestions({ ...p, withAnswer: false }).map(q => quizSnapshot(q, e))),
  'quiz.questions.getChecked': editor((s, p, e) => {
    e.check('quiz', p.id, p.expectedRevision);
    return quizSnapshot(s.getQuestion({ id: p.id }), e);
  }),
  'quiz.questions.deleteChecked': checked('quiz', (s, { id }) => s.deleteQuestion({ id })),
  'quiz.questions.get': ({ store }, p) => {
    const question = { id: p.id, withAnswer: p.withAnswer !== false };
    return p.writeTarget === true ? store.practiceQuestion(question) : store.getQuestion(question);
  },
  'quiz.questions.create': ({ store }, p) => store.saveQuestions({ questions: p.questions, source: 'user' }),
  'quiz.questions.delete': ({ store }, p) => store.deleteQuestion(p),
  'quiz.topics': ({ store }) => store.quizTopics(),
  'quiz.answer': ({ store }, { modelScore: _modelScore, ...p }) => store.answerQuestion(p),
  'quiz.photo.models': photoQuizModels,
  'quiz.photo.grade': gradePhotoQuiz,
  'quiz.rate': ({ store }, p) => store.rateQuestion(p),
  'quiz.attempts': ({ store }, p) => store.listAttempts(p),
  // D53: today's review of the mistake book, and 学习统计. `tzOffset`: the phone's clock.
  'quiz.review': ({ store }, p) => store.reviewPlan(p),
  'quiz.reviewChecked': editor((s, p, e) => {
    const plan = s.reviewPlan(p);
    return { ...plan, questions: plan.questions.map(q => quizSnapshot(q, e)) };
  }),
  'stats.get': ({ store }, p) => store.learningStats(p),
  // M5: research jobs. The model starts them with the deep_research tool; the app lists them,
  // reads reports, resumes a paused job (with the model it started with) and cancels.
  'research.list': ({ store }, p) => store.listResearchJobs(p),
  'research.get': ({ store }, p) => researchResult(store, p.id),
  'research.claims': ({ store }, p) => store.listClaims({ jobId: store.getResearchJob({ id: p.id, withReport: false }).id }),
  'research.resume': ({ runner, signal }, p) => runner.continueFromApp(p, undefined, signal),
  'research.confirmClarification': ({ runner, signal }, p) => runner.continueFromApp(p, 'clarification', signal),
  'research.confirmOutline': ({ runner, signal }, p) => runner.continueFromApp(p, 'outline', signal),
  'research.saveToNotebook': ({ store }, p) => {
    const job = store.getResearchJob({ id: p.id, withReport: true });
    if (!job.report) throw new LearningError('conflict', 'research report is not ready yet');
    let notebookId = p.notebookId;
    if (!Number.isInteger(notebookId)) {
      const existing = store.listNotebooks().find((b) => b.title === '深度研究报告');
      notebookId = existing ? existing.id : store.createNotebook({ title: '深度研究报告' }).id;
    }
    return store.createNote({ notebookId, title: job.topic.slice(0, 180), body: job.report });
  },
  'research.cancel': ({ runner }, p) => runner.cancel(p.id),
  'research.delete': ({ store, runner }, p) => {
    if (runner.running.has(p.id)) throw new LearningError('conflict', 'cancel the research before deleting it');
    return store.deleteResearchJob(p);
  },
  'research.config.get': ({ store, credentials }) => describeResearchConfig(store, credentials?.()),
  'research.config.set': ({ store, credentials }, p) => updateResearchConfig(store, credentials?.(), p),
  'research.models': ({ store, credentials, fetchImpl }, p) => listProfileModels({ store, credentials: credentials?.(), params: p, ...(fetchImpl ? { fetchImpl } : {}) }),
  'research.test': ({ store, credentials, fetchImpl }, p) => testCustomProfile({ store, credentials: credentials?.(), params: p, ...(fetchImpl ? { fetchImpl } : {}) }),
  // M6: export, import, backup, restore and deleting all learning data. Only `$DSH_HOME/learning`
  // is touched (portable.mjs).
  'data.summary': ({ store }, p) => summary(store, p?.detailed === true),
  'data.reviewDeletion': ({ portable }) => portable.reviewDeletion(),
  'data.deleteChecked': ({ portable }, p) => portable.deleteAll(p, true),
  'data.export': ({ portable }, p) => portable.export(p),
  'data.import': ({ portable }, p) => portable.import(p),
  // `local`: the phone's time as YYYY-MM-DD-HH-mm-ss, for the file name (portable.mjs stamp).
  'backup.create': ({ portable }, p) => portable.backup(p),
  'backup.list': ({ portable }) => portable.listBackups(),
  'backup.restore': ({ portable }, p) => portable.restore(p),
  'backup.delete': ({ portable }, p) => portable.deleteBackup(p),
  'data.delete': ({ portable }, p) => portable.deleteAll(p),
};

const STATUS = { invalid: 400, 'not-found': 404, conflict: 409, unsupported: 422, unavailable: 503 };

/** A Bot's or a group's learning mode as the app shows it: with names, the teacher, and whether it is paused. */
function ownerStatus(store, team, ref, record) {
  const kind = String(ref?.kind ?? '');
  const id = String(ref?.id ?? '');
  const out = { kind, id, mode: record?.mode ?? null, updatedAt: record?.updatedAt ?? null, endedAt: record?.endedAt ?? null };
  if (kind === 'bot') {
    const bot = team?.bot(id);
    if (bot) out.name = bot.name;
  } else if (kind === 'room') {
    const room = team?.room(id);
    if (room) {
      out.name = room.name;
      if (room.admin) out.teacher = { id: room.admin, name: team.bot(room.admin)?.name ?? room.admin };
      out.paused = out.mode !== null && !room.admin;
    }
  }
  return out;
}

const json = (value, status = 200) =>
  new Response(JSON.stringify(value), { status, headers: { 'content-type': 'application/json' } });

/**
 * Answer one call: what the route sends back for `method` with `params`. A Response, or a
 * promise of one for the methods that wait on something (kb.search embeds the query).
 * @param {() => LearningStore} open - the library, opened on first use.
 * @param {string} method
 * @param {object} params
 * @param {() => SkillFiles} [skills] - the skill folder.
 * @param {{ embedder?: object|null, index?: () => unknown }} [kb] - Apple's embedding and the indexer.
 */
export function call(open, method, params, skills = () => new SkillFiles(skillsDir()), kb = {}) {
  const run = METHODS[method];
  if (!run) return json({ error: { kind: 'invalid', message: `unknown method ${method}` } }, 404);
  if (params === null || typeof params !== 'object' || Array.isArray(params)) {
    return json({ error: { kind: 'invalid', message: 'the body must be a JSON object' } }, 400);
  }
  const fail = (error) => {
    if (error instanceof LearningError) {
      return json({ error: { kind: error.kind, message: error.message } }, STATUS[error.kind] ?? 400);
    }
    return json({ error: { kind: 'internal', message: String(error?.message ?? error) } }, 500);
  };
  const done = (value) => value instanceof Response ? value : json({ ok: true, result: value ?? null });
  try {
    const where = {
      skills,
      embedder: kb.embedder ?? null,
      index: kb.index ?? (() => null),
      runner: kb.runner,
      portable: kb.portable,
      team: kb.team,
      companion: kb.companion,
      credentials: kb.credentials,
      fetchImpl: kb.fetchImpl,
      get: kb.get,
      requireCurrentLibrary: kb.requireCurrentLibrary,
      signal: kb.signal,
    };
    Object.defineProperty(where, 'store', { get: open });
    const value = run(where, params);
    return value && typeof value.then === 'function' ? value.then(done, fail) : done(value);
  } catch (error) {
    return fail(error);
  }
}

/**
 * A note about research this conversation left paused (the app was closed mid-run), once per
 * job and engine run: the model resumes it instead of starting over, and tells the learner
 * where it can be continued. Undefined when there is nothing to say.
 * @param {LearningStore} store
 * @param {string} sessionId
 * @param {{ running: Map<number, unknown>, told: Set<number> }} state
 */
export function pausedResearchNote(store, sessionId, { running, told, keyOf = (id) => id }) {
  const key = keyOf(sessionId);
  if (!key) return;
  const paused = store.listResearchJobs({ limit: 50 }, id => Boolean(id && keyOf(id) === key))
    .filter((j) => j.status === 'paused' && !running.has(j.id) && !told.has(j.id));
  if (!paused.length) return undefined;
  for (const j of paused) told.add(j.id);
  const lines = paused.map((j) => {
    const reason = researchPauseReason(j.phase);
    const next = j.awaitingClarification ? 'ask the learner for answers before action "confirm_clarification"'
      : j.awaitingOutline ? 'show the outline and wait for approval before action "confirm_outline"'
        : 'action "resume" to continue with finished parts kept';
    return `- research #${j.id} "${j.topic}": ${j.blocksDone}/${j.blocks} parts done${reason ? ` (${reason})` : ''}. ${next}.`;
  });
  return noteMessage([{
    name: 'learning-research',
    text: 'Deep research in this conversation is paused:\n'
      + `${lines.join('\n')}\n`
      + 'Use deep_research action "status" with that id for details. Only continue at the learner’s request. '
      + 'Do not start a new research on the same question. Mention it briefly once if needed. '
      + 'It can also be continued in the app under 设置 → 学习 → 深度研究.',
  }]);
}

/**
 * The note for one turn of `sessionId`, or undefined when there is nothing to say. A plain
 * conversation keeps its own mode; a Bot's chat and a group member's Session follow the
 * Bot's or the group's (dsbot.mjs); a group's own Session gets nothing.
 * @param {LearningStore} store
 * @param {string} sessionId
 * @param {readonly object[]} messages - the step's new messages.
 * @param {{ skillDir?: string, team?: import('./dsbot.mjs').TeamIndex, memoryQuery?: string | null }} [options]
 */
export function turnNote(store, sessionId, messages, options = {}) {
  const owner = learningOwner(options.team, sessionId);
  if (!['session', 'bot', 'room'].includes(owner.kind)) return undefined;
  if (owner.kind !== 'session') return ownerNote(store, owner, sessionId, messages, options);
  const session = store.getSessionMode({ sessionId });
  if (!session) {
    // Out of learning just now: say so once, or the model keeps to the mode it was given.
    const left = store.takeLeftMode({ sessionId });
    return left ? noteMessage(leftSections(left)) : undefined;
  }
  const announce = session.announced !== session.mode;
  const instructions = announce ? modeInstructions(session.mode, options.skillDir) : undefined;
  const memories = options.memoryQuery !== null && store.getSettings().injectMemories
    ? pickMemories(store.recentMemories(), options.memoryQuery ?? userTextOf(messages))
    : [];
  const message = noteMessage(noteSections({ mode: session.mode, announce, instructions, memories }));
  if (announce) store.markAnnounced({ sessionId, mode: session.mode });
  return message;
}

/**
 * The note for a Bot's chat or a group member's Session. The full note is given once per
 * Session and role (a Bot's fresh part, a member new to the group, a new admin get it again);
 * an ended mode is told once to each Session that had it. A group without an admin is paused.
 */
function ownerNote(store, owner, sessionId, messages, { skillDir, team, memoryQuery }) {
  const record = store.ownerRecord(owner);
  if (!record) return undefined;
  const seen = store.ownerSession({ ...owner, sessionId });
  if (record.endedAt !== null) {
    if (!seen?.announced || seen.toldEndAt === record.endedAt) return undefined;
    store.markOwnerSession({ ...owner, sessionId, announced: null, toldEndAt: record.endedAt });
    const announce = owner.kind === 'bot' || team?.room(owner.id)?.admin === owner.botId;
    return noteMessage(leftSections(record.mode, { announce }));
  }
  let role = 'bot';
  let room;
  if (owner.kind === 'room') {
    room = team?.room(owner.id);
    if (!room?.admin) return undefined;
    role = owner.botId === room.admin ? 'teacher' : 'member';
  }
  const tag = `${record.mode}:${role}`;
  const announce = seen?.announced !== tag;
  let sections;
  if (role === 'member') {
    sections = memberSections({ mode: record.mode, announce, roomName: room.name, teacher: team.bot(room.admin)?.name ?? room.admin });
  } else {
    const instructions = announce ? modeInstructions(record.mode, skillDir) : undefined;
    const memories = memoryQuery !== null && store.getSettings().injectMemories
      ? pickMemories(store.recentMemories(), memoryQuery ?? learnerTextOf(messages)) : [];
    sections = noteSections({ mode: record.mode, announce, instructions, memories });
    if (announce) {
      sections = role === 'teacher'
        ? [...sections, ...teacherSections({ roomName: room.name, members: room.members.filter((id) => id !== room.admin).map((id) => team.bot(id)?.name ?? id) })]
        : [...sections, ...botSections()];
    }
  }
  const message = noteMessage(sections);
  if (announce) store.markOwnerSession({ ...owner, sessionId, announced: tag, toldEndAt: seen?.toldEndAt ?? null });
  return message;
}

/**
 * Whether `sessionId` is learning now with the quiz tool: a plain learning session, a Bot in
 * a learning mode, or the admin of a group in one.
 */
export function quizAllowed(store, team, sessionId) {
  const owner = learningOwner(team, sessionId);
  if (owner.kind === 'session') return store.getSessionMode({ sessionId }) !== null;
  if (owner.kind === 'bot') return store.getOwnerMode(owner) !== null;
  if (owner.kind === 'room') return store.getOwnerMode(owner) !== null && team.room(owner.id)?.admin === owner.botId;
  return false;
}

export default class Learning {
  static inject = ['connection', 'agents', 'tools'];

  /**
   * @param {object} ctx
   * @param {{ file?: string, storeOptions?: object, skillsDir?: string, skillDir?: string }} [config]
   *   tests point `file` (the library), `skillsDir` (the user's skills) and `skillDir`
   *   (the bundled mode skills) elsewhere.
   */
  constructor(ctx, config = {}) {
    let store;
    let replacingLibrary = false;
    const requireLibraryAvailable = () => {
      if (replacingLibrary) throw new LearningError('conflict', 'the learning library is being replaced; try again when it finishes');
    };
    const requireCurrentLibrary = (previous) => {
      requireLibraryAvailable();
      if (previous !== store) throw new LearningError('conflict', 'the learning library changed; try the operation again');
    };
    const open = () => {
      requireLibraryAvailable();
      if (!store) {
        store = new LearningStore(config.file ?? libraryFile(), config.storeOptions);
        // Nothing runs before this plugin starts: research left `running` by a stopped engine is paused.
        try { store.pauseInterruptedResearch(); } catch { /* an older library without research tables cannot be here */ }
      }
      return store;
    };
    const skills = () => new SkillFiles(config.skillsDir ?? skillsDir());
    // Apple's embedding (null off iOS, or when a test passes `embedder: null`). Indexing runs
    // in the background, one run at a time, and stops when the plugin is disposed.
    const embedder = config.embedder !== undefined ? config.embedder : appleEmbedder();
    let stop = new AbortController();
    let indexing = null;
    let indexRequested = false;
    const index = () => {
      if (!embedder || stop.signal.aborted) return null;
      if (indexing) { indexRequested = true; return indexing; }
      let library;
      try {
        library = open();
        if (!library.getSettings().appleEmbedding) return null;
      } catch {
        return null;
      }
      const signal = stop.signal;
      const attempted = new Set();
      indexing = Promise.resolve().then(async () => {
        const warn = (error) => { if (!signal.aborted) ctx.logger?.warn?.(`learning: indexing stopped: ${error?.message ?? error}`); };
        try {
          while (!signal.aborted && library.getSettings().appleEmbedding) {
            indexRequested = false;
            try { await embedPending(library, embedder, { signal, attempted }); }
            catch (error) { warn(error); }
            if (!indexRequested) break;
          }
        } catch (error) { warn(error); }
        finally {
          indexing = null;
          indexRequested = false;
        }
      });
      return indexing;
    };
    this.indexing = () => indexing;
    const service = (name) => {
      if (config.services && name in config.services) return config.services[name];
      try { return ctx.get?.(name); } catch { return undefined; }
    };
    const runner = new ResearchRunner({
      open,
      get: service,
      embedder,
      logger: ctx.logger,
      ...(config.callModel ? { callModel: config.callModel } : {}),
      ...(config.fetchImpl ? { fetchImpl: config.fetchImpl } : {}),
    });
    this.research = runner;
    // ds-bot's saved team, read only (dsbot.mjs): which Bot or group a Session belongs to.
    const team = new TeamIndex(() => config.teamFile ?? teamFile(path.dirname(path.dirname(config.file ?? libraryFile()))));
    this.team = team;
    if (config.companionMemoryShadow === true) {
      const shadow = createCompanionMemoryShadow(team);
      ctx.on('session/event', (session, event) => shadow.observe(session, event));
      this.companionMemoryStats = shadow.summary;
    }
    const companion = createCompanionBridge(ctx, { team, logger: ctx.logger });
    this.companion = companion;
    // One research at a time per Bot or group, not per Session (a group runs one per member).
    runner.keyOf = (sessionId) => ownerKey(team, sessionId);
    // M6: the library's own folder, and the operations that close and replace or remove it.
    const libraryPath = () => config.file ?? libraryFile();
    const learningDir = () => path.dirname(libraryPath());
    const busy = () => {
      if (runner.running.size) throw new LearningError('conflict', 'research is running; stop it first');
    };
    const drainIndexer = async () => {
      stop.abort();
      await indexing?.catch(() => {});
    };
    // Native whole-library deletion is a two-step action. Keep just the latest
    // review, in memory. A reopen, an export/backup mutation, a write on this
    // connection or an external commit makes the confirmation obsolete.
    let deletionReview;
    const changes = library => library.db.prepare('SELECT total_changes() AS n').get().n;
    const version = library => library.db.prepare('PRAGMA main.data_version').get().data_version;
    const closeLibrary = () => {
      deletionReview = undefined;
      store?.close();
      store = undefined;
    };
    const replacing = async (replace) => {
      requireLibraryAvailable();
      busy();
      replacingLibrary = true;
      try {
        await drainIndexer();
        return replace();
      } finally {
        stop = new AbortController();
        replacingLibrary = false;
      }
    };
    const portable = {
      reviewDeletion: () => {
        const library = open();
        return library.transaction(() => {
          const revision = library.db.prepare('SELECT lower(hex(randomblob(16))) AS tag').get().tag;
          const counts = { ...summary(library, true), backups: listBackups(learningDir()).length };
          deletionReview = { library, revision, changes: changes(library), version: version(library) };
          return { ...counts, revision };
        });
      },
      export: (p) => {
        deletionReview = undefined;
        return exportLibrary(open(), learningDir(), Date.now(), {
          local: p?.local, includeMemoryEvidence: p?.includeMemoryEvidence,
        });
      },
      import: (p) => (p?.data !== undefined ? importLibrary(open(), p.data) : importExport(open(), String(p?.path ?? ''))),
      backup: (p) => {
        deletionReview = undefined;
        return publicBackup(backupLibrary(open(), learningDir(), Date.now(), { local: p?.local }));
      },
      listBackups: () => listBackups(learningDir()).map(publicBackup),
      deleteBackup: (p) => {
        requireLibraryAvailable();
        deletionReview = undefined;
        return deleteBackup(learningDir(), p?.name);
      },
      restore: async (p) => {
        requireLibraryAvailable();
        const name = String(p?.name ?? '');
        const found = listBackups(learningDir()).find((b) => b.name === name);
        if (!found) throw new LearningError('not-found', `no backup named ${name}`);
        let current, blocked;
        try { current = open(); }
        catch (error) {
          if (!(error instanceof LearningReferenceConflict)) throw error;
          blocked = error;
        }
        const result = await replacing(() => {
          // A backup is a data operation, not permission to re-enable anything
          // the user explicitly turned off on the receiving device.
          const keepDisabled = blocked?.keepDisabled ?? Object.fromEntries(Object.entries(current.getSettings())
            .filter(([key, value]) => value === false && current.hasExplicitSetting(key)));
          return restoreLibrary(libraryPath(), found.path, () => {
            if (blocked) return retainBlockedLibrary(libraryPath(), blocked);
            try { return snapshotBeforeRestore(current, learningDir(), keepDisabled, p?.local); }
            finally { closeLibrary(); }
          }, config.storeOptions, { keepDisabled });
        });
        open();
        return result;
      },
      deleteAll: async (p, checked = false) => {
        if (p?.confirm !== 'delete-learning-data') throw new LearningError('invalid', 'confirm must be "delete-learning-data"');
        const ensureReviewed = () => {
          const seen = deletionReview;
          if (checked && (!seen || seen.revision !== p.expectedRevision || seen.library !== store ||
              seen.changes !== changes(store) || seen.version !== version(store))) {
            throw new LearningError('conflict', 'the learning library changed; review it again before deleting');
          }
        };
        ensureReviewed();
        return replacing(() => {
          ensureReviewed(); // after the indexer stopped, before closing the same connection
          closeLibrary();
          return deleteLearningData(learningDir());
        });
      },
    };
    const kb = { embedder, index, runner, portable, team, companion, requireCurrentLibrary,
      credentials: () => service('credentials'), fetchImpl: config.fetchImpl, get: service };
    for (const method of Object.keys(METHODS)) {
      ctx.effect(() => ctx.connection.fetch.register({
        path: `${ROUTE}/${method}`,
        methods: ['POST'],
        requestBody: 'buffered',
        fetch: async (request) => {
          let params;
          try {
            const raw = await request.text();
            params = raw.trim() ? JSON.parse(raw) : {};
          } catch {
            return json({ error: { kind: 'invalid', message: 'the body is not JSON' } }, 400);
          }
          return call(open, method, params, skills, { ...kb, signal: request.signal });
        },
      }), `learning: ${method}`);
    }

    // A job notice can open a turn or be injected into a busy one. Track the
    // latest eligible input using the runtime's Session, Agent, turn and signal.
    const researchTurns = new WeakMap();
    const learnerTurns = new WeakMap();
    const sameModeOwner = (a, b) => a?.kind === b?.kind && a?.id === b?.id && a?.botId === b?.botId;
    const modeOwner = (agent) => companion.isHeartbeatEngineSession(agent) ? undefined : switchOwner(team, agent);
    // Capture the SQLite witness before selecting memory. A commit on another
    // connection during selection must not be mistaken for the initial version.
    const memoryGrant = (library, sessionId, owner, query) => {
      if (query === null) return undefined;
      const current = library.memoryGrant();
      return () => {
        if (replacingLibrary || store !== library || !current()) return false;
        try {
          const now = learningOwner(team, sessionId);
          const mode = owner.kind === 'session' ? library.getSessionMode({ sessionId }) : library.getOwnerMode(owner);
          return sameModeOwner(owner, now) && Boolean(mode)
            && (owner.kind !== 'room' || team.room(owner.id)?.admin === owner.botId);
        } catch { return false; }
      };
    };
    const proposals = skillProposalRoute({ team, companion, skills,
      taskEnd: config.taskEndSkillProposals ?? (() => {
        try {
          return open().taskEndSkillProposalPreference() ?? process.env.FIREFLY_TASK_END_SKILL_PROPOSALS === '1';
        } catch {
          return false;
        }
      }),
      warn: (kind) => ctx.logger?.warn?.(`learning: could not stage completed task skill (${kind})`),
    });
    // On an unsupported LLM build the pinned pre-dispatch patch may not run.
    // Ordinary clean history still works; stop only a request whose hidden
    // memory remains unfiltered. Keep the local conversation intact.
    ctx.on('llm/stream', (options, next) => {
      if (projectLearningMemory(options) === options) return next();
      const action = options.purpose === 'compaction' ? 'compact this conversation' : 'send this request';
      throw new Error('Firefly cannot safely ' + action + ' on this engine version. Update the Firefly engine or start a new conversation.');
    });
    if (typeof ctx.tools?.resolve === 'function') installChatPluginPolicies(ctx, open, team, companion, proposals);
    ctx.on('session/event', (session, event) => {
      const learner = learnerTurns.get(session);
      if (event.type === 'turn/end') {
        if (learner?.turn === event.data?.turn) learnerTurns.delete(session);
        if (researchTurns.get(session)?.turn === event.data?.turn) researchTurns.delete(session);
      }
      proposals.finish(session, event);
    });
    if (ctx.tools?.register) {
      ctx.effect(() => ctx.tools.register(proposals.tool, { when: proposals.when }), 'learning: stage skill proposal');
      const privateBot = agent => {
        const session = agent?.session;
        if (!session?.header?.cwd || session.header.delegationDepth > 0) return;
        const owner = modeOwner(agent);
        if (owner?.kind === 'bot' && (team.currentBotSession(owner.id) ?? owner.id) === session.id) return owner.id;
      };
      const pageTool = botPdfTool(ctx, agent => {
        const turn = learnerTurns.get(agent?.session);
        if (turn && turn.agent === agent && !turn.signal.aborted && turn.owner.kind === 'bot' && turn.owner.id === privateBot(agent)) return turn;
      });
      if (pageTool) ctx.effect(() => ctx.tools.register(pageTool, {
        when: ({ agent }) => Boolean(privateBot(agent)),
      }), 'learning: private PDF page');
      const modeTool = learningModeTool((mode, exec) => {
        const { agent, signal } = exec;
        signal?.throwIfAborted();
        const owner = modeOwner(agent);
        const learner = learnerTurns.get(agent?.session);
        if (!owner || learner?.agent !== agent || learner.signal?.aborted || !sameModeOwner(owner, learner.owner)) {
          throw new LearningError('conflict', 'mode switching needs a current message from the learner in this chat');
        }
        const store = open();
        const memoryQuery = learner.memoryAllowed ? '' : null;
        const grant = memoryGrant(store, agent.session.id, owner, memoryQuery);
        const outcome = store.transaction(() => {
          const previous = store.getOwnerMode(owner)?.mode ?? null;
          if (previous === mode) return { changed: false };
          store.setOwnerMode({ ...owner, mode });
          const note = turnNote(store, agent.session.id, [], { skillDir: config.skillDir, team, memoryQuery })
            ?? (mode === null ? noteMessage(leftSections(previous)) : undefined);
          return { changed: true, note };
        });
        // This lands after the tool result in the current turn. The next model step
        // also reassembles the tool list and chat plugin prompts from the saved mode.
        if (outcome.note) {
          exec.deferContext(outcome.note);
          admitLearningNote(learner.signal, outcome.note, grant);
        }
        return { mode, changed: outcome.changed };
      });
      ctx.effect(() => ctx.tools.register(modeTool, { when: ({ agent }) => Boolean(modeOwner(agent)) }), 'learning: mode tool');
      // M4: the model's way into the question bank, offered only in learning sessions.
      const inLearning = ({ agent }) => {
        const sessionId = agent?.session?.id;
        if (typeof sessionId !== 'string' || !sessionId || agent?.session?.header?.origin === 'subagent') return false;
        try { return quizAllowed(open(), team, sessionId); } catch { return false; }
      };
      const mainSession = ({ agent }) => agent?.session?.header?.origin !== 'subagent' && !companion.isHeartbeatEngineSession(agent);
      // DSH resolves the tool set before pre-step admits the learner's message.
      // Check the live claim at execution, including after asynchronous KB reads.
      const learnerClaim = ({ agent, signal } = {}) => {
        const current = researchTurns.get(agent?.session);
        const owner = current?.learnerOwner;
        if (!owner || current.agent !== agent || current.signal?.aborted || signal?.aborted || !mainSession({ agent })) return;
        if (!sameModeOwner(owner, learningOwner(team, agent.session.id))) return;
        if (owner.kind === 'room' && team.room(owner.id)?.admin !== owner.botId) return;
        return owner;
      };
      const registerLibraryTool = (tool, when = mainSession) => {
        const guarded = { ...tool, async execute(args, exec) {
          const claim = learnerClaim(exec);
          if (!claim || !when(exec)) throw new LearningError('conflict', 'learning tools require current learner input and permission');
          // Other tools commit synchronously. Never report a committed write as cancelled.
          if (tool.name !== 'learning_kb') return tool.execute(args, exec);
          const result = await tool.execute(args, exec);
          if (learnerClaim(exec) !== claim) throw new LearningError('conflict', 'learning turn changed');
          return result;
        } };
        ctx.effect(() => ctx.tools.register(guarded, { when }), 'learning: ' + tool.name);
      };
      ctx.effect(() => ctx.tools.register(quizTool(open, {
        allowed: inLearning,
        keyOf: id => ownerKey(team, id),
        turnOf: agent => researchTurns.get(agent.session)?.turn,
        canWrite: learnerClaim,
      }), { when: inLearning }), 'learning: quiz tool');
      registerLibraryTool(kbTool(open, { embedder, requireCurrentLibrary }));
      registerLibraryTool(notebookTool(open));
      registerLibraryTool(memoryTool(open), exec => {
        try { return mainSession(exec) && inLearning(exec) && open().getSettings().injectMemories; }
        catch { return false; }
      });
      const backgroundTurn = (agent) => {
        const current = researchTurns.get(agent?.session);
        return Boolean(current && current.agent === agent && (current.noticeOnly || current.signal?.aborted));
      };
      ctx.effect(() => ctx.tools.register(paperSearchTool({
        fetchImpl: config.fetchImpl,
        authorize: ({ agent } = {}) => {
          if (!agent?.session?.id || !mainSession({ agent }) || backgroundTurn(agent) || !open().getSettings().researchWeb) return;
          return AbortSignal.any([runner.paperQueries.signal, stop.signal]);
        },
      }), { when: mainSession }), 'learning: paper search tool');
      registerLibraryTool(masteryTool(open));
      registerLibraryTool(visualizeTool(open));
      // M5: deep research, offered in every main session (not to subagents). A turn opened by a
      // background job's notice alone may not start or resume research (research-tool.mjs).
      ctx.effect(() => ctx.tools.register(researchTool(open, runner, { backgroundTurn }), { when: mainSession }), 'learning: research tool');
    }

    // Track which turns can switch modes. Only add the usual learning note at the start
    // of a turn with new messages: a retry already has it. Learning trouble never fails the turn.
    const toldPaused = new Set();
    ctx.on('agent/pre-step', async ({ agent, messages, step, signal, turn }, next) => {
      const decision = await next();
      const admitted = decision.kind !== 'reject' && !signal?.aborted;
      // Require both a genuine incoming learner message and its admission by the loop.
      const admittedClaims = admitted ? (messages ?? []).filter((message) => decision.messages?.includes(message)) : [];
      proposals.observe({ agent, step, signal, turn }, step === 1 ? admittedClaims : (messages ?? []),
        admitted && (step !== 1 || admittedClaims.length === (messages?.length ?? 0)));
      if (agent?.session) {
        const previous = learnerTurns.get(agent.session);
        if (step === 1 || !admitted || (messages?.length ?? 0) > 0 || (previous && previous.turn !== turn)) {
          learnerTurns.delete(agent.session);
        }
        const owner = modeOwner(agent);
        if (admittedClaims.length && learnerCanSwitch(owner, admittedClaims)) {
          learnerTurns.set(agent.session, { owner, agent, turn, signal, memoryAllowed: admittedMemoryQuery(team, owner, admittedClaims) !== null });
        }
      }
      const session = agent?.session;
      const sessionId = session?.id;
      const isChatSession = typeof sessionId === 'string' && Boolean(sessionId) && !companion.isHeartbeatEngineSession(agent);
      if (isChatSession) {
        let research = researchTurns.get(session);
        if (step === 1 || research?.agent !== agent || research?.turn !== turn || research?.signal !== signal) {
          research = { agent, turn, signal, noticeOnly: false };
          researchTurns.set(session, research);
        }
        // Library access is user-directed, not implied by leaving a learning mode on.
        // In-flight continuation may reuse the last admitted learner input only until
        // another input (including a notice, schedule, or dropped claim) takes over.
        if (!admitted || messages?.length) {
          const owner = learningOwner(team, sessionId);
          research.learnerOwner = admittedMemoryQuery(team, owner, admittedClaims) !== null ? owner : undefined;
        }
        if (admittedClaims.length) {
          const owner = learningOwner(team, sessionId);
          const directLearner = ['session', 'bot'].includes(owner.kind) && admittedClaims.some((m) =>
            m?.role === 'user' && m.source?.kind === 'user' && !isBotContext(m.source));
          const roomLearner = owner.kind === 'room' && modeOwner(agent)?.kind === 'room'
            && roomLearnerTurn(team.room(owner.id), admittedClaims);
          if (directLearner || roomLearner) research.noticeOnly = false;
          else if (admittedClaims.some((m) => m?.role === 'user' && m.source?.kind === 'tool-jobs')) research.noticeOnly = true;
        }
      }
      if (decision.kind === 'reject' || signal?.aborted || step !== 1 || !decision.messages?.length || !isChatSession) return decision;
      const notes = [];
      try {
        // Only the learner's own turns (dsbot.mjs learningTurn): not a reminder, a Bot's errand,
        // a kickoff or a profile update.
        const owner = learningOwner(team, sessionId);
        if (learningTurn(owner.kind, decision.messages)) {
          const library = open();
          const memoryQuery = admittedMemoryQuery(team, owner, admittedClaims);
          const grant = memoryGrant(library, sessionId, owner, memoryQuery);
          const note = turnNote(library, sessionId, decision.messages, { skillDir: config.skillDir, team, memoryQuery });
          if (note) {
            admitLearningNote(signal, note, grant);
            notes.push(note);
          }
        }
      } catch (error) {
        ctx.logger?.warn?.(`learning: no note for this turn: ${error?.message ?? error}`);
      }
      if (agent?.session?.header?.origin !== 'subagent') {
        try {
          const note = pausedResearchNote(open(), sessionId, { running: runner.running, told: toldPaused, keyOf: runner.keyOf });
          if (note) notes.push(note);
        } catch (error) {
          ctx.logger?.warn?.(`learning: no research note for this turn: ${error?.message ?? error}`);
        }
      }
      return notes.length ? { ...decision, messages: [...decision.messages, ...notes] } : decision;
    });

    ctx.effect(() => () => {
      stop.abort();
      companion.dispose();
      void runner.dispose();
      store?.close();
      store = undefined;
    }, 'learning: library');
  }
}
