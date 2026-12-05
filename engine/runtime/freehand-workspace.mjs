// DSH owns the snapshots. A turn summary proves change, not authorship or
// permission to read file contents, so this interface only lists metadata.
const MAX_FILES = 50;
const MAX_TURNS = 64;
const recordedChanges = new WeakMap();

export function observeWorkspaceChanges(session, event) {
  if (event.type !== 'workspace/changes' || !session.isOwnSeq(event.seq)) return;
  let turns = recordedChanges.get(session);
  if (!turns) recordedChanges.set(session, turns = new Map());
  turns.delete(event.data.turn);
  turns.set(event.data.turn, event.seq);
  if (turns.size > MAX_TURNS) turns.delete(turns.keys().next().value);
}

export function previewWorkspaceChanges(service, session, { turn }, signal) {
  signal?.throwIfAborted();
  const turns = recordedChanges.get(session);
  if (!service || !turns) return { available: false };
  const seq = turns.get(turn ?? [...turns.keys()].at(-1));
  if (seq !== undefined) {
    const summary = service.summary(session.id, seq);
    if (!summary) return { available: false, reason: 'The live workspace preview is no longer available for that turn.' };
    return { available: true, turn: summary.turn, total: summary.total,
      files: summary.files.slice(0, MAX_FILES).map(({ display, added, deleted, binary, oversized }) =>
        ({ display, added, deleted, binary, oversized })),
      truncated: summary.total > Math.min(summary.files.length, MAX_FILES),
      restoreAllowed: false, note: 'Concurrent edits may be included. Review the diff in the host before restoring any file.' };
  }
  return { available: false, reason: 'No live workspace preview is available for that turn.' };
}
