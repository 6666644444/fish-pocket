import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtemp, mkdir, readFile, readdir, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { SandboxedFileSystem } from '@deepseek-ai/dsh-fs-sandbox';
import { createScope } from '@deepseek-ai/dsh-scope';
import { SystemPrompt } from '@deepseek-ai/dsh-system-prompt';
import ToolsService from '@deepseek-ai/dsh-tools';
import * as nativeExecutor from '@deepseek-ai/dsh-tool-executor-native';
import WorkspaceDocuments, { documentTool } from '../plugins/ios-documents/index.mjs';
import { inspectNotebook, MAX_NOTEBOOK_BYTES } from '../plugins/ios-documents/notebook.mjs';

const example = `{
  "nbformat":4,"nbformat_minor":5,"metadata":{"opaque":9007199254740993123456789},
  "cells":[{"id":"intro","cell_type":"markdown","metadata":{},"source":["中文\\n","hello"],"attachments":{"private":{"image/png":"cHJpdmF0ZQ=="}}},
  {"id":"compute","cell_type":"code","metadata":{"tags":["keep"]},"source":"raise RuntimeError()","execution_count":2,"outputs":[{"output_type":"stream","name":"stdout","text":"withheld"}]}]
}\n`;
const sha = (s) => createHash('sha256').update(s).digest('hex');

async function fixture(t, readWorkbook, writeWorkbook, publishWorkbook, readWord, writeSlides) {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'firefly-notebook-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const cwd = path.join(dir, 'workspace');
  await mkdir(cwd);
  const file = path.join(cwd, 'demo.ipynb');
  await writeFile(file, example);
  const state = { mode: 'workspace-write', allowed: true, observations: [] };
  const sandboxPolicy = { defaultMode: state.mode, resolve: () => ({ mode: state.mode, workspaceRoot: cwd }) };
  const services = new Context();
  services.reflect.provide('sandboxPolicy', sandboxPolicy);
  const fs = new SandboxedFileSystem(services, { cwd, diffBasisMaxBytes: 4096 });
  const ctx = { fs, get: () => sandboxPolicy, emit: (...args) => state.observations.push(args) };
  const tool = documentTool(ctx, () => state.allowed, readWorkbook, writeWorkbook, publishWorkbook, readWord, undefined, undefined, writeSlides);
  const session = { id: 'workspace-test', header: { cwd } };
  const inspect = (args, signal) => tool.execute({ action: 'inspect', path: 'demo.ipynb', ...args }, { agent: { session }, signal });
  const edit = (args, signal) => tool.execute({ action: 'edit_copy', path: 'demo.ipynb', output: 'copy.ipynb',
    version: sha(example), address: 'id:compute', source: 'print("你好")', ...args }, { agent: { session }, signal });
  return { cwd, dir, file, fs, state, inspect, edit, sandboxPolicy };
}

test('reads by stable ID or page and withholds stored attachments and outputs', async (t) => {
  const { inspect } = await fixture(t);
  const page = await inspect({ limit: 1 });
  assert.equal(page.version, sha(example));
  assert.equal(page.total, 2);
  assert.equal(page.nextOffset, 1);
  assert.deepEqual(page.cells, [{ address: 'id:intro', index: 0, type: 'markdown', source: '中文\nhello', sourceTruncated: false, outputCount: 0 }]);
  const code = await inspect({ address: 'id:compute' });
  assert.equal(code.nextOffset, null);
  assert.equal(code.cells[0].outputCount, 1);
  assert.doesNotMatch(JSON.stringify([page, code]), /withheld|cHJpdmF0ZQ/);
  const legacy = example.replace('"nbformat_minor":5', '"nbformat_minor":4').replace('"id":"intro",', '');
  assert.equal(inspectNotebook(Buffer.from(legacy)).cells[0].address, 'index:0');
});

