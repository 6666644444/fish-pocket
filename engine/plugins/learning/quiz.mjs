// The question bank (M4): questions the model writes in a quiz session, saved through the
// `learning_quiz` tool (index.mjs), graded here, with a mistake book that a question leaves
// after it is answered right `MASTERY` times in a row.
//
// Pure logic, no I/O: validation, grading and the mistake-book rule. The tables are in
// store.mjs (schema 5; review dates schema 9).

export const KINDS = ['choice', 'multi', 'boolean', 'blank', 'short'];

export const SM2_RATINGS = ['again', 'hard', 'good', 'easy'];

/**
 * Upstream HKUDS/DeepTutor SM-2 spaced repetition scheduler
 * (`deeptutor/services/practice/scheduler.py`).
 * Adaptive ease factor [1.3, 3.0], max interval 365 days, tracks lapses & reviewCount.
 */
export function scheduleSM2(state = {}, rating, now = Date.now()) {
  if (!SM2_RATINGS.includes(rating)) throw new QuizError(`rating must be one of ${SM2_RATINGS.join(', ')}`);
  let interval = Number(state?.intervalDays ?? state?.interval_days ?? 1);
  if (!Number.isFinite(interval) || interval <= 0) interval = 1;
  let ease = Number(state?.ease ?? 2.5);
  if (!Number.isFinite(ease)) ease = 2.5;
  let streak = Number(state?.streak ?? 0);
  if (!Number.isFinite(streak) || streak < 0) streak = 0;
  let lapses = Number(state?.lapses ?? 0);
  if (!Number.isFinite(lapses) || lapses < 0) lapses = 0;
  const reviewCount = Number(state?.reviewCount ?? state?.review_count ?? 0);

  if (rating === 'again') {
    interval = 10 / 1440;
    streak = 0;
    lapses += 1;
    ease = Math.max(1.3, Number((ease - 0.2).toFixed(4)));
  } else if (rating === 'hard') {
    interval = Math.max(1.0, interval * 1.2);
    ease = Math.max(1.3, Number((ease - 0.15).toFixed(4)));
    streak = 0;
  } else {
    interval = interval <= 1 || !reviewCount ? 3.0 : interval * ease;
    if (rating === 'easy') {
      interval *= 1.3;
      ease = Math.min(3.0, Number((ease + 0.15).toFixed(4)));
    }
    streak += 1;
  }
  interval = Math.min(365.0, Math.round(interval * 1000) / 1000);
  return {
    intervalDays: interval,
    ease: Number(ease.toFixed(4)),
    streak,
    lapses,
    dueAt: Math.round(now + interval * DAY_MS),
    lastReviewAt: now,
    reviewCount: reviewCount + 1,
    rating,
  };
}

/**
 * Days from a mistake-book answer to the question's next review, by the run of correct
 * answers it has (D53): a wrong answer comes back the next day, then after 3 and 7 days.
 * Spacing the reviews out is what tells remembering from having just seen the answer.
 */
export const REVIEW_DAYS = [1, 3, 7];

/** Correct answers in a row, each on or after its review day, that take a question out of the mistake book (D21, D53). */
export const MASTERY = REVIEW_DAYS.length;

export const DAY_MS = 86_400_000;

/** Start of the local day `ms` falls in, `tzOffset` minutes east of UTC (UTC+8 → 480). */
export function dayStart(ms, tzOffset = 0) {
  const shift = tzOffset * 60_000;
  return Math.floor((ms + shift) / DAY_MS) * DAY_MS - shift;
}

/**
 * Short answers: the share of the reference's key terms the answer must contain to count as
 * correct, and below which it is incorrect; in between it is `partial` (D20).
 */
export const SHORT_GRADING = { correct: 0.7, partial: 0.3 };

export const QUIZ_LIMITS = { prompt: 2_000, option: 500, options: 6, answer: 2_000, explanation: 4_000, topic: 100, batch: 20 };

const codepoints = (text) => [...text].length;

export class QuizError extends Error {
  constructor(message) {
    super(message);
    this.kind = 'invalid';
  }
}

function str(value, field, max, { required = true } = {}) {
  if (value === undefined || value === null || value === '') {
    if (required) throw new QuizError(`${field} is empty`);
    return '';
  }
  if (typeof value !== 'string') throw new QuizError(`${field} must be a string`);
  const trimmed = value.trim();
  if (required && !trimmed) throw new QuizError(`${field} is empty`);
  if (codepoints(trimmed) > max) throw new QuizError(`${field} is longer than ${max} characters`);
  return trimmed;
}

