import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { promisify } from 'node:util';
import { Context } from '@deepseek-ai/cordis';
import { LocalFileSystem } from '@deepseek-ai/dsh-fs-local';
import { createAssistantMessage, createToolResultMessage } from '@deepseek-ai/dsh-llm';
import { interruptedTurnClosers, Session, TOOL_NOT_STARTED, TOOL_OUTCOME_UNKNOWN } from '@deepseek-ai/dsh-session';
import { apply as installPersistence } from '@deepseek-ai/dsh-session-persistence-jsonl';
import { apply as installWorkspaceChanges } from '@deepseek-ai/dsh-workspace-changes';
import { observeWorkspaceChanges, previewWorkspaceChanges } from '../runtime/freehand-workspace.mjs';

function interruptedFixture() {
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
  return { session, unknown };
}

test('persisted interrupted turns distinguish unknown side effects from tools not started', () => {
  const { session, unknown } = interruptedFixture();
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

test('after a process exits with the DSH writer open, recovery preserves results and releases the write lease', { timeout: 12_000 }, async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'firefly-interrupted-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const script = `
    import { Context } from ${JSON.stringify(import.meta.resolve('@deepseek-ai/cordis'))};
    import { createAssistantMessage, createToolResultMessage } from ${JSON.stringify(import.meta.resolve('@deepseek-ai/dsh-llm'))};
    import { Session } from ${JSON.stringify(import.meta.resolve('@deepseek-ai/dsh-session'))};
    import { apply } from ${JSON.stringify(import.meta.resolve('@deepseek-ai/dsh-session-persistence-jsonl'))};
    const { session } = (${interruptedFixture.toString()})();
    const ctx = new Context();
    await apply(ctx, { root: process.argv[1], compression: 'zstd' });
    const writer = await ctx.sessionPersistence.create(session.header);
    await writer.append(session.snapshotEvents());
    await writer.flush();
    process.exit(73);
  `;
  await assert.rejects(promisify(execFile)(process.execPath, ['--input-type=module', '-e', script, root], { timeout: 8_000 }), { code: 73 });
  const ctx = new Context();
  await installPersistence(ctx, { root, compression: 'zstd' });
  const { session } = interruptedFixture();
  const writer = await ctx.sessionPersistence.open(session.id, 'write');
  try {
    const { events } = await writer.read(0);
    assert.equal(events.at(-1).type, 'tool/call');
    const closers = interruptedTurnClosers(events);
    assert.deepEqual(closers.slice(0, 2).map(({ data }) => data.error.code), [TOOL_OUTCOME_UNKNOWN, TOOL_NOT_STARTED]);
    await writer.append(closers);
    await writer.flush();
  } finally {
    await writer.close();
  }
  const reader = await ctx.sessionPersistence.open(session.id, 'read');
  try {
    const { events } = await reader.read(0);
    assert.deepEqual(interruptedTurnClosers(events), []);
    const results = events.filter(({ type }) => type === 'tool/result').map(({ data }) => data.message);
    assert.deepEqual(results.map(({ toolCallId, isError }) => [toolCallId, isError]), [['completed', false], ['unknown', true], ['not-started', true]]);
  } finally {
    await reader.close();
  }
});

test('workspace preview reads only the owning session’s summary and never reads file bodies', () => {
  const session = { id: 'owner', isOwnSeq: (seq) => seq >= 13 };
  observeWorkspaceChanges(session, { type: 'workspace/changes', seq: 12, data: { turn: 1 } });
  observeWorkspaceChanges(session, { type: 'workspace/changes', seq: 13, data: { turn: 2 } });
  const service = { summary: (id, seq) => {
    assert.deepEqual([id, seq], ['owner', 13]);
    const files = Array.from({ length: 70 }, () => ({ path: 'notes.md', display: 'notes.md', added: 1, deleted: 0, content: 'not exposed' }));
    files.unshift({ path: '/private/secret.md', display: '~/secret.md' }, { path: '../other.md', display: '../other.md' },
      { path: 'C:\\secret.md', display: 'secret.md' }, { path: 'nested/.git/config', display: 'nested/.git/config' },
      { path: 'nested/.GIT /config', display: 'nested/.GIT /config' }, { path: '.. /other.md', display: '.. /other.md' },
      { path: 'notes.md', display: 'different.md' });
    return { turn: 2, total: files.length, files };
  }, diff: () => assert.fail('must not read content') };
  const view = previewWorkspaceChanges(service, session, {});
  assert.equal(view.files.length, 50);
  assert.equal(view.truncated, true);
  assert.equal(view.withheld, 7);
  assert.ok(view.files.every(({ display }) => display === 'notes.md'));
  assert.equal(view.restoreAllowed, false);
  assert.equal(view.files[0].content, undefined);
  assert.equal(previewWorkspaceChanges(service, session, { turn: 1 }).available, false);
  assert.equal(previewWorkspaceChanges({ summary: () => ({ turn: 1, files: [] }) }, session, { turn: 2 }).available, false);
});

test('DSH filesystem recovery prerequisites: exact UTF-8 bytes and stale-version refusal', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'firefly-workspace-version-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const file = join(root, 'notes.txt');
  const original = Buffer.from('\ufeff第一行\r\nsecond\nno final newline', 'utf8');
  await writeFile(file, original);
  const fs = new LocalFileSystem(new Context(), { cwd: root, diffBasisMaxBytes: 4096 });
  const target = await fs.resolve('notes.txt');
  const before = await fs.stat(target);
  const saved = Buffer.from(await fs.readBytes(target, undefined, 4096));
  assert.deepEqual(saved, original);
  await assert.rejects(fs.readBytes(target, undefined, 4), { code: 'FS_TOO_LARGE' });

  const agent = await fs.writeText(target, 'agent edit\n', { kind: 'replaceIfVersion', version: before.version });
  const { version: restored } = await fs.writeText(target, saved.toString('utf8'), { kind: 'replaceIfVersion', version: agent.version });
  assert.deepEqual(await readFile(file), original);

  await writeFile(file, 'user edited after review\n');
  await assert.rejects(fs.writeText(target, 'old contents', { kind: 'replaceIfVersion', version: restored }), { code: 'FS_STALE_VERSION' });
  assert.equal(await readFile(file, 'utf8'), 'user edited after review\n');
});

for (const hasGit of [false, true]) test(`the real DSH recorder supplies a preview ${hasGit ? 'with a dirty Git index' : 'outside Git'}`, async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'firefly-workspace-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const file = join(root, 'notes.md');
  await writeFile(file, 'before\n');
  const runGit = (args, options = {}) => promisify(execFile)('git', args, { cwd: root, ...options });
  let indexBefore;
  if (hasGit) {
    await runGit(['init', '-q']);
    await runGit(['add', '--', 'notes.md']);
    indexBefore = await readFile(join(root, '.git', 'index'));
    await writeFile(file, 'unstaged before\n');
  }
  const seed = Session.create('freehand-workspace-recorder');
  const session = Session.create(seed.id, [], { ...seed.header, cwd: root });
  const hooks = new Map();
  let service;
  let dispose;
  installWorkspaceChanges({
    on: (name, callback) => hooks.set(name, callback),
    provide: (_name, installed) => { service = installed; },
    effect: (install) => { dispose = install(); },
    fs: { processPath: (value) => value },
    subprocess: {
      resolveExecutable: async () => { if (!hasGit) throw new Error('No Git in this fixture'); return 'git'; },
      spawn({ argv, cwd, env, signal, stdio }) {
        let stdout = '';
        let stderr = '';
        const done = runGit(argv.slice(1), { cwd, signal, env: { ...process.env, ...env }, maxBuffer: 65536 })
          .then((value) => { ({ stdout, stderr } = value); return { exitCode: 0 }; }, (error) => {
            ({ stdout = '', stderr = '' } = error); return { exitCode: error.code };
          });
        assert.equal(stdio.stdin, 'ignore');
        return { done, collected: { stdout: { readFrom: () => ({ text: stdout, lossy: false }) }, stderr: { readFrom: () => ({ text: stderr }) } } };
      },
    },
    logger: { info() {}, warn: (message) => assert.fail(message) },
  }, { timeoutMs: 5000, outputMaxBytes: 65536, maxFiles: 10, maxFileBytes: 65536, diffTimeoutMs: 100 });
  t.after(() => dispose());
  const started = session.append('turn/start', { turn: 1 });
  hooks.get('session/event')(session, started);
  const actor = { agent: { session } };
  await hooks.get('tools/pre-execute')(actor, async () => {
    await hooks.get('fs/write-intent')(file, actor, async () => ({ kind: 'replace' }));
    await writeFile(file, 'after\n');
  });
  hooks.get('session/event')(session, { type: 'tool/result', seq: 2, data: { turn: 1 } });
  await hooks.get('agent/turn-stopping')({ agent: actor.agent, turn: 1 });
  const event = session.ownEvents().find(({ type }) => type === 'workspace/changes');
  assert.ok(event);
  observeWorkspaceChanges(session, event);
  assert.deepEqual(previewWorkspaceChanges(service, session, { turn: 1 }).files,
    [{ display: 'notes.md', added: 1, deleted: 1, binary: undefined, oversized: undefined }]);
  if (hasGit) {
    assert.deepEqual(await readFile(join(root, '.git', 'index')), indexBefore);
    assert.equal(await readFile(file, 'utf8'), 'after\n');
  }
  await hooks.get('session/disposed')(session);
  assert.equal(previewWorkspaceChanges(service, session, { turn: 1 }).available, false);
});