test('creates a versioned editor-ready copy, preserves other spans and invalidates stale code outputs', async (t) => {
  const { cwd, file, edit, state } = await fixture(t);
  const result = await edit();
  assert.equal(result.clearedCodeOutput, true);
  const copy = await readFile(result.path, 'utf8');
  assert.equal(copy, example.replace('raise RuntimeError()', 'print(\\"你好\\")').replace('"execution_count":2', '"execution_count":null')
    .replace('[{"output_type":"stream","name":"stdout","text":"withheld"}]', '[]'));
  assert.equal(sha(copy), result.version);
  assert.equal(await readFile(file, 'utf8'), example);
  assert.equal(state.observations.filter(([event]) => event === 'fs/observed').length, 1);
  const later = await edit({ path: 'copy.ipynb', version: result.version, address: 'id:intro', source: '新的说明', output: 'next.ipynb' });
  assert.equal(later.clearedCodeOutput, false);
  assert.equal(JSON.parse(await readFile(later.path, 'utf8')).cells[0].source, '新的说明');
  assert.deepEqual((await readdir(cwd)).sort(), ['copy.ipynb', 'demo.ipynb', 'next.ipynb']);
});

test('fails closed for stale source, overlapping output, read-only mode, revoked scope and cancellation', async (t) => {
  const { cwd, file, state, inspect, edit } = await fixture(t);
  await assert.rejects(edit({ output: 'demo.ipynb' }), /new name/);
  const writes = await Promise.allSettled([edit(), edit()]);
  assert.equal(writes.filter((result) => result.status === 'fulfilled').length, 1);
  assert.equal(writes.filter((result) => result.status === 'rejected').length, 1);
  await writeFile(file, example + '\n');
  await assert.rejects(edit({ output: 'stale.ipynb' }), /source changed/);
  state.mode = 'read-only';
  const { version } = await inspect({});
  await assert.rejects(edit({ version, output: 'denied.ipynb' }), /file policy/);
  state.mode = 'workspace-write';
  await assert.rejects(edit({ version, output: 'cancelled.ipynb' }, AbortSignal.abort(new Error('cancelled'))), /cancelled/);
  state.allowed = false;
  await assert.rejects(inspect({}), /ordinary workspace conversation/);
  assert.deepEqual((await readdir(cwd)).sort(), ['copy.ipynb', 'demo.ipynb']);
});

test('rejects source changes during read and canonical escapes', async (t) => {
  const { cwd, dir, file, fs, inspect } = await fixture(t);
  await assert.rejects(inspect({ path: '../outside.ipynb' }), /workspace-relative/);
  await assert.rejects(inspect({ path: 'sub/CON.ipynb' }), /special components/);
  const outside = path.join(dir, 'outside');
  await mkdir(outside);
  await writeFile(path.join(outside, 'demo.ipynb'), example);
  await symlink(outside, path.join(cwd, 'link'), 'junction');
  await assert.rejects(inspect({ path: 'link/demo.ipynb' }), /without links/);
  const read = fs.readBytes.bind(fs);
  fs.readBytes = async (...args) => {
    const bytes = await read(...args);
    await writeFile(file, example + '\n');
    return bytes;
  };
  await assert.rejects(inspect({}), /changed while reading/);
});

test('enforces bounds and rejects invalid structures before emitting editable data', async (t) => {
  const { file, inspect, edit } = await fixture(t);
  await assert.rejects(inspect({ limit: 9 }), /limit/);
  await assert.rejects(edit({ source: '字'.repeat(30_000) }), /64 KiB/);
  await assert.rejects(inspect({ address: 'index:0' }), /no cell/);
  assert.throws(() => inspectNotebook(Buffer.from(example.replace('"compute"', '"intro"'))), /duplicate cell ID/);
  assert.throws(() => inspectNotebook(Buffer.from(example.replace('"metadata":{"opaque"', '"nbformat":4,"metadata":{"opaque"'))), /duplicate JSON member/);
  assert.throws(() => inspectNotebook(Buffer.from('['.repeat(65) + ']'.repeat(65))), /depth/);
  assert.throws(() => inspectNotebook(Buffer.from('[' + '0,'.repeat(60_000) + '0]')), /token/);
  assert.throws(() => inspectNotebook(Buffer.from([0xff])), /UTF-8/);
  const long = example.replace('raise RuntimeError()', 'x'.repeat(2047) + '😀later');
  const one = inspectNotebook(Buffer.from(long), { address: 'id:compute' }).cells[0];
  assert.equal(one.sourceTruncated, true);
  assert.equal(one.source, 'x'.repeat(2047));
  assert.equal(inspectNotebook(Buffer.from(long), { address: 'id:compute', sourceOffset: one.nextSourceOffset }).cells[0].source, '😀later');
  assert.throws(() => inspectNotebook(Buffer.from(long), { address: 'id:compute', sourceOffset: 2048 }), /invalid source offset/);
  await writeFile(file, Buffer.alloc(MAX_NOTEBOOK_BYTES + 1));
  await assert.rejects(inspect({}), { code: 'FS_TOO_LARGE' });
});

