import { createHash } from 'node:crypto';
import { createScanner, parseTree, SyntaxKind } from 'jsonc-parser';

export const MAX_NOTEBOOK_BYTES = 4 * 1024 * 1024;
const MAX_CELLS = 2048;
const MAX_PAGE = 8;
const MAX_PREVIEW_CHARS = 2048;
const MAX_REPLACEMENT_BYTES = 64 * 1024;
const ID = /^[A-Za-z0-9_-]{1,64}$/;
const TYPES = new Set(['markdown', 'code', 'raw']);
const fail = (message) => { throw new Error(`Notebook: ${message}`); };
const digest = (bytes) => createHash('sha256').update(bytes).digest('hex');

function fields(node) {
  if (node?.type !== 'object') fail('expected a JSON object.');
  const result = new Map();
  for (const { children: [key, value] } of node.children) {
    if (result.has(key.value)) fail('duplicate JSON member.');
    result.set(key.value, value);
  }
  return result;
}

function sourceText(source) {
  if (source?.type === 'string') return source.value;
  if (source?.type === 'array' && source.children.every((part) => part.type === 'string')) {
    return source.children.map((part) => part.value).join('');
  }
  return fail('invalid cell source.');
}

function openNotebook(bytes) {
  if (bytes.length > MAX_NOTEBOOK_BYTES) fail('file exceeds the 4 MiB local editing limit.');
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
  } catch {
    fail('invalid UTF-8.');
  }
  // Bound tree allocation as well as file bytes: tiny JSON tokens can expand
  // into many JS objects, and recursive parsing must have a depth ceiling.
  const scanner = createScanner(text, true);
  let tokens = 0;
  let depth = 0;
  for (let token = scanner.scan(); token !== SyntaxKind.EOF; token = scanner.scan()) {
    if (++tokens > 100_000) fail('JSON token limit exceeded.');
    if (token === SyntaxKind.OpenBraceToken || token === SyntaxKind.OpenBracketToken) {
      if (++depth > 64) fail('JSON depth limit exceeded.');
    } else if (token === SyntaxKind.CloseBraceToken || token === SyntaxKind.CloseBracketToken) {
      if (--depth < 0) fail('unbalanced JSON.');
    }
  }
  const errors = [];
  // jsonc-parser is tolerant of some nonstandard whitespace; native JSON
  // validation keeps the emitted copy within the Jupyter JSON format.
  try { JSON.parse(text); } catch { fail('invalid notebook JSON.'); }
  const root = parseTree(text, errors, { disallowComments: true, allowTrailingComma: false });
  if (!root || errors.length) fail('invalid notebook JSON.');
  const document = fields(root);
  const minor = document.get('nbformat_minor')?.value;
  if (document.get('nbformat')?.value !== 4 || !Number.isSafeInteger(minor) || minor < 0
    || document.get('metadata')?.type !== 'object' || document.get('cells')?.type !== 'array') {
    fail('expected a Jupyter nbformat 4 notebook.');
  }
  const entries = document.get('cells').children;
  if (entries.length > MAX_CELLS) fail('file exceeds the 2048-cell local editing limit.');
  const addresses = new Set();
  const cells = entries.map((entry, index) => {
    const cell = fields(entry);
    const type = cell.get('cell_type')?.value;
    const id = cell.get('id');
    const source = cell.get('source');
    const outputs = cell.get('outputs');
    const count = cell.get('execution_count');
    if (!TYPES.has(type) || cell.get('metadata')?.type !== 'object') fail('unsupported cell type or missing metadata.');
    if (id ? id.type !== 'string' || !ID.test(id.value) : minor >= 5) fail('missing or invalid cell ID.');
    const address = id ? `id:${id.value}` : `index:${index}`;
    if (addresses.has(address)) fail('duplicate cell ID.');
    addresses.add(address);
    if (type === 'code' && (outputs?.type !== 'array' || !(count?.type === 'null' ||
      (count?.type === 'number' && Number.isSafeInteger(count.value) && count.value >= 0)))) fail('invalid code-cell output fields.');
    return { address, index, type, source, value: sourceText(source), outputs, count };
  });
  return { text, version: digest(bytes), cells };
}

function clipped(text, offset) {
  const end = Math.min(offset + MAX_PREVIEW_CHARS, text.length);
  const next = end < text.length && /[\uD800-\uDBFF]/.test(text[end - 1]) ? end - 1 : end;
  return { source: text.slice(offset, next), sourceTruncated: next < text.length,
    ...(next < text.length ? { nextSourceOffset: next } : {}) };
}

export function inspectNotebook(bytes, { address, offset = 0, limit = 4, sourceOffset = 0 } = {}) {
  if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(limit) || limit < 1 || limit > MAX_PAGE) {
    fail('offset must be a non-negative integer and limit must be 1–8.');
  }
  if (!Number.isSafeInteger(sourceOffset) || sourceOffset < 0 || (sourceOffset > 0 && address === undefined)) {
    fail('use a non-negative source offset with one cell address.');
  }
  const { version, cells } = openNotebook(bytes);
  const page = address === undefined ? cells.slice(offset, offset + limit) : cells.filter((cell) => cell.address === address);
  if (address !== undefined && !page.length) fail('no cell at that address.');
  if (sourceOffset > 0 && (sourceOffset >= page[0].value.length || /[\uDC00-\uDFFF]/.test(page[0].value[sourceOffset]))) {
    fail('invalid source offset; use nextSourceOffset from the preceding read.');
  }
  const nextOffset = address === undefined && offset + page.length < cells.length ? offset + page.length : null;
  return { version, total: cells.length, nextOffset, cells: page.map(({ address, index, type, value, outputs }) => ({
    address, index, type, ...clipped(value, sourceOffset), outputCount: outputs?.children?.length ?? 0,
  })) };
}

export function editNotebook(bytes, { version, address, source }) {
  if (typeof version !== 'string' || !/^[a-f0-9]{64}$/.test(version)) fail('the source SHA-256 version is required.');
  if (typeof source !== 'string' || Buffer.byteLength(source, 'utf8') > MAX_REPLACEMENT_BYTES) fail('source must be text up to 64 KiB.');
  const notebook = openNotebook(bytes);
  if (notebook.version !== version) fail('source changed; inspect the current version first.');
  const cell = notebook.cells.find((entry) => entry.address === address);
  if (!cell) fail('no cell at that address.');
  if (cell.value === source) fail('cell source is unchanged.');
  // Patch source spans rather than reserializing the notebook: unknown fields, large
  // JSON numbers, notebook metadata, attachments, and other outputs keep their exact bytes.
  const changes = [[cell.source, JSON.stringify(source)]];
  if (cell.type === 'code') changes.push([cell.outputs, '[]'], [cell.count, 'null']);
  let text = notebook.text;
  for (const [{ offset, length }, value] of changes.sort(([a], [b]) => b.offset - a.offset)) {
    text = text.slice(0, offset) + value + text.slice(offset + length);
  }
  const result = Buffer.from(text, 'utf8');
  if (result.length > MAX_NOTEBOOK_BYTES) fail('edited copy would exceed the 4 MiB local editing limit.');
  return { text, version: digest(result), clearedCodeOutput: cell.type === 'code' };
}
