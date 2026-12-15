import { RemoteError } from '@deepseek-ai/dsh-typert-protocol';
import { deepEqualJson } from '@deepseek-ai/dsh-util-values';

// A separate named RPC argument is deliberate: an older Gateway rejects
// unknown argument names before dispatch. It might silently strip unknown
// fields *inside* a request. Legacy callers still send the original request.
export function observationParameter(method, z) {
  const seq = z.number().int().nonnegative();
  const schema = method === 'updateQueue' ? z.strictObject({
    lane: z.enum(['next-turn', 'next-step']),
    kind: z.string().nullable(),
    requestId: z.string().nullable(),
    content: z.array(z.looseObject({ type: z.string() })),
    throughSeq: seq.optional(),
  }) : seq;
  const { $schema, ...jsonSchema } = z.toJSONSchema(schema);
  const codec = {
    mode: 'strict', typeSymbol: '@deepseek-ai/dsh-api-session-controller#session/' + method + ':observed',
    create: () => schema, jsonSchema,
  };
  return { name: 'observed', source: 'json', acceptsUndefined: true, codec, strictCodec: codec };
}

function changedTurn() {
  throw new RemoteError('session/turn-changed', 'the displayed turn is no longer current', {});
}

// A snapshot can start in the middle of a long turn. An inclusive cursor in
// that turn remains valid through later steps, but never through another start.
export function checkOpenTurn(ctx, agent, throughSeq) {
  if (ctx.agents.get(agent.id) !== agent) changedTurn();
  const start = ctx.agents.turnBoundaryOf(agent.session).openTurnStartSeq;
  if (agent.status !== 'running' || agent.phase?.abort?.signal.aborted ||
      !Number.isSafeInteger(throughSeq) || !Number.isSafeInteger(start) ||
      start > throughSeq || throughSeq >= agent.session.seq) changedTurn();
}

export function checkRetry(ctx, agent, observed, ending) {
  if (observed !== undefined && (ctx.agents.get(agent.id) !== agent || observed !== ending)) changedTurn();
}

export function checkQueueRow(ctx, agent, request, target, message, observed) {
  if (observed === undefined) return;
  if (ctx.agents.get(request.sessionId) !== agent || target !== observed.lane ||
      (message.source?.kind ?? null) !== observed.kind || (message.source?.rpcId ?? null) !== observed.requestId ||
      !deepEqualJson(message.content, observed.content)) {
    throw new RemoteError('session/queue-item-changed', 'the displayed queue item changed', { itemId: request.itemId });
  }
  if (request.action.kind === 'steer') checkOpenTurn(ctx, agent, observed.throughSeq);
}
