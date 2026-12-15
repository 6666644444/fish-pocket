// Learning notes are durable DSH user-role messages, but their automatic
// memory section is permission for one live turn, not for history replay.
// A fresh note (including a deferred mode switch) supersedes that turn's old one.
const admitted = new WeakMap();
export function admitLearningNote(signal, note, current) {
  if (!signal || signal.aborted) return;
  admitted.delete(signal);
  if (current && note?.source?.sections?.some((s) => s.name === 'learning-memory')) {
    admitted.set(signal, { id: note.id, current });
  }
}

// Project only our own intact, structured snapshots. Never search/replace prose
// in ordinary user messages, tool outputs, model replies or ambiguous old data.
export function projectLearningMemory(request) {
  const { messages, signal } = request;
  const grant = request.purpose === 'compaction' ? undefined : admitted.get(signal);
  let projected;
  for (let i = 0; i < (messages?.length ?? 0); i++) {
    const message = messages[i];
    const source = message?.source;
    if (message?.role !== 'user' || source?.kind !== 'learning-context' || source.form !== 'snapshot') continue;
    const { sections } = source;
    if (!Array.isArray(sections) || !sections.some((s) => s?.name === 'learning-memory')
      || !sections.some((s) => s?.name === 'learning-mode')
      || !sections.every((s) => typeof s?.name === 'string' && typeof s.text === 'string')
      || message.content?.length !== 1 || message.content[0]?.type !== 'text'
      || message.content[0].text !== sections.map((s) => s.text).join('\n\n')) continue;
    if (grant && grant.id === message.id && !signal.aborted && grant.current()) continue;
    const kept = Object.freeze(sections.filter((s) => s.name !== 'learning-memory'));
    const text = kept.map((s) => s.text).join('\n\n');
    projected ??= messages.slice();
    projected[i] = Object.freeze({ ...message,
      source: Object.freeze({ ...source, sections: kept }),
      content: Object.freeze([Object.freeze({ ...message.content[0], text })]),
    });
  }
  return projected ? Object.freeze({ ...request, messages: Object.freeze(projected) }) : request;
}