test('DSH registers and executes the deferred tool for a workspace chat, excluding Bot and delegated sessions', async (t) => {
  const { cwd, dir, fs, sandboxPolicy } = await fixture(t);
  const oldHome = process.env.DSH_HOME;
  process.env.DSH_HOME = dir;
  t.after(() => { if (oldHome === undefined) delete process.env.DSH_HOME; else process.env.DSH_HOME = oldHome; });
  await mkdir(path.join(dir, 'bot'));
  await writeFile(path.join(dir, 'bot', 'state.json'), JSON.stringify({ bots: { alice: { sessionId: 'bot-chat' } } }));
  const ctx = new Context();
  ctx.reflect.provide('fs', fs);
  ctx.reflect.provide('sandboxPolicy', sandboxPolicy);
  await ctx.plugin(SystemPrompt, {});
  await ctx.plugin(ToolsService, {});
  await ctx.plugin(nativeExecutor);
  await ctx.plugin(WorkspaceDocuments);
  const tools = ctx.get('tools');
  const signal = new AbortController().signal;
  const modelSelection = { provider: 'local', model: 'test' };
  for (const [id, header] of [['workspace-chat', { cwd }], ['bot-chat', { cwd }], ['delegated', { cwd, delegationDepth: 1 }]]) {
    const agent = { id, session: { id, header }, model: { current: () => modelSelection } };
    const scope = createScope(ctx, agent);
    agent.ctx = scope.ctx;
    const toolSet = await tools.resolve({ agent, modelSelection, signal });
    try {
      assert.equal(Boolean(tools.get('workspace_document', agent, toolSet)), id === 'workspace-chat');
      if (id !== 'workspace-chat') continue;
      const batch = await tools.execute({ agent, signal, toolSet, calls: [{ type: 'tool-call', id: 'inspect-notebook',
        name: 'workspace_document', arguments: JSON.stringify({ action: 'inspect', path: 'demo.ipynb', address: 'id:intro' }) }] });
      const result = batch.results[0].result;
      assert.equal(result.isError, false, JSON.stringify(result));
      assert.equal(result.value.cells[0].source, '中文\nhello');
    } finally {
      toolSet.dispose();
      scope.rawDispose();
    }
  }
});


test('XLSX dispatch uses bounded workspace bytes and rejects writes, invalid scope and stale results', async (t) => {
  let action = async () => {};
  const workbook = Buffer.from('opaque test bytes');
  const { cwd, fs, inspect, edit, state } = await fixture(t, async (bytes, args) => {
    assert.deepEqual(Buffer.from(bytes), workbook);
    assert.equal(args.sheet, 'Budget');
    await action();
    return { version: sha(bytes), cells: [] };
  });
  const pathName = 'budget.XLSX';
  const file = path.join(cwd, pathName);
  await writeFile(file, workbook);
  const args = { path: pathName, sheet: 'Budget', address: 'A1' };
  const read = fs.readBytes.bind(fs);
  fs.readBytes = async (...params) => {
    assert.equal(params[2], 8 * 1024 * 1024);
    return read(...params);
  };
  assert.deepEqual(await inspect(args), { version: sha(workbook), cells: [] });
  await assert.rejects(edit({ path: pathName, output: 'copy.xlsx' }), /exactly one XLSX replacement/);
  await assert.rejects(inspect({ ...args, path: `../${pathName}` }), /workspace-relative/);
  action = async () => { state.allowed = false; };
  await assert.rejects(inspect(args), /ordinary workspace conversation/);
  state.allowed = true;
  const controller = new AbortController();
  action = async () => { controller.abort(new Error('cancelled during XLSX inspection')); };
  await assert.rejects(inspect(args, controller.signal), /cancelled during XLSX inspection/);
  assert.deepEqual(await readFile(file), workbook);
  action = () => writeFile(file, 'modified while inspecting');
  await assert.rejects(inspect(args), /source changed/);
});