/** Letter of option `index` (0 → A). */
export const letter = (index) => String.fromCharCode(65 + index);

/**
 * A question as stored. choice: 2–6 distinct options and `answer` the correct option's
 * letter (A…) or its 0-based index. short: `answer` is the reference answer.
 * @returns {{kind:string, prompt:string, options:string[], answer:string, explanation:string, topic:string}}
 */
export function normalizeQuestion(input) {
  if (!input || typeof input !== 'object') throw new QuizError('a question must be an object');
  const kind = input.kind;
  if (!KINDS.includes(kind)) throw new QuizError(`kind must be one of ${KINDS.join(', ')}`);
  const prompt = str(input.prompt, 'prompt', QUIZ_LIMITS.prompt);
  const explanation = str(input.explanation, 'explanation', QUIZ_LIMITS.explanation, { required: false });
  const topic = str(input.topic, 'topic', QUIZ_LIMITS.topic, { required: false });
  const difficulty = ['easy', 'medium', 'hard'].includes(input.difficulty) ? input.difficulty : 'medium';
  const knowledgePoint = str(input.knowledgePoint, 'knowledgePoint', QUIZ_LIMITS.topic, { required: false });
  const sourceRef = str(input.sourceRef, 'sourceRef', 300, { required: false });
  if (kind === 'choice' || kind === 'multi') {
    if (!Array.isArray(input.options) || input.options.length < 2 || input.options.length > QUIZ_LIMITS.options) {
      throw new QuizError(`a ${kind} question needs 2 to ${QUIZ_LIMITS.options} options`);
    }
    const options = input.options.map((option, i) => {
      const label = `options[${i}]`;
      // Strip a label, not an answer: code such as "a.b" is an option in its own right.
      const body = str(option, label, QUIZ_LIMITS.option)
        .replace(/^[A-Fa-fＡ-Ｆａ-ｆ](?:[)）、．]|[:：](?![\\/])|\.(?=\s|$|\p{Script=Han}))\s*/u, '');
      if (!body) throw new QuizError(`${label} is empty`);
      return body;
    });
    if (new Set(options.map((o) => o.toLowerCase())).size !== options.length) throw new QuizError('options must be different from each other');
    if (kind === 'choice') {
      const index = choiceIndex(input.answer, options.length);
      if (index === null) throw new QuizError(`answer must be the correct option's letter (A–${letter(options.length - 1)})`);
      return { kind, prompt, options, answer: letter(index), explanation, topic, difficulty, knowledgePoint, sourceRef };
    }
    const letters = multiChoiceLetters(input.answer, options.length);
    if (!letters.length) throw new QuizError(`multi answer must list option letters (A–${letter(options.length - 1)})`);
    return { kind, prompt, options, answer: letters.join(','), explanation, topic, difficulty, knowledgePoint, sourceRef };
  }
  if (kind === 'boolean') {
    const parsed = parseBooleanAnswer(input.answer);
    if (parsed === null) throw new QuizError('boolean answer must be true/false or 对/错');
    return { kind, prompt, options: ['正确', '错误'], answer: parsed ? 'true' : 'false', explanation, topic, difficulty, knowledgePoint, sourceRef };
  }
  if (input.options !== undefined && (!Array.isArray(input.options) || input.options.length)) {
    throw new QuizError(`a ${kind}-answer question has no options`);
  }
  const answer = str(input.answer, 'answer', QUIZ_LIMITS.answer);
  if (kind === 'blank' && !answer.split('|').some(value => value.trim())) throw new QuizError('answer is empty');
  return { kind, prompt, options: [], answer, explanation, topic, difficulty, knowledgePoint, sourceRef };
}

/** Parse one or more option letters (e.g. "AC", "A, C", ["A","C"]) into sorted unique letters. */
export function multiChoiceLetters(value, count) {
  const raw = (Array.isArray(value) ? value.join(' ') : String(value ?? '')).normalize('NFKC').trim().toUpperCase();
  const compact = raw.replace(/^(?:选项|我?选择?|(?:正确)?答案)(?:\s*[为是])?[\s:]*/u, '')
    .replace(/\bAND\b|[\s,、。.;/|+()【】[\]和及与]/gu, '');
  // Reject the entire selection instead of silently dropping unknown or out-of-range options.
  if (!/^[A-F]+$/.test(compact) || [...compact].some(ch => ch.charCodeAt(0) - 65 >= count)) return [];
  return [...new Set(compact)].sort();
}

