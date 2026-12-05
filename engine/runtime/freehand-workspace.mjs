// DSH owns the snapshots. A turn summary proves change, not authorship or
// permission to read file contents, so this interface only lists metadata.
const MAX_FILES = 50;

export function previewWorkspaceChanges(service, session, { turn }, signal) {
  signal?.throwIfAborted();
  if (!service || typeof session.ownEvents !== 'function') return { available: false };
  const events = session.ownEvents();
  for (let i = events.length - 1; i >= 0; i--) {
    const event = events[i];
    if (event.type !== 'workspace/changes' || (turn !== undefined && event.data.turn !== turn)) continue;
    const summary = service.summary(session.id, event.seq);
    if (!summary) break;
    return { available: true, turn: summary.turn, total: summary.total,
      files: summary.files.slice(0, MAX_FILES).map(({ display, added, deleted, binary, oversized }) =>
        ({ display, added, deleted, binary, oversized })),
      truncated: summary.total > Math.min(summary.files.length, MAX_FILES),
      restoreAllowed: false, note: 'Concurrent edits may be included. Review the diff in the host before restoring any file.' };
  }
  return { available: false, reason: 'No live workspace preview is available for that turn.' };
}
