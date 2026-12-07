import assert from 'node:assert/strict';
import test from 'node:test';
import { createCompanionMemoryShadow } from '../plugins/learning/companion-memory-shadow.mjs';

test('shadow counts only committed recalls in the same owned turn and exports no private material', () => {
  const bot = { id: 'bot-session' };
  const group = { id: 'group-session' };
  const child = { id: 'bot-session', header: { delegationDepth: 1 } };
  let botOwner = { kind: 'bot', botId: 'fish' };
  const shadow = createCompanionMemoryShadow({ resolveOwner: (id) => ({ known: true, owner: id === bot.id ? botOwner : {
    kind: 'member', roomId: 'group', botId: 'fish',
  } }) });
  const event = (session, type, data) => shadow.observe(session, { type, data });
  const recall = (session, ids, kind = 'ds-bot-memory-recall') => event(session, 'user/message', {
    source: { kind, form: 'snapshot', ids }, content: [{ type: 'text', text: 'private fixture text' }],
  });
  const end = (session, turn, kind = 'completed') => event(session, 'turn/end', { turn, reason: { kind } });
  event(bot, 'turn/start', { turn: 1 });
  event(group, 'turn/start', { turn: 1 });
  event(child, 'turn/start', { turn: 1 });
  recall(bot, ['one', 'one']);
  recall(group, ['one', 'two']);
  recall(child, ['child']);
  recall(bot, ['foreign'], 'heartbeat');
  end(bot, 0);
  end(bot, 1);
  end(child, 1);
  end(group, 1, 'aborted');
  end(bot, 1);
  event(bot, 'turn/start', { turn: 2 });
  botOwner = { kind: 'bot', botId: 'other-fish' };
  recall(bot, ['wrong-owner']);
  botOwner = { kind: 'bot', botId: 'fish' };
  recall(bot, ['ownership-was-interrupted']);
  end(bot, 2);
  event(bot, 'turn/start', { turn: 3 });
  recall(bot, ['owned-at-start']);
  botOwner = { kind: 'bot', botId: 'other-fish' };
  event(bot, 'assistant/message', { turn: 3 });
  botOwner = { kind: 'bot', botId: 'fish' };
  end(bot, 3);
  event(bot, 'turn/start', { turn: 4 });
  recall(bot, ['superseded']);
  botOwner = undefined;
  event(bot, 'turn/start', { turn: 5 });
  botOwner = { kind: 'bot', botId: 'fish' };
  end(bot, 4);
  assert.deepEqual(shadow.summary(), { turns: 1, turnsWithRecall: 1, recalled: 1, ignored: 2 });
});

test('a replayed turn start cannot reopen a completed or invalidated recall observation', () => {
  const session = { id: 'synthetic' };
  let owner = { kind: 'bot', botId: 'fish' };
  const shadow = createCompanionMemoryShadow({ resolveOwner: () => ({ known: true, owner }) });
  const start = (turn) => shadow.observe(session, { type: 'turn/start', data: { turn } });
  const end = (turn) => shadow.observe(session, { type: 'turn/end', data: { turn, reason: { kind: 'completed' } } });
  const recall = () => shadow.observe(session, { type: 'user/message', data: {
    source: { kind: 'ds-bot-memory-recall', form: 'snapshot', ids: ['sample'] },
  } });
  start(1); recall(); end(1);
  start(1); recall(); end(1);
  start(2);
  owner = undefined;
  recall();
  owner = { kind: 'bot', botId: 'fish' };
  start(2); recall(); end(2);
  start(3); recall(); end(3);
  assert.deepEqual(shadow.summary(), { turns: 2, turnsWithRecall: 2, recalled: 2, ignored: 1 });
});
