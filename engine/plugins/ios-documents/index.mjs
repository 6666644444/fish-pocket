import os from 'node:os';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { TeamIndex, teamFile } from '../../runtime/bot-compatibility.mjs';
import { editNotebook, inspectNotebook, MAX_NOTEBOOK_BYTES } from './notebook.mjs';
import { editXlsx, inspectXlsx, publishXlsx, MAX_XLSX_BYTES } from './xlsx.mjs';

import { editDocx, inspectDocx, MAX_DOCX_BYTES } from './docx.mjs';

import { inspectPptx, MAX_PPTX_BYTES } from './pptx.mjs';

const refuse = (message) => { throw new Error(`Document: ${message}`); };

// Reject aliases before resolving and check canonical containment afterwards.
// The backend, not arbitrary process paths, owns reads and atomic creation.
async function targetInWorkspace(fs, root, relative, opts, extension, create = false) {
  const parts = typeof relative === 'string' && relative.length <= 1024 ? relative.split('/') : [];
  if (!parts.length || !parts.at(-1).toLowerCase().endsWith(extension) || parts.some((part) => !part ||
    /[\\:\u0000-\u001f\u007f<>"|?*]|[. ]$/.test(part) || part.startsWith('.') || part.startsWith('~') ||
    /^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$)/i.test(part))) {
    refuse(`use a workspace-relative ${extension} path without hidden or special components.`);
  }
  for (let i = 1; i <= parts.length; i++) {
    const info = await fs.lstat(parts.slice(0, i).join('/'), opts, opts.signal);
    if (i < parts.length && info?.type !== 'directory') refuse('the parent must be an existing workspace directory without links.');
    if (i === parts.length && (create ? info !== undefined : info?.type !== 'file')) {
      refuse(create ? 'the copy must have a new name.' : 'the source must be a regular file without links.');
    }
  }
  const target = await fs.resolve(relative, opts);
  if (!fs.contains(root, target)) refuse('the file must stay inside the workspace.');
  return target;
}

