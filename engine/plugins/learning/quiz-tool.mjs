// The model's way into the question bank (M4): one tool, `learning_quiz`, offered only in
// sessions the app started in a learning mode (index.mjs `when`). The quiz skill
// (engine/skills/learning-quiz) tells the model to save each question before asking it and
// to grade each answer with it, so questions are kept, graded in Node, and answers the
// learner gets wrong land in the mistake book the app shows.
import { defineTool } from '@deepseek-ai/dsh-tools';
import { DAY_MS, KINDS, MASTERY, QUIZ_LIMITS, REVIEW_DAYS, SM2_RATINGS, letter } from './quiz.mjs';
import { plain } from './wire.mjs';
import { LearningError } from './store.mjs';

export const TOOL = 'learning_quiz';

const DESCRIPTION = 'DeepTutor question bank & SM-2 spaced repetition engine. '
  + 'Supports 5 question kinds: choice (single), multi (multiple select), boolean (true/false), blank (fill-in-the-blank, `|` separates acceptable answers), and short (free response). '
  + 'Before generating a quiz set, call `explore` to inspect prior questions (avoid duplicates), weak mistakes, and KB topics. '
  + '`save` each question before asking it; `grade` the learner\'s answer; `rate` records SM-2 recall difficulty (again/hard/good/easy); '
  + '`list` shows saved questions (`mistakes: true` or `due: true`). Wrong answers enter the mistake book '
  + `(default review ${REVIEW_DAYS.join(', ')} days, ${MASTERY} right in a row to graduate, or adaptive SM-2 intervals up to 365 days). `
  + 'Never reveal the saved answer before the learner answers.';

