const learningGates = new Set();
const claimedTurnText = new Map();

export function registerMoodLearningGate(isLearning) {
  learningGates.add(isLearning);
  return () => { learningGates.delete(isLearning); };
}

export function moodPaused(sessionId) {
  for (const isLearning of learningGates) if (isLearning(sessionId)) return true;
  return false;
}

/** DS Bot encloses the current round separately from quoted history and recalled memory. */
export function roomUserText(source, text) {
  if (source?.kind !== 'bot' || source.form !== 'relay' || source.role !== 'room'
    || source.askedBy || source.resumed || source.deferred || source.retried) return '';
  const current = text.match(/(?:^|\n\n)This round so far[^\n]*\(oldest first\):\n(.*?)(?=\n\n|$)/s)?.[1];
  return current?.match(/^User: .+/gm)?.at(-1)?.slice('User: '.length).trim() ?? '';
}

function extractMessageText(message) {
  if (!message) return '';
  if (typeof message === 'string') return message;
  const parts = message.parts || message.content || message.message;
  if (typeof parts === 'string') return parts;
  if (Array.isArray(parts)) {
    return parts.map((p) => (typeof p === 'string' ? p : (p && typeof p.text === 'string' ? p.text : ''))).join('\n');
  }
  return typeof message.text === 'string' ? message.text : '';
}

/** Cache the current turn's claimed user text before DSH 0.2.2 appends it to the session log. */
export function recordClaimedTurnMessage(sessionId, message, turn) {
  if (!sessionId || !message) return;
  const prev = claimedTurnText.get(sessionId);
  if (turn !== undefined && prev && prev.turn !== turn) claimedTurnText.delete(sessionId);
  if (message.role !== 'user') return;
  const src = message.source;
  const raw = extractMessageText(message).trim();
  if (!raw) return;
  let text = '';
  if (src?.kind === 'bot') {
    text = roomUserText(src, raw);
  } else if (!src?.kind || src.kind === 'user') {
    text = raw;
  } else {
    return;
  }
  if (text) claimedTurnText.set(sessionId, { turn, text });
}

export function clearClaimedTurnMessage(sessionId) {
  if (sessionId) claimedTurnText.delete(sessionId);
}

export function currentTurnUserText(sessionId) {
  return sessionId ? (claimedTurnText.get(sessionId)?.text ?? '') : '';
}

/** Keep the slot order while allowing independent slots to finish concurrently. */
export class MoodJudgeQueue {
  #pending = [];
  #running = new Set();
  #onError;

  constructor(onError) {
    this.#onError = onError;
  }

  add(slot, run) {
    this.#pending.push({ slot, run });
    this.#drain();
  }

  #drain() {
    while (this.#running.size < 3) {
      const index = this.#pending.findIndex(({ slot }) => !this.#running.has(slot));
      if (index < 0) return;
      const [{ slot, run }] = this.#pending.splice(index, 1);
      this.#running.add(slot);
      Promise.resolve().then(run).catch(this.#onError).finally(() => {
        this.#running.delete(slot);
        this.#drain();
      });
    }
  }
}