test('XLSX copy publication rechecks source, session policy, cancellation and destination after parsing', async (t) => {
  const source = Buffer.from('workbook input');
  const payload = Buffer.from('workbook output');
  let afterEdit = async () => {};
  const { cwd, state, edit } = await fixture(t, undefined, async (bytes, args) => {
    assert.deepEqual(Buffer.from(bytes), source);
    assert.equal(args.value, false);
    await afterEdit();
    return { payload, version: sha(payload) };
  }, async (root, dest, result, validate) => {
    await validate();
    await writeFile(path.join(root, dest), result.payload, { flag: 'wx' });
  });
  const file = path.join(cwd, 'source.xlsx');
  const copy = path.join(cwd, 'copy.xlsx');
  const args = { path: 'source.xlsx', output: 'copy.xlsx', sheet: 'Budget', address: 'A1', booleanValue: false, version: sha(source) };
  await writeFile(file, source);
  await assert.rejects(edit({ ...args, textValue: '' }), /exactly one/);
  afterEdit = async () => { state.mode = 'read-only'; };
  await assert.rejects(edit(args), /file policy/);
  state.mode = 'workspace-write';
  const control = new AbortController();
  afterEdit = async () => { control.abort(new Error('cancelled')); };
  await assert.rejects(edit(args, control.signal), /aborted|cancelled/);
  afterEdit = () => writeFile(copy, 'racing output');
  await assert.rejects(edit(args), /new name/);
  assert.equal(await readFile(copy, 'utf8'), 'racing output');
  await rm(copy);
  afterEdit = () => writeFile(file, 'modified source');
  await assert.rejects(edit(args), /source changed/);
  await writeFile(file, source);
  afterEdit = async () => {};
  assert.deepEqual(await edit(args), { path: await realpath(copy), version: sha(payload), address: 'A1', recalculated: false, formulaCachesMayBeStale: true });
  assert.deepEqual(await readFile(file), source);
  assert.deepEqual(await readFile(copy), payload);
});


test('Word inspection drops results when workspace scope is revoked', async (t) => {
  let revoke = false;
  const bytes = Buffer.from('Word parser input');
  const { cwd, state, inspect } = await fixture(t, undefined, undefined, undefined, async (source, args) => {
    assert.deepEqual(Buffer.from(source), bytes);
    assert.equal(args.address, 'p:0');
    if (revoke) state.allowed = false;
    return { paragraphs: [{ address: 'p:0', text: 'fixture' }] };
  });
  await writeFile(path.join(cwd, 'sample.DOCX'), bytes);
  const args = { path: 'sample.DOCX', address: 'p:0' };
  assert.equal((await inspect(args)).paragraphs[0].text, 'fixture');
  revoke = true;
  await assert.rejects(inspect(args), /ordinary workspace conversation/);
});

test('PowerPoint edits use create-only publication and cannot cross workspace policy', async (t) => {
  const source = Buffer.from('slide source');
  const payload = Buffer.from('slide copy');
  let afterEdit = () => {};
  const { cwd, state, edit } = await fixture(t, undefined, undefined, async (root, dest, result, validate) => {
    await validate();
    await writeFile(path.join(root, dest), result.payload, { flag: 'wx' });
  }, undefined, async (bytes, args) => {
    assert.deepEqual(Buffer.from(bytes), source);
    assert.equal(args.address, 'slide:1');
    assert.equal(args.expectedText, 'old');
    assert.equal(args.source, 'new');
    afterEdit();
    return { payload, version: sha(payload) };
  });
  const args = { path: 'source.PPTX', output: 'copy.pptx', address: 'slide:1', expectedText: 'old', source: 'new', version: sha(source) };
  const copy = path.join(cwd, args.output);
  await writeFile(path.join(cwd, args.path), source);
  await assert.rejects(edit({ ...args, output: 'copy.xlsx' }), /\.pptx/);
  afterEdit = () => { state.mode = 'read-only'; };
  await assert.rejects(edit(args), /file policy/);
  await assert.rejects(readFile(copy), { code: 'ENOENT' });
  state.mode = 'workspace-write';
  afterEdit = () => {};
  assert.deepEqual(await edit(args), { path: await realpath(copy), version: sha(payload), address: 'slide:1' });
  await assert.rejects(edit(args), /new name/);
  assert.deepEqual(await readFile(path.join(cwd, args.path)), source);
  assert.deepEqual(await readFile(copy), payload);
});
