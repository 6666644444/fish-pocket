// The model's way into the question bank (M4): one tool, `learning_quiz`, offered only in
// sessions the app started in a learning mode (index.mjs `when`). The quiz skill
// (engine/skills/learning-quiz) tells the model to save each question before asking it and
// to grade each answer with it, so questions are kept, graded in Node, and answers the
// learner gets wrong land in the mistake book the app shows.
import { defineTool } from '@deepseek-ai/dsh-tools';
import { DAY_MS, KINDS, MASTERY, QUIZ_LIMITS, REVIEW_DAYS, SM2_RATINGS, letter } from './quiz.mjs';
import { plain } from './wire.mjs';

export const TOOL = 'learning_quiz';

const DESCRIPTION = 'DeepTutor question bank & SM-2 spaced repetition engine. '
  + 'Supports 5 question kinds: choice (single), multi (multiple select), boolean (true/false), blank (fill-in-the-blank, `|` separates acceptable answers), and short (free response). '
  + 'Before generating a quiz set, call `explore` to inspect prior questions (avoid duplicates), weak mistakes, and KB topics. '
  + '`save` each question before asking it; `grade` the learner\'s answer; `rate` records SM-2 recall difficulty (again/hard/good/easy); '
  + '`list` shows saved questions (`mistakes: true` or `due: true`). Wrong answers enter the mistake book '
  + `(default review ${REVIEW_DAYS.join(', ')} days, ${MASTERY} right in a row to graduate, or adaptive SM-2 intervals up to 365 days). `
  + 'Never reveal the saved answer before the learner answers.';

export function quizTool(open) {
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
      questionId: { type: 'number', description: 'grade/rate: the id `save` returned' },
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
    execute: async (args, exec) => plain(await run(args, exec)),
  });

  async function run(args, exec) {
    const store = open();
    if (args.action === 'explore') {
      return {
        topics: store.quizTopics(),
        dueMistakes: store.listQuestions({ due: true, topic: args.topic, limit: 10 }).map((q) => ({ id: q.id, topic: q.topic, prompt: q.prompt })),
        recentPrompts: store.listQuestions({ topic: args.topic, limit: 15 }).map((q) => ({ id: q.id, kind: q.kind, topic: q.topic, prompt: q.prompt.slice(0, 120) })),
        kbDocuments: store.listDocuments().slice(0, 15).map((d) => ({ id: d.id, title: d.title })),
      };
    }
    if (args.action === 'rate') {
      if (!Number.isInteger(args.questionId)) throw new Error(`${TOOL}: rate needs questionId`);
      return store.rateQuestion({ id: args.questionId, rating: args.rating });
    }
    if (args.action === 'save') {
      const sessionId = exec?.agent?.session?.id;
      const saved = store.saveQuestions({ questions: args.questions ?? [], sessionId: typeof sessionId === 'string' ? sessionId : undefined });
      return { saved: saved.map((q) => ({ id: q.id, kind: q.kind, options: q.options.length })) };
    }
    if (args.action === 'grade') {
      if (!Number.isInteger(args.questionId)) throw new Error(`${TOOL}: grade needs the questionId that save returned`);
      if (typeof args.answer !== 'string' || !args.answer.trim()) throw new Error(`${TOOL}: grade needs the learner's answer`);
      return store.answerQuestion({ id: args.questionId, answer: args.answer, judged: args.judged });
    }
    const questions = store.listQuestions({ topic: args.topic, mistakes: args.mistakes === true, due: args.due === true, limit: 20 });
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
