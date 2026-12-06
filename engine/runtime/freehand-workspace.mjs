// DSH owns the snapshots. A turn summary proves change, not authorship or
// permission to read file contents, so this interface only lists metadata.
const MAX_FILES = 50;
const MAX_TURNS = 64;
const recordedChanges = new WeakMap();

export function forgetWorkspaceChanges(session) { recordedChanges.delete(session); }

export function observeWorkspaceChanges(session, event) {
  if (event.type !== 'workspace/changes' || !Number.isSafeInteger(event.seq)
    || !Number.isSafeInteger(event.data?.turn) || !session.isOwnSeq(event.seq)) return;
  let turns = recordedChanges.get(session);
  if (!turns) recordedChanges.set(session, turns = new Map());
  turns.delete(event.data.turn);
  turns.set(event.data.turn, event.seq);
  if (turns.size > MAX_TURNS) turns.delete(turns.keys().next().value);
}

// DSH also reports file-tool edits above the working directory or in the
// user's home. Keep those paths in the host diff viewer, out of model output.
function workspaceRelative(path) {
  if (typeof path !== 'string' || !path || /[\\:\u0000-\u001f\u007f]/.test(path)) return false;
  // Windows may fold terminal dots or spaces when the displayed path is used
  // later. Do not offer an ambiguous path in the cross-platform model preview.
  return path.split('/').every((part) => part && !/[. ]$/.test(part) && part.toLowerCase() !== '.git');
}

export function previewWorkspaceChanges(service, session, { turn }, signal) {
  signal?.throwIfAborted();
  const turns = recordedChanges.get(session);
  if (!service || !turns) return { available: false };
  const requested = turn ?? [...turns.keys()].at(-1);
  const seq = turns.get(requested);
  if (seq !== undefined) {
    const summary = service.summary(session.id, seq);
    if (!summary || summary.turn !== requested || !Array.isArray(summary.files)) {
      return { available: false, reason: 'The live workspace preview is no longer available for that turn.' };
    }
    // DSH provides identical relative and display paths for entries under cwd.
    const visible = summary.files.filter(({ path, display }) => path === display && workspaceRelative(path));
    return { available: true, turn: summary.turn, total: summary.total,
      files: visible.slice(0, MAX_FILES).map(({ display, added, deleted, binary, oversized }) =>
        ({ display, added, deleted, binary, oversized })),
      truncated: summary.total > Math.min(visible.length, MAX_FILES),
      withheld: summary.files.length - visible.length,
      restoreAllowed: false, note: 'Concurrent edits may be included. Review the diff in the host before restoring any file.' };
  }
  return { available: false, reason: 'No live workspace preview is available for that turn.' };
}