/** Normalize boolean truth values ("true"/"T"/"对"/"正确" vs "false"/"F"/"错"/"错误"). */
export function parseBooleanAnswer(value) {
  if (typeof value === 'boolean') return value;
  const s = String(value ?? '').trim().toLowerCase();
  if (['true', 't', 'yes', 'y', '1', '对', '正确', '√', '是', 'a'].includes(s)) return true;
  if (['false', 'f', 'no', 'n', '0', '错', '错误', '×', '否', 'b'].includes(s)) return false;
  return null;
}

/** "B", "b", "B.", "(B)", " 选 B ", 1 → index; null when it names no option. */
export function choiceIndex(value, count) {
  if (Number.isInteger(value)) return value >= 0 && value < count ? value : null;
  if (typeof value !== 'string') return null;
  const raw = value.normalize('NFKC').trim().toUpperCase()
    .replace(/^(?:选项|我?选择?|(?:正确)?答案|ANSWER|OPTION)(?:\s*[为是])?[\s:]*/u, '')
    .replace(/[.。、!]$/u, '').trim();
  // Only accept a single unambiguous selection. Searching for a letter in a
  // sentence also matches a rejected option ("不是 B") or part of "B + Z".
  const token = raw.match(/^(?:([A-F])|\(\s*([A-F])\s*\)|\[\s*([A-F])\s*\]|【\s*([A-F])\s*】)$/u);
  if (!token) return null;
  const index = (token[1] ?? token[2] ?? token[3] ?? token[4]).charCodeAt(0) - 65;
  return index < count ? index : null;
}

const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;
const STOP = new Set(['the', 'a', 'an', 'of', 'to', 'is', 'are', 'and', 'or', 'in', 'on', 'it', 'that', 'this', 'be', 'by', 'for', 'as', 'with']);

/** Normalised text for exact comparison: NFKC, lower case, no spaces or punctuation. */
export function normalizeAnswer(text) {
  return text.normalize('NFKC').toLowerCase().replace(/[\s\p{P}\p{S}]+/gu, '');
}

// Mark powers and subscripts before NFKC flattens them into ordinary digits.
function mathNotation(input) {
  return input.trim().replace(/[⁰¹²³⁴⁵⁶⁷⁸⁹⁻⁺]+/gu, power => '^' + power)
    .replace(/[₀₁₂₃₄₅₆₇₈₉₊₋]+/gu, subscript => '_' + subscript)
    .normalize('NFKC').replace(/−/g, '-').replace(/[÷⁄]/g, '/').replace(/×/g, '*');
}

