import assert from 'node:assert/strict';
import test from 'node:test';
import { createAssistantMessage, createToolResultMessage } from '@deepseek-ai/dsh-llm';
import { interruptedTurnClosers, Session, TOOL_NOT_STARTED, TOOL_OUTCOME_UNKNOWN } from '@deepseek-ai/dsh-session';
import { previewWorkspaceChanges } from '../runtime/freehand-workspace.mjs';

test('persisted interrupted turns distinguish unknown side effects from tools not started', () => {
  const session = Session.create('freehand-tool-recovery');
  const position = { turn: 1, step: 1 };
  const call = (id) => ({ type: 'tool-call', id, name: 'send', arguments: '{}' });
  session.append('turn/start', { turn: 1 });
  session.append('step/start', position);
  session.append('assistant/message', { ...position, stream: [], message: createAssistantMessage({
    source: { provider: 'fixture', model: 'fixture' },
    content: ['completed', 'unknown', 'not-started'].map(call),
  }) }, { surfaceOp: 'append' });
  const completed = session.append('tool/call', { ...position, callId: 'completed', name: 'send', arguments: '{}' });
  session.append('tool/result', { ...position, message: createToolResultMessage({
    callId: 'completed', isError: false, content: [{ type: 'text', text: 'Already sent' }],
  }) }, { surfaceOp: 'append', sourceEventSeqs: [completed.seq] });
  const unknown = session.append('tool/call', { ...position, callId: 'unknown', name: 'send', arguments: '{}' });

  const persisted = JSON.parse(JSON.stringify(session.snapshotEvents()));
  const closers = interruptedTurnClosers(persisted);
  assert.deepEqual(closers.map(({ type }) => type), ['tool/result', 'tool/result', 'step/end', 'turn/end']);
  assert.deepEqual(closers.slice(0, 2).map(({ data }) => [data.message.toolCallId, data.error.code]), [
    ['unknown', TOOL_OUTCOME_UNKNOWN], ['not-started', TOOL_NOT_STARTED],
  ]);
  assert.deepEqual(closers[0].sourceEventSeqs, [unknown.seq]);
  assert.match(closers[0].data.message.content[0].text, /verify external state or ask the user/);
  assert.deepEqual(interruptedTurnClosers([...persisted, ...closers]), []);
  const reopened = Session.create(session.id, [...persisted, ...closers], session.header);
  const results = reopened.deriveMessages().filter((m) => m.role === 'tool');
  assert.deepEqual(results.map(({ toolCallId }) => toolCallId), ['completed', 'unknown', 'not-started']);
  assert.equal(results[0].content[0].text, 'Already sent');
});

test('workspace preview reads only the owning session’s summary and never reads file bodies', () => {
  const session = { id: 'owner', ownEvents: () => [{ type: 'workspace/changes', seq: 13, data: { turn: 2 } }] };
  const service = { summary: (id, seq) => {
    assert.deepEqual([id, seq], ['owner', 13]);
    return { turn: 2, total: 70, files: Array.from({ length: 70 }, () => ({ display: 'notes.md', added: 1, deleted: 0, content: 'not exposed' })) };
  }, diff: () => assert.fail('must not read content') };
  const view = previewWorkspaceChanges(service, session, {});
  assert.equal(view.files.length, 50);
  assert.equal(view.truncated, true);
  assert.equal(view.restoreAllowed, false);
  assert.equal(view.files[0].content, undefined);
  assert.equal(previewWorkspaceChanges(service, session, { turn: 1 }).available, false);
});