// Keep opaque practice receipts and recent call identities only for this open library.
// A cache miss is not authority to write: ask to see the current item again.
export function quizTool(open, { keyOf = id => id, allowed = () => true, turnOf = () => null, canWrite = () => false } = {}) {
  const libraries = new WeakMap();
  const remember = (map, key, value) => {
    map.delete(key);
    map.set(key, value);
    if (map.size > 512) map.delete(map.keys().next().value);
  };
  return defineTool({
    name: TOOL,
    description: DESCRIPTION,
    parameters: {
      action: { type: 'string', enum: ['save', 'grade', 'list', 'explore', 'rate'], description: 'save, grade, list, explore prior bank/mistakes, or rate SM-2 recall', required: true },
      questions: {
        type: 'array',
        description: `save: 1 to ${QUIZ_LIMITS.batch} questions`,
        items: {
          type: 'object',
          additionalProperties: false,
          properties: {
            kind: { type: 'string', enum: KINDS, description: 'choice | multi | boolean | blank | short', required: true },
            prompt: { type: 'string', description: 'the question as the learner sees it, without option letters', required: true },
            options: { type: 'array', items: { type: 'string' }, description: 'choice/multi: 2 to 6 options, without letters' },
            answer: { type: 'string', description: 'choice: A–F; multi: e.g. A,C; boolean: true/false; blank: reference (| for synonyms); short: reference answer', required: true },
            explanation: { type: 'string', description: 'step-by-step explanation shown after grading' },
            topic: { type: 'string', description: 'short topic name' },
            difficulty: { type: 'string', enum: ['easy', 'medium', 'hard'], description: 'optional difficulty calibration' },
            knowledgePoint: { type: 'string', description: 'optional specific concept/knowledge point tested' },
            sourceRef: { type: 'string', description: 'optional source citation or mimic reference' },
          },
        },
      },
      questionId: { type: 'number', description: 'grade/rate: the id save or list returned. list: inspect one current question after a conflict; ask it again before grading' },
      answer: { type: 'string', description: 'grade: the learner\'s answer, as given' },
      judged: { type: 'string', enum: ['correct', 'partial', 'incorrect'], description: 'grade, short/blank answers: semantic verdict' },
      rating: { type: 'string', enum: SM2_RATINGS, description: 'rate: SM-2 recall rating (again | hard | good | easy)' },
      topic: { type: 'string', description: 'list/explore: optional topic filter' },
      mistakes: { type: 'boolean', description: 'list: only questions in the mistake book' },
      due: { type: 'boolean', description: 'list: only mistake-book questions up for review today' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => [{ type: 'text', text: render(args.action, value) }],
    },
    // Every result as lossless JSON (wire.mjs): one undefined field fails the whole call.
    execute: async (args, exec) => plain(run(args, exec)),
  });

  function run(args, exec) {
    const store = open();
    const sessionId = exec?.agent?.session?.id;
    const writing = ['save', 'grade', 'rate'].includes(args.action);
    if (writing && args.action !== 'save' && !Number.isInteger(args.questionId)) {
      throw new Error(`${TOOL}: ${args.action} needs questionId`);
    }
    exec?.signal?.throwIfAborted();
    const owner = typeof sessionId === 'string' && sessionId && allowed(exec) ? keyOf(sessionId) : null;
    if (!owner && (writing || exec?.agent)) throw new LearningError('conflict', 'quiz requires an active learning session');
    const writable = owner && canWrite(exec);
    if (writing && !writable) throw new LearningError('conflict', 'quiz writes require current learner input');
    if (!libraries.has(store)) libraries.set(store, { targets: new Map(), calls: new Map(), rated: new WeakMap() });
    const { targets, calls, rated } = libraries.get(store);
    // Production passes the admitted learner input as the write grant. Retries
    // may carry fresh provider call IDs while that input is still the same.
    const claim = args.action === 'rate' && typeof writable === 'object' ? writable : null;
    if (claim && rated.get(claim)?.has(args.questionId)) {
      throw new LearningError('conflict', 'this question was already rated for this learner input');
    }
    const key = id => JSON.stringify([owner, id]);
    const call = writing && exec?.callId && JSON.stringify([
      sessionId, turnOf(exec.agent), exec.rootCallId, exec.callId, args.action, args.questionId,
    ]);
    if (call && calls.has(call)) throw new LearningError('conflict', 'quiz call already recorded; do not resubmit');
    const rememberCall = () => { if (call) remember(calls, call, true); };
    const present = read => {
      if (!writable) return read(); // A reminder may read but cannot bind a new write target.
      const items = store.withNoteEdits(edits => read().map(row => ({
        row, target: edits.quizTarget(row.id),
      })), { readOnly: !writing });
      for (const { row, target } of items) {
        // A general listing must not silently refresh a different pending question.
        if (writing || args.questionId === row.id || !targets.has(key(row.id))) remember(targets, key(row.id), target);
      }
      return items.map(item => item.row);
    };
    if (args.action === 'explore') {
      return {
        topics: store.quizTopics(),
        dueMistakes: store.listQuestions({ due: true, topic: args.topic, limit: 10 }).map((q) => ({ id: q.id, topic: q.topic, prompt: q.prompt })),
        recentPrompts: store.listQuestions({ topic: args.topic, limit: 15 }).map((q) => ({ id: q.id, kind: q.kind, topic: q.topic, prompt: q.prompt.slice(0, 120) })),
        kbDocuments: store.listDocuments().slice(0, 15).map((d) => ({ id: d.id, title: d.title })),
      };
    }
    if (args.action === 'save') {
      const saved = present(() => store.saveQuestions({ questions: args.questions ?? [], sessionId }));
      rememberCall();
      return { saved: saved.map((q) => ({ id: q.id, kind: q.kind, options: q.options.length })) };
    }
    if (args.action === 'grade' || args.action === 'rate') {
      const id = args.questionId;
      const writeTarget = targets.get(key(id));
      if (!writeTarget) throw new LearningError('conflict', 'list this questionId and ask the current question before submitting');
      if (args.action === 'grade' && (typeof args.answer !== 'string' || !args.answer.trim())) throw new Error(`${TOOL}: grade needs the learner's answer`);
      const { writeTarget: next, ...result } = args.action === 'rate'
        ? store.rateQuestion({ id, rating: args.rating, writeTarget })
        : store.answerQuestion({ id, answer: args.answer, judged: args.judged, writeTarget });
      remember(targets, key(id), next);
      if (claim) {
        if (!rated.has(claim)) rated.set(claim, new Set());
        rated.get(claim).add(id);
      }
      rememberCall();
      return result;
    }
    if (args.questionId !== undefined && (args.topic || args.mistakes || args.due)) {
      throw new LearningError('invalid', 'list a single question without other filters');
    }
    const questions = present(() => args.questionId !== undefined
      ? [store.getQuestion({ id: args.questionId, withAnswer: false })]
      : store.listQuestions({ topic: args.topic, mistakes: args.mistakes === true, due: args.due === true, limit: 20 }));
    return { questions: questions.map((q) => ({ id: q.id, kind: q.kind, prompt: q.prompt, options: q.options, topic: q.topic, inMistakes: q.inMistakes })) };
  }
}

function render(action, value) {
  // "in 3 days": the model has no use for a timestamp.
  const days = (dueAt) => {
    const n = Math.max(0, Math.round((dueAt - Date.now()) / DAY_MS));
    return n === 0 ? 'today' : n === 1 ? 'tomorrow' : `in ${n} days`;
  };
  if (action === 'explore') {
    const parts = [];
    if (value.topics.length) parts.push('Topics: ' + value.topics.map((t) => `${t.topic || '(none)'}(${t.questions}q/${t.mistakes}m)`).join(', '));
    if (value.dueMistakes.length) parts.push('Due mistakes:\n' + value.dueMistakes.map((q) => `- #${q.id} [${q.topic}] ${q.prompt}`).join('\n'));
    if (value.recentPrompts.length) parts.push('Recent prompts (avoid repeating):\n' + value.recentPrompts.map((q) => `- #${q.id} (${q.kind}) ${q.prompt}`).join('\n'));
    if (value.kbDocuments.length) parts.push('KB docs: ' + value.kbDocuments.map((d) => `#${d.id}《${d.title}》`).join(', '));
    return parts.join('\n\n') || 'Question bank is empty.';
  }
  if (action === 'rate') {
    return `#${value.questionId} rated ${value.rating}: next review ${days(value.dueAt)} (interval ${value.intervalDays}d, ease ${value.ease}).`;
  }
  if (action === 'save') return `Saved: ${value.saved.map((q) => `#${q.id} (${q.kind})`).join(', ')}. Ask the learner now; do not reveal the answer.`;
  if (action === 'grade') {
    const book = value.mistakeBook === 'added' ? `It is now in the mistake book, up for review ${days(value.dueAt)}.`
      : value.mistakeBook === 'removed' ? `It left the mistake book (${value.mastery} right in a row).`
        : value.early ? `Still in the mistake book: answered before its review day, so this does not count (review ${days(value.dueAt)}).`
          : value.mistakeBook === 'in' ? `Still in the mistake book (${value.streak}/${value.mastery} right in a row), next review ${days(value.dueAt)}.` : '';
    const chosen = value.chosen ? ` (chose ${value.chosen})` : '';
    return `#${value.questionId}: ${value.verdict}${chosen}, score ${value.score}, graded by ${value.gradedBy}. `
      + `Correct answer: ${value.correctAnswer}.${value.explanation ? ` Explanation: ${value.explanation}` : ''} ${book}`.trim();
  }
  if (!value.questions.length) return 'No questions saved yet.';
  return value.questions.map((q) => `#${q.id} [${q.topic || '—'}] (${q.kind}) ${q.prompt}`
    + (q.options.length ? `\n${q.options.map((o, i) => `  ${letter(i)}. ${o}`).join('\n')}` : '')).join('\n');
}
