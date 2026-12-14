// Stopping the engine's worker so that it can wind down first (main.mjs, boot.mjs).
//
// main.mjs restarts the engine by replacing its worker. Cut off with terminate() alone, the
// engine loses what it has not written yet: DSH writes a new session out with its first
// event, and the events of a running turn a moment after they happen. A session made just
// before is then gone, while ds-bot may have saved a Bot pointing to it already, and that
// Bot's chat says the session is not found for good. So the worker is first asked to stop the
// way a desktop dsh is, by SIGTERM, which DSH answers by winding its plugins down, writing its
// sessions out and exiting.

/// What main.mjs posts to the worker to ask it to stop.
export const STOP_MESSAGE = 'dsh-ios/stop';

/// In the worker: a stop request from main.mjs, raised as the SIGTERM DSH listens for (a
/// worker gets no signals of its own).
export function answerStop(port, target = process) {
  port?.on('message', (message) => {
    if (message?.type === STOP_MESSAGE) target.emit('SIGTERM');
  });
}

/// Ask `worker` to stop and wait for its exit or the monotonic grace deadline.
/// A `late` worker still has to be cut off. An already-exited worker is `stopped` at once.
export async function stopWorker(worker, { grace }) {
  const asked = performance.now();
  // threadId turns -1 just before the worker's 'exit' is emitted: until then it is still to come.
  if (worker.threadId === -1) return { outcome: 'stopped', ms: 0 };
  let onExit;
  const exited = new Promise((resolve) => {
    onExit = () => resolve('stopped');
    worker.once('exit', onExit);
  });
  try {
    worker.postMessage({ type: STOP_MESSAGE });
  } catch {}
  let timer;
  const late = new Promise((resolve) => {
    const check = () => {
      const remaining = grace - (performance.now() - asked);
      // A timer callback need not line up with the precise measured deadline.
      // Do not cut an engine off until it actually had the whole grace.
      if (remaining > 0) timer = setTimeout(check, Math.ceil(remaining));
      else resolve('late');
    };
    check();
  });
  try {
    const outcome = await Promise.race([exited, late]);
    return { outcome, ms: Math.floor(performance.now() - asked) };
  } finally {
    clearTimeout(timer);
    worker.removeListener('exit', onExit);
  }
}
