const learningGates = new Set();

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
