import { z } from 'zod';

// A read-only view of DSH's own durable turn boundary. No result text or tool data
// crosses the control stream, and a list changing to idle is not an outcome.
const stateSchema = z.object({
  turn: z.number().int().positive(),
  phase: z.enum(['running', 'completed', 'cancelled', 'failed']),
}).nullable();

export const iosTurnOutcome = {
  key: 'fireflyTurnOutcome',
  stateVersion: 1,
  stateSchema,
  init: () => null,
  apply(state, event) {
    if (event.type !== 'turn/start' && event.type !== 'turn/end') return state;
    const turn = event.data?.turn;
    if (!Number.isSafeInteger(turn) || turn <= 0) return state;
    if (event.type === 'turn/start') {
      return state && turn <= state.turn ? state : { turn, phase: 'running' };
    }
    if (state?.turn !== turn || state.phase !== 'running') return state;
    const reason = event.data.reason?.kind;
    return { turn, phase: reason === 'completed' ? 'completed' : reason === 'aborted' ? 'cancelled' : 'failed' };
  },
  wire: { summary: false, viewSchema: stateSchema, view: (state) => state },
};