export function documentTool(ctx, allowed, readWorkbook = inspectXlsx, writeWorkbook = editXlsx, publishWorkbook = publishXlsx, readWord = inspectDocx, writeWord = editDocx, readSlides = inspectPptx) {
  return defineTool({
    name: 'workspace_document',
    deferLoading: true,
    description: 'Inspect a Jupyter .ipynb by cell address or page, or edit one cell source into a new .ipynb copy. Inspect an .xlsx by listing worksheets or reading up to 32 cells by exact sheet name and A1 range, or edit one existing literal cell into a new .xlsx copy. Formula caches, when present, are stored values of unknown freshness. Formulas are never recalculated. Inspect Word .docx body paragraphs by page or p:index, or replace one exact text match into a new .docx copy. Inspect PowerPoint .pptx slide text by page or slide:index. Uses workspace-relative file paths. Does not execute cells, open links, or expose stored outputs or attachments. A code edit clears that cell’s old execution count and outputs.',
    parameters: {
      action: { type: 'string', enum: ['inspect', 'edit_copy'], required: true },
      path: { type: 'string', required: true, description: 'Source .ipynb, .xlsx, .docx or .pptx, relative to the session workspace.' },
      offset: { type: 'number', description: 'Inspect: zero-based first cell or Word paragraph or PowerPoint slide in a page.' },
      limit: { type: 'number', description: 'Inspect: page size (1–8, default 4).' },
      address: { type: 'string', description: 'Inspect a single cell, read an XLSX A1 range, or edit this exact cell address from inspect.' },
      sheet: { type: 'string', description: 'XLSX only: exact worksheet name, used together with an A1 address for read or edit.' },
      sourceOffset: { type: 'number', description: 'Inspect a single cell: continue from its previous nextSourceOffset (Notebook, Word or PowerPoint).' },
      version: { type: 'string', description: 'Edit: source SHA-256 from inspect.' },
      source: { type: 'string', description: 'Edit: Notebook cell source or Word replacement text.' },
      expectedText: { type: 'string', description: 'Word edit: exact current text that occurs once in this paragraph.' },
      textValue: { type: 'string', description: 'XLSX edit only: literal replacement text, even if it starts with =.' },
      numberValue: { type: 'number', description: 'XLSX edit only: numeric replacement.' },
      booleanValue: { type: 'boolean', description: 'XLSX edit only: boolean replacement.' },
      output: { type: 'string', description: 'Edit: new path with the same extension in an existing workspace directory.' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
    async execute(args, exec) {
      const { agent, signal } = exec;
      const ensureAllowed = () => {
        signal?.throwIfAborted();
        if (!allowed({ agent })) refuse('an ordinary workspace conversation is required.');
      };
      ensureAllowed();
      const { fs } = ctx;
      const cwd = agent.session.header?.cwd;
      if (!cwd) refuse('open a workspace first.');
      const opts = { cwd, signal };
      const root = await fs.resolve(cwd, { signal });
      const xlsx = typeof args.path === 'string' && /\.xlsx$/i.test(args.path);
      const docx = typeof args.path === 'string' && /\.docx$/i.test(args.path);
      const pptx = typeof args.path === 'string' && /\.pptx$/i.test(args.path);
      if (pptx && args.action !== 'inspect') refuse('PowerPoint currently supports inspection only.');
      const extension = xlsx ? '.xlsx' : docx ? '.docx' : pptx ? '.pptx' : '.ipynb';
      const source = await targetInWorkspace(fs, root, args.path, opts, extension);
      const before = await fs.stat(source, signal);
      if (before?.type !== 'file') refuse('the source is no longer a regular file.');
      const bytes = await fs.readBytes(source, signal, xlsx ? MAX_XLSX_BYTES : docx ? MAX_DOCX_BYTES : pptx ? MAX_PPTX_BYTES : MAX_NOTEBOOK_BYTES);
      const checkSource = async () => {
        const current = await targetInWorkspace(fs, root, args.path, opts, extension);
        if (current.targetKey !== source.targetKey || (await fs.stat(source, signal))?.version !== before.version) {
          refuse('source changed while reading; inspect the current version first.');
        }
      };
      await checkSource();
      ensureAllowed();
      if ((xlsx || docx || pptx) && args.action === 'inspect') {
        const result = await (docx ? readWord : pptx ? readSlides : readWorkbook)(bytes, args, signal);
        ensureAllowed();
        await checkSource();
        ensureAllowed();
        return result;
      }
      if (args.action === 'inspect') return inspectNotebook(bytes, args);
      if (args.action !== 'edit_copy') refuse('unknown action.');
      const checkWritePolicy = () => {
        ensureAllowed();
        const policy = ctx.get('sandboxPolicy')?.resolve({ session: agent.session });
        if (fs.sandboxMode === undefined || !['workspace-write', 'danger-full-access'].includes(policy?.mode)) {
          refuse('the workspace file policy does not allow editing.');
        }
      };
      checkWritePolicy();
      const dest = await targetInWorkspace(fs, root, args.output, opts, extension, true);
      if (xlsx || docx) {
        let result;
        if (docx) {
          result = await writeWord(bytes, args, signal);
        } else {
          const values = [args.textValue, args.numberValue, args.booleanValue].filter((value) => value !== undefined);
          if (values.length !== 1) refuse('specify exactly one XLSX replacement value.');
          result = await writeWorkbook(bytes, { ...args, value: values[0] }, signal);
        }
        await publishWorkbook(fs.processPath(root), args.output, result, async () => {
          await checkSource();
          const current = await targetInWorkspace(fs, root, args.output, opts, extension, true);
          if (current.targetKey !== dest.targetKey) refuse('the destination changed during editing.');
          checkWritePolicy();
        }, signal);
        const placed = await fs.stat(dest).catch(() => undefined);
        if (placed?.type === 'file') ctx.emit('fs/observed', dest, { kind: 'present', version: placed.version }, exec);
        return { path: fs.processPath(dest), version: result.version, address: args.address,
          ...(xlsx ? { recalculated: false, formulaCachesMayBeStale: true } : {}) };
      }
      const result = editNotebook(bytes, args);
      await checkSource();
      checkWritePolicy();
      // Even a full-access session uses the backend's workspace boundary for
      // this narrow tool. Do not inherit extra writable roots for publication.
      const fence = { mode: 'workspace-write', workspaceRoot: cwd, sessionId: agent.session.id };
      const outcome = await fs.writeText(dest, result.text, { kind: 'createIfAbsent' }, signal, fence);
      ctx.emit('fs/observed', dest, { kind: 'present', version: outcome.version }, exec);
      return { path: fs.processPath(dest), version: result.version, address: args.address, clearedCodeOutput: result.clearedCodeOutput };
    },
  });
}

export default class WorkspaceDocuments {
  static inject = ['fs', 'tools'];

  constructor(ctx) {
    const team = new TeamIndex(() => teamFile(process.env.DSH_HOME || os.homedir()));
    const allowed = ({ agent }) => {
      const session = agent?.session;
      if (!session?.header?.cwd || session.header.origin === 'subagent' || session.header.delegationDepth > 0) return false;
      const { known, owner } = team.resolveOwner(session.id);
      return known && !owner;
    };
    ctx.effect(() => ctx.tools.register(documentTool(ctx, allowed), { when: allowed }), 'workspace documents');
  }
}