// Word matching discards minus signs, separators and operators. For a terse numeric
// reference compare its notation instead; semantic equivalence is left to judged answers.
// Never round long integers or decimal strings through a JS Number.
function mathKey(input) {
  const value = mathNotation(input).replace(/[。]$/u, '');
  // Keep compact quantities out of prose matching. Units are case-sensitive (mA vs MA).
  const decimal = value.match(/^([+-]?)(\d*)(?:\.(\d*))?\s*([\p{L}°%]+(?:\^[+-]?\d+)?(?:\s*[*·/]\s*[\p{L}°%]+(?:\^[+-]?\d+)?)*)?$/u);
  if (!decimal || !(decimal[2] || decimal[3])) {
    // Symbols can be the entire answer. Do not compare x+y, C++ or an ion
    // by the letters left after stripping punctuation and operators.
    const expression = /\s/u.test(value) ? value.replace(/(?<=[a-z]{2})-(?=[a-z]{2})/giu, ' ') : value;
    if (/[\p{Sm}#%*/^_−\-]|\p{L}\([^()]*\)/u.test(expression)) return value.replace(/\s+/gu, '');
    if (!/\d/u.test(value) || /[A-Za-z]{2}|\d\s+\d/u.test(value) || !/^[\dA-Za-zπ().,\s]+$/u.test(value)) return;
    return value.replace(/\s+/gu, '');
  }
  const integer = decimal[2].replace(/^0+/u, '') || '0';
  const fraction = (decimal[3] ?? '').replace(/0+$/u, '');
  const minus = decimal[1] === '-' && (integer !== '0' || fraction) ? '-' : '';
  return minus + integer + (fraction ? '.' + fraction : '') + (decimal[4] ?? '').replace(/\s+/gu, '');
}

// Keep keywords useful around an inline formula. Only relax the surrounding
// prose; the notation itself must agree, including variable case and signs.
function inlineExpressions(input) {
  const parts = [];
  const rest = mathNotation(input)
    .replace(/[\p{Script=Latin}\p{Script=Greek}\d]{1,32}(?:\s*[=<>≤≥≠+*/^_-]\s*[\p{Script=Latin}\p{Script=Greek}\d]{1,32})+/gu, expression => {
      parts.push(expression.replace(/\s/gu, ''));
      return ' ';
    });
  if (!parts.length || !/\p{L}{2}/u.test(rest) || /[\p{Sm}#%*/^_−\-]/u.test(rest)) return;
  return parts.join(' ');
}

// Decimal punctuation is lost in normalizeAnswer. A changed number in an
// otherwise matching sentence should not earn a full mark from term overlap.
function numbersIn(input) {
  return (input.normalize('NFKC').match(/\d+(?:\.\d+)?/gu) ?? []).map(mathKey).join(' ');
}

/** Key terms: Latin words and numbers (no stop words); for CJK, every pair of neighbours. */
export function keyTerms(text) {
  const terms = new Set();
  for (const run of text.normalize('NFKC').toLowerCase().match(/[\p{L}\p{N}.]+/gu) ?? []) {
    const chars = [...run];
    let latin = '';
    const flush = () => {
      const word = latin.replace(/^\.+|\.+$/g, '');
      if (word && !STOP.has(word) && (word.length >= 2 || /\d/.test(word))) terms.add(word);
      latin = '';
    };
    for (let i = 0; i < chars.length; i += 1) {
      if (CJK.test(chars[i])) {
        flush();
        if (i + 1 < chars.length && CJK.test(chars[i + 1])) terms.add(chars[i] + chars[i + 1]);
        else if (!(i > 0 && CJK.test(chars[i - 1]))) terms.add(chars[i]);
      } else {
        latin += chars[i];
      }
    }
    flush();
  }
  return terms;
}

/**
 * Grade one answer. choice: right or wrong by the option chosen. short: an answer that
 * matches the reference once normalised is correct; otherwise the share of the reference's
 * key terms it contains decides correct / partial / incorrect (SHORT_GRADING). The model
 * may pass its own verdict for a short answer (`judged`), which then decides: it reads
 * meaning, which term overlap cannot.
 * @returns {{ verdict:'correct'|'partial'|'incorrect', score:number, gradedBy:'rule'|'model', chosen?:string }}
 */
export function grade(question, answer, { judged } = {}) {
  if (typeof answer !== 'string' && !Number.isInteger(answer)) throw new QuizError('answer must be a string');
  if (question.kind === 'choice') {
    const index = choiceIndex(answer, question.options.length);
    if (index === null) throw new QuizError(`answer with one option letter, A–${letter(question.options.length - 1)}`);
    const correct = letter(index) === question.answer;
    return { verdict: correct ? 'correct' : 'incorrect', score: correct ? 1 : 0, gradedBy: 'rule', chosen: letter(index) };
  }
  if (question.kind === 'multi') {
    const picked = multiChoiceLetters(answer, question.options.length);
    if (!picked.length) throw new QuizError(`answer with option letters, A–${letter(question.options.length - 1)}`);
    const expected = new Set(multiChoiceLetters(question.answer, question.options.length));
    const chosen = picked.join(',');
    const hasWrong = picked.some((ch) => !expected.has(ch));
    if (!hasWrong && picked.length === expected.size) return { verdict: 'correct', score: 1, gradedBy: 'rule', chosen };
    if (!hasWrong && picked.length > 0) {
      return { verdict: 'partial', score: Number((picked.length / Math.max(1, expected.size)).toFixed(3)), gradedBy: 'rule', chosen };
    }
    return { verdict: 'incorrect', score: 0, gradedBy: 'rule', chosen };
  }
  if (question.kind === 'boolean') {
    const parsed = parseBooleanAnswer(answer);
    if (parsed === null) throw new QuizError('answer with true/false or 对/错');
    const expected = parseBooleanAnswer(question.answer);
    const chosen = parsed ? 'true' : 'false';
    const correct = parsed === expected;
    return { verdict: correct ? 'correct' : 'incorrect', score: correct ? 1 : 0, gradedBy: 'rule', chosen };
  }
  const text = String(answer).trim();
  if (!text) throw new QuizError('answer is empty');
  if (judged !== undefined) {
    if (!['correct', 'partial', 'incorrect'].includes(judged)) throw new QuizError('judged must be correct, partial or incorrect');
    return { verdict: judged, score: judged === 'correct' ? 1 : judged === 'partial' ? 0.5 : 0, gradedBy: 'model' };
  }
  const accepted = question.kind === 'blank' ? String(question.answer).split('|').map(s => s.trim()).filter(Boolean) : [question.answer];
  const keys = accepted.map(mathKey);
  const notation = mathKey(text);
  const normalized = normalizeAnswer(text);
  // A blank has explicit alternatives. Never join them or award full marks
  // just because one of their substrings occurs in an unrelated sentence.
  const exact = accepted.some((ref, i) => {
    if (keys[i] !== undefined || notation !== undefined) return keys[i] === notation;
    return normalized ? normalizeAnswer(ref) === normalized && numbersIn(ref) === numbersIn(text) : ref === text;
  });
  if (exact) return { verdict: 'correct', score: 1, gradedBy: 'rule' };
  if (question.kind === 'blank') return { verdict: 'incorrect', score: 0, gradedBy: 'rule' };
  if (keys[0] !== undefined || notation !== undefined) {
    const expressions = inlineExpressions(question.answer);
    if (!expressions || expressions !== inlineExpressions(text)) return { verdict: 'incorrect', score: 0, gradedBy: 'rule' };
  }
  const reference = keyTerms(question.answer);
  if (!reference.size) return { verdict: 'incorrect', score: 0, gradedBy: 'rule' };
  const given = keyTerms(text);
  let hit = 0;
  for (const term of reference) if (given.has(term)) hit += 1;
  let score = Number((hit / reference.size).toFixed(3));
  // Keyword overlap is not semantic equivalence. A changed negation needs
  // review, even when all other terms match. Explicit judgements win above.
  const negations = s => s.normalize('NFKC').match(/不|没|无|未|非|否|\b(?:no|not|never|without)\b|n['’]t\b/giu)?.length ?? 0;
  if (score >= SHORT_GRADING.correct) {
    const numbers = numbersIn(question.answer);
    if (negations(question.answer) !== negations(text) || (numbers && numbers !== numbersIn(text))) score = 0.5;
  }
  const verdict = score >= SHORT_GRADING.correct ? 'correct' : score >= SHORT_GRADING.partial ? 'partial' : 'incorrect';
  return { verdict, score, gradedBy: 'rule' };
}

/**
 * The mistake book after one graded answer (D53). Anything short of correct puts the question
 * in (again) with its streak reset, due the next local day. A correct answer to a question in
 * the book on or after its review day adds one to the streak and sets the next review
 * (`REVIEW_DAYS`); `mastery` in a row take it out. A correct answer before the review day
 * counts for nothing (`early`): the answer was still fresh. `counts: true` (the learner
 * overruling a grade) takes a correct answer as on time. A correct answer to a question not
 * in the book changes nothing.
 * @param {{ streak:number, dueAt?:number|null } | null} entry - the question's mistake-book row, or null.
 * @param {{ now?:number, tzOffset?:number, mastery?:number, counts?:boolean }} [options]
 * @returns {{ action:'add'|'reset'|'progress'|'remove'|'early'|'none', streak:number, dueAt?:number }}
 */
export function nextMistake(entry, verdict, { now = 0, tzOffset = 0, mastery = MASTERY, counts = false } = {}) {
  const due = (days) => dayStart(now, tzOffset) + days * DAY_MS;
  if (verdict !== 'correct') return { action: entry ? 'reset' : 'add', streak: 0, dueAt: due(REVIEW_DAYS[0]) };
  if (!entry) return { action: 'none', streak: 0 };
  if (!counts && Number.isFinite(entry.dueAt) && entry.dueAt > now) return { action: 'early', streak: entry.streak, dueAt: entry.dueAt };
  const streak = entry.streak + 1;
  if (streak >= mastery) return { action: 'remove', streak };
  return { action: 'progress', streak, dueAt: due(REVIEW_DAYS[Math.min(streak, REVIEW_DAYS.length - 1)]) };
}
