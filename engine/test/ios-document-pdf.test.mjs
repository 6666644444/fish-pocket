import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { SandboxedFileSystem } from '@deepseek-ai/dsh-fs-sandbox';
import { botPdfTool, documentTool } from '../plugins/ios-documents/index.mjs';

test('PDF page images follow the actual model route and stay off text-only requests', async (t) => {
  const cwd = await mkdtemp(path.join(os.tmpdir(), 'firefly-pdf-tool-'));
  t.after(() => rm(cwd, { recursive: true, force: true }));
  const bytes = Buffer.from('%PDF-1.7\nfixture');
  await writeFile(path.join(cwd, 'sample.pdf'), bytes);
  let rendered = 0;
  let saved = 0;
  const native = {
    capabilities: () => JSON.stringify({ vision: ['pdf-page'] }),
    async invoke(capability, op, json) {
      rendered++;
      assert.equal(capability, 'vision');
      assert.equal(op, 'pdf-page');
      const { path: file, page, dpi, format } = JSON.parse(json);
      assert.deepEqual(await readFile(file), bytes);
      assert.deepEqual({ page, dpi, format }, { page: 1, dpi: 144, format: 'png' });
      return JSON.stringify({ data: 'cGFnZS1pbWFnZQ==', mediaType: 'image/png', width: 216, height: 144 });
    },
  };
  const linkedBinding = process._linkedBinding.bind(process);
  t.mock.method(process, '_linkedBinding', (name) => name === 'dsh_ios_native' ? native : linkedBinding(name));
  const services = new Context();
  const sandboxPolicy = { resolve: () => ({ mode: 'workspace-write', workspaceRoot: cwd }) };
  services.reflect.provide('sandboxPolicy', sandboxPolicy);
  const fs = new SandboxedFileSystem(services, { cwd, diffBasisMaxBytes: 4096 });
  const attachment = { attachmentId: 'pdf-page-test', mediaType: 'image/png', bytes: 10 };
  const routes = [];
  const dependencies = {
    async resolveModelInfo(provider, model) {
      routes.push([provider, model]);
      return { inputModalities: model === 'vision' ? ['text', 'image'] : ['text'] };
    },
  };
  const attachments = { async saveImage(image) {
    saved++;
    assert.equal(image.data.toString(), 'page-image');
    assert.equal(image.mediaType, 'image/png');
    return attachment;
  } };
  const providers = { llm: dependencies, attachments, sandboxPolicy };
  const tool = documentTool({ fs, get: (name) => providers[name] }, () => true);
  const signal = new AbortController().signal;
  let model = 'text';
  const session = { id: 'pdf-workspace', header: { cwd }, requestHeader: () => ({ config: { provider: 'current', model } }) };
  const exec = { agent: { session, options: { provider: 'fallback', model: 'vision' } }, signal };
  const command = { action: 'render_pdf', path: 'sample.pdf', page: 1 };
  await assert.rejects(tool.execute(command, exec), /does not accept images/);
  assert.equal(rendered, 0);
  assert.equal(saved, 0);
  model = 'vision';
  const result = await tool.execute(command, exec);
  assert.deepEqual(result.image, attachment);
  assert.equal(rendered, 1);
  assert.equal(saved, 1);
  assert.deepEqual(routes, [['current', 'text'], ['current', 'vision']]);
  let owner = {};
  const pdf = botPdfTool({ fs, get: name => providers[name] }, () => owner);
  const page = { path: 'sample.pdf', page: 1 };
  assert.equal(pdf.parameters.properties.output, undefined);
  assert.equal(pdf.parameters.properties.action, undefined);
  await assert.rejects(pdf.execute({ ...page, path: '../sample.pdf' }, exec), /workspace-relative/);
  const reply = await pdf.execute(page, exec);
  assert.deepEqual(pdf.output.render(page, reply)[1], { type: 'image', attachment });
  const pending = pdf.execute(page, exec);
  owner = {};
  await assert.rejects(pending, /workspace conversation/);
  owner = null;
  await assert.rejects(pdf.execute(page, exec), /private user turn/);
  assert.equal(saved, 2);
  assert.deepEqual(await readFile(path.join(cwd, 'sample.pdf')), bytes);
});
