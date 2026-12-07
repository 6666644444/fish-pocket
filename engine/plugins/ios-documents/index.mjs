import os from 'node:os';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { TeamIndex, teamFile } from '../../runtime/bot-compatibility.mjs';
import { editNotebook, inspectNotebook, MAX_NOTEBOOK_BYTES } from './notebook.mjs';
import { inspectXlsx, MAX_XLSX_BYTES } from './xlsx.mjs';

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

export function documentTool(ctx, allowed, readWorkbook = inspectXlsx) {
  return defineTool({
    name: 'workspace_document',
    deferLoading: true,
    description: 'Inspect a Jupyter .ipynb by cell address or page, or edit one cell source into a new .ipynb copy. Inspect an .xlsx by listing worksheets or reading up to 32 cells by exact sheet name and A1 range; formulas are never recalculated. Uses workspace-relative file paths. Does not execute cells, open links, or expose stored outputs or attachments. A code edit clears that cell’s old execution count and outputs.',
    parameters: {
      action: { type: 'string', enum: ['inspect', 'edit_copy'], required: true },
      path: { type: 'string', required: true, description: 'Source .ipynb or .xlsx, relative to the session workspace.' },
      offset: { type: 'number', description: 'Inspect: zero-based first cell in a page.' },
      limit: { type: 'number', description: 'Inspect: page size (1–8, default 4).' },
      address: { type: 'string', description: 'Inspect a single cell, read an XLSX A1 range, or edit this exact notebook cell address from inspect.' },
      sheet: { type: 'string', description: 'XLSX only: exact worksheet name, used together with an A1 address.' },
      sourceOffset: { type: 'number', description: 'Inspect a single cell: continue from its previous nextSourceOffset.' },
      version: { type: 'string', description: 'Edit: source SHA-256 from inspect.' },
      source: { type: 'string', description: 'Edit: full replacement text for this cell.' },
      output: { type: 'string', description: 'Edit: new .ipynb path in an existing workspace directory.' },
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
      if (xlsx && args.action !== 'inspect') refuse('XLSX currently supports inspection only.');
      const extension = xlsx ? '.xlsx' : '.ipynb';
      const source = await targetInWorkspace(fs, root, args.path, opts, extension);
      const before = await fs.stat(source, signal);
      if (before?.type !== 'file') refuse('the source is no longer a regular file.');
      const bytes = await fs.readBytes(source, signal, xlsx ? MAX_XLSX_BYTES : MAX_NOTEBOOK_BYTES);
      const checkSource = async () => {
        const current = await targetInWorkspace(fs, root, args.path, opts, extension);
        if (current.targetKey !== source.targetKey || (await fs.stat(source, signal))?.version !== before.version) {
          refuse('source changed while reading; inspect the current version first.');
        }
      };
      await checkSource();
      ensureAllowed();
      if (xlsx) {
        const result = await readWorkbook(bytes, args, signal);
        ensureAllowed();
        await checkSource();
        ensureAllowed();
        return result;
      }
      if (args.action === 'inspect') return inspectNotebook(bytes, args);
      if (args.action !== 'edit_copy') refuse('unknown action.');
      const result = editNotebook(bytes, args);
      const dest = await targetInWorkspace(fs, root, args.output, opts, extension, true);
      await checkSource();
      ensureAllowed();
      const policy = ctx.get('sandboxPolicy')?.resolve({ session: agent.session });
      // If this composition cannot enforce the session's file policy, keep inspection available.
      if (fs.sandboxMode === undefined || !policy || policy.mode === 'read-only') refuse('the workspace file policy does not allow editing.');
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
