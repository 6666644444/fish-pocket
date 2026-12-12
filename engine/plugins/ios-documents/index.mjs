import os from 'node:os';
import path from 'node:path';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { capabilities, currentImageRoute, invoke } from '../ios-native/binding.mjs';
import { MAX_PDF_BYTES } from '../learning/pdf.mjs';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { TeamIndex, teamFile } from '../../runtime/bot-compatibility.mjs';
import { editNotebook, inspectNotebook, MAX_NOTEBOOK_BYTES } from './notebook.mjs';
import { editXlsx, inspectXlsx, publishXlsx, MAX_XLSX_BYTES } from './xlsx.mjs';

import { editDocx, inspectDocx, MAX_DOCX_BYTES } from './docx.mjs';

import { editPptx, inspectPptx, MAX_PPTX_BYTES } from './pptx.mjs';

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

export function documentTool(ctx, allowed, readWorkbook = inspectXlsx, writeWorkbook = editXlsx, publishWorkbook = publishXlsx, readWord = inspectDocx, writeWord = editDocx, readSlides = inspectPptx, writeSlides = editPptx) {
  const pdfAvailable = capabilities()?.vision?.includes('pdf-page');
  return defineTool({
    name: 'workspace_document',
    deferLoading: true,
    description: 'Inspect a Jupyter .ipynb by cell address or page, or edit one cell source into a new .ipynb copy. Inspect an .xlsx by listing worksheets or reading up to 32 cells by exact sheet name and A1 range, or edit one existing literal cell into a new .xlsx copy. Formula caches, when present, are stored values of unknown freshness. Formulas are never recalculated. Inspect Word .docx body paragraphs by p:index or PowerPoint .pptx slide text by slide:index, or by page. Replace one exact text match in the addressed paragraph or slide into a new copy. Uses workspace-relative paths. Does not execute cells, open links, or expose stored outputs or attachments. A code edit clears that cell’s old execution count and outputs.' + (pdfAvailable ? ' For PDF, render_pdf makes a PNG or JPEG attachment of one one-based page locally. Omit sheet and address.' : ''),
    parameters: {
      action: { type: 'string', enum: pdfAvailable ? ['inspect', 'edit_copy', 'render_pdf'] : ['inspect', 'edit_copy'], required: true },
      path: { type: 'string', required: true, description: 'Source .ipynb, .xlsx, .docx or .pptx, relative to the session workspace.' + (pdfAvailable ? ' .pdf for render_pdf.' : '') },
      ...(pdfAvailable ? {
        page: { type: 'integer', description: 'render_pdf: one-based page number.' },
        dpi: { type: 'integer', description: 'render_pdf: 36–300 DPI, default 144.' },
        format: { type: 'string', enum: ['png', 'jpeg'], description: 'render_pdf: PNG (default) or JPEG.' },
      } : {}),
      offset: { type: 'number', description: 'Inspect: zero-based first cell or Word paragraph or PowerPoint slide in a page.' },
      limit: { type: 'number', description: 'Inspect: page size (1–8, default 4).' },
      address: { type: 'string', description: 'Exact cell, XLSX A1 range, p:index or slide:index from inspect.' },
      sheet: { type: 'string', description: 'XLSX only: exact worksheet name, used together with an A1 address for read or edit.' },
      sourceOffset: { type: 'number', description: 'Inspect a single cell: continue from its previous nextSourceOffset (Notebook, Word or PowerPoint).' },
      version: { type: 'string', description: 'Edit: source SHA-256 from inspect.' },
      source: { type: 'string', description: 'Edit: Notebook cell source or Word/PowerPoint replacement text.' },
      expectedText: { type: 'string', description: 'Word/PowerPoint edit: exact current text occurring once at the address and within one paragraph.' },
      textValue: { type: 'string', description: 'XLSX edit only: literal replacement text, even if it starts with =.' },
      numberValue: { type: 'number', description: 'XLSX edit only: numeric replacement.' },
      booleanValue: { type: 'boolean', description: 'XLSX edit only: boolean replacement.' },
      output: { type: 'string', description: 'Edit: new path with the same extension in an existing workspace directory.' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => {
      if (!value.image) return [{ type: 'text', text: JSON.stringify(value) }];
      const { image, ...details } = value;
      return [{ type: 'text', text: JSON.stringify(details) }, { type: 'image', attachment: image }];
    } },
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
      const renderPdf = args.action === 'render_pdf';
      if (renderPdf && !pdfAvailable) refuse('PDF page rendering requires the iOS renderer.');
      if (renderPdf && (args.sheet !== undefined || args.address !== undefined)) refuse('PDF page rendering takes page, not sheet or address.');
      if (renderPdf) {
        const route = await currentImageRoute(ctx, exec);
        if (!route?.supportsImages) refuse('the current model does not accept images. Use PDF text extraction or select a model with image input.');
        ensureAllowed();
      }
      const extension = renderPdf ? '.pdf' : xlsx ? '.xlsx' : docx ? '.docx' : pptx ? '.pptx' : '.ipynb';
      const source = await targetInWorkspace(fs, root, args.path, opts, extension);
      const before = await fs.stat(source, signal);
      if (before?.type !== 'file') refuse('the source is no longer a regular file.');
      const bytes = await fs.readBytes(source, signal, renderPdf ? MAX_PDF_BYTES : xlsx ? MAX_XLSX_BYTES : docx ? MAX_DOCX_BYTES : pptx ? MAX_PPTX_BYTES : MAX_NOTEBOOK_BYTES);
      const checkSource = async () => {
        const current = await targetInWorkspace(fs, root, args.path, opts, extension);
        if (current.targetKey !== source.targetKey || (await fs.stat(source, signal))?.version !== before.version) {
          refuse('source changed while reading; inspect the current version first.');
        }
      };
      await checkSource();
      ensureAllowed();
      if (renderPdf) {
        const attachments = ctx.get('attachments');
        if (!attachments) refuse('no attachment store is available.');
        const { page, dpi = 144, format = 'png' } = args;
        if (!Number.isSafeInteger(page) || page < 1 || page > 2_147_483_647 ||
            !Number.isSafeInteger(dpi) || dpi < 36 || dpi > 300 || !['png', 'jpeg'].includes(format)) {
          refuse('use a positive integer page, 36–300 DPI, and png or jpeg.');
        }
        const scratch = await mkdtemp(path.join(os.tmpdir(), 'firefly-pdf-page-'));
        try {
          const input = path.join(scratch, 'input.pdf');
          await writeFile(input, bytes, { flag: 'wx', mode: 0o600, signal });
          ensureAllowed();
          const result = await invoke('vision', 'pdf-page', { path: input, page, dpi, format }, 'workspace-document');
          ensureAllowed();
          await checkSource();
          ensureAllowed();
          const { data, mediaType, width, height } = result;
          const expectedType = format === 'jpeg' ? 'image/jpeg' : 'image/png';
          if (mediaType !== expectedType || typeof data !== 'string') refuse('renderer did not return the requested image format.');
          const image = await attachments.saveImage({ data: Buffer.from(data, 'base64'),
            mediaType, name: 'page-' + page + (format === 'jpeg' ? '.jpg' : '.png') });
          ensureAllowed();
          return { page, dpi, width, height, mediaType: image.mediaType, image };
        } finally {
          await rm(scratch, { recursive: true, force: true });
        }
      }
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
      if (xlsx || docx || pptx) {
        let result;
        if (docx || pptx) {
          result = await (docx ? writeWord : writeSlides)(bytes, args, signal);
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

// Only a read-only PDF surface for a live private learner turn. Never expose
// workspace_document's editing operations to a Bot.
export function botPdfTool(ctx, admitted) {
  if (!capabilities()?.vision?.includes('pdf-page')) return null;
  return defineTool({
    name: 'render_pdf_page',
    deferLoading: true,
    description: 'Render one PDF page as an image for this private conversation. Requires image input. For text-only models use text extraction instead.',
    parameters: {
      path: { type: 'string', required: true, description: 'PDF path relative to this workspace.' },
      page: { type: 'integer', required: true, description: 'One-based page number.' },
      dpi: { type: 'integer', description: '36–300, default 144.' },
      format: { type: 'string', enum: ['png', 'jpeg'] },
    },
    output: { schema: { type: 'json' }, render: (_args, { image, ...details }) =>
      [{ type: 'text', text: JSON.stringify(details) }, { type: 'image', attachment: image }] },
    async execute({ path, page, dpi, format }, exec) {
      const owner = admitted(exec.agent);
      if (!owner) refuse('a current private user turn is required.');
      const cwd = exec.agent.session.header.cwd;
      const renderer = documentTool(ctx, () => admitted(exec.agent) === owner && exec.agent.session.header.cwd === cwd);
      return renderer.execute({ action: 'render_pdf', path, page, ...(dpi != null && { dpi }),
        ...(format && { format }) }, exec);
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
