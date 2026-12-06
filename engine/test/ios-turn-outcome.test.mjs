import assert from 'node:assert/strict';
import test from 'node:test';
import { iosTurnOutcome as projection } from '../plugins/ios-host/turn-outcome.mjs';

const start = (turn) => ({ type: 'turn/start', data: { turn } });
const end = (turn, kind) => ({ type: 'turn/end', data: { turn, reason: { kind, secret: 'never exported' } } });
const reduce = (...events) => events.reduce(projection.apply, projection.init());

test('native turn outcome requires matching durable start and end, and publishes no input or details', () => {
  assert.equal(reduce(end(1, 'completed')), null);
  assert.deepEqual(reduce(start(1), end(2, 'completed')), { turn: 1, phase: 'running' });
  const finished = reduce(start(1), end(1, 'completed'), start(1), end(1, 'error'));
  assert.deepEqual(projection.wire.viewSchema.parse(projection.wire.view(finished)), { turn: 1, phase: 'completed' });
});

test('new turns supersede previous ones and cancellation or unknown reasons cannot pass the success gate', () => {
  assert.deepEqual(reduce(start(1), start(2), end(1, 'completed'), end(2, 'aborted')), { turn: 2, phase: 'cancelled' });
  for (const reason of ['error', 'max-tokens', undefined]) {
    assert.deepEqual(reduce(start(3), end(3, reason)), { turn: 3, phase: 'failed' });
  }
});
