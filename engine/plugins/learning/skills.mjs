// The user's own skills, kept where DSH already looks for them: `$DSH_HOME/skills`, the
// `user-dsh` root of @deepseek-ai/dsh-skill-filesystem. A skill is a folder `<name>/` with
// a `SKILL.md` whose YAML frontmatter has `name` and `description` (optionally `whenToUse`);
// DSH watches that root, so a skill added, edited or removed here reaches the next turn of
// every session without a restart. Nothing here is a second skill system.
//
// The folder is one level below `$DSH_HOME`, so the engine's recovery never takes these
// files for settings (runtime/recovery.mjs only looks at files directly in `$DSH_HOME` and
// `profiles/web`).
//
// What this module changes: only skills it wrote itself, marked in the frontmatter with
// `metadata: { created-by: dsh-learning }`. Skills that were already there (written by the
// agent, copied in by hand) are listed and can be read, but are never rewritten or
// deleted from here. Names starting with `learning-` are kept for the app's own modes.
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { isSkillName } from '@deepseek-ai/dsh-skill';
import { isAlias, isScalar, parseDocument } from 'yaml';
import { LearningError } from './store.mjs';
import { skillCandidateAuthority } from '../../runtime/skill-candidate-auth.mjs';

export const MARK_KEY = 'created-by';
export const MARK_VALUE = 'dsh-learning';
export const RESERVED_PREFIX = 'learning-';
/** `description` stops at 500 because dsh-tool-skill cuts catalog descriptions there. */
export const SKILL_LIMITS = { name: 64, description: 500, whenToUse: 1_024, body: 100_000 };

/** The `user-dsh` skill root under `$DSH_HOME`. */
export function skillsDir(home = process.env.DSH_HOME) {
  if (!home) throw new LearningError('unavailable', 'DSH_HOME is not set');
  return path.join(home, 'skills');
}

const codepoints = (value) => [...value].length;

/**
 * Split a SKILL.md into its frontmatter and its body, the way dsh-skill-filesystem
 * delimits them (a first line `---`, then the next line that is exactly `---`).
 * Read only direct scalar fields. An alias or a nested key does not grant
 * Learning permission to modify someone else's skill.
 * @returns {{ meta: Record<string,string>, managed: boolean, body: string } | undefined}
 *   undefined when there is no frontmatter.
 */
export function parseSkill(text) {
  const lines = text.split('\n').map((line) => line.replace(/\r$/, ''));
  if (lines[0] !== '---') return undefined;
  const end = lines.indexOf('---', 1);
  if (end < 0) return undefined;
  const doc = parseDocument(lines.slice(1, end).join('\n'));
  if (doc.errors.length) return undefined;
  const meta = {};
  for (const key of ['name', 'description', 'whenToUse']) {
    const node = doc.getIn([key], true);
    if (isScalar(node) && typeof node.value === 'string') meta[key] = node.value.trim();
  }
  const metadata = doc.getIn(['metadata'], true);
  const marker = doc.getIn(['metadata', MARK_KEY], true);
  const managed = !isAlias(metadata) && isScalar(marker) && marker.value === MARK_VALUE;
  return { meta, managed, body: lines.slice(end + 1).join('\n').replace(/^\n+/, '') };
}

/** The SKILL.md this module writes. Values are JSON strings, which YAML reads as double-quoted scalars. */
export function renderSkill({ name, description, whenToUse, body }) {
  const head = ['---', `name: ${name}`, `description: ${JSON.stringify(description)}`];
  if (whenToUse) head.push(`whenToUse: ${JSON.stringify(whenToUse)}`);
  head.push('metadata:', `  ${MARK_KEY}: ${MARK_VALUE}`, '---', '');
  return `${head.join('\n')}\n${body.replace(/\s+$/, '')}\n`;
}

function field(value, key, max, { required = true, line = false } = {}) {
  if (value === undefined || value === null || value === '') {
    if (required) throw new LearningError('invalid', `${key} is empty`);
    return undefined;
  }
  if (typeof value !== 'string') throw new LearningError('invalid', `${key} must be a string`);
  const trimmed = line ? value.replace(/\s+/g, ' ').trim() : value;
  if (required && !trimmed.trim()) throw new LearningError('invalid', `${key} is empty`);
  if (codepoints(trimmed) > max) throw new LearningError('invalid', `${key} is longer than ${max} characters`);
  return trimmed || undefined;
}

function checkName(name, { creating = false } = {}) {
  if (typeof name !== 'string' || !isSkillName(name) || codepoints(name) > SKILL_LIMITS.name) {
    throw new LearningError('invalid', 'name must be kebab-case: lowercase letters, digits and single hyphens');
  }
  if (creating && name.startsWith(RESERVED_PREFIX)) {
    throw new LearningError('invalid', `names starting with "${RESERVED_PREFIX}" are kept for the app's learning modes`);
  }
  return name;
}

/** Write `text` to `file` whole: a temporary file beside it, then a rename. */
function writeWhole(file, text, beforeRename) {
  const temp = `${file}.${process.pid}.${Date.now()}.tmp`;
  fs.writeFileSync(temp, text, { mode: 0o600, flag: 'wx' });
  try {
    beforeRename?.(fs.lstatSync(temp));
    fs.renameSync(temp, file);
  } catch (error) {
    fs.rmSync(temp, { force: true });
    throw error;
  }
}

function entryAt(file) {
  try { return fs.lstatSync(file); } catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
}

export function skillInput({ name, description, whenToUse, body }) {
  checkName(name, { creating: true });
  return {
    name,
    description: field(description, 'description', SKILL_LIMITS.description, { line: true }),
    whenToUse: field(whenToUse, 'whenToUse', SKILL_LIMITS.whenToUse, { required: false, line: true }),
    body: field(body, 'body', SKILL_LIMITS.body),
  };
}

const candidateHash = (bytes) => createHash('sha256').update(bytes).digest('hex');
const fileIdentity = (entry) => JSON.stringify([entry.dev, entry.ino, entry.birthtimeMs]);
const CANDIDATE_FILE = /^([a-f0-9]{64})\.json$/;
const MAX_CANDIDATE_RECORDS = 128;

// Internal host API. Do not register approval as a model tool or a general HTTP route.
// Staging is outside the DSH skill catalog; only a reviewed exact version may enter it.
export class SkillCandidates {
  constructor(skills, authority = skillCandidateAuthority()) {
    this.skills = skills;
    this.authority = authority;
    this.dir = path.join(path.dirname(skills.dir), 'firefly-skill-candidates');
  }

  #file(digest, create = false) {
    if (typeof digest !== 'string' || !/^[a-f0-9]{64}$/.test(digest)) throw new LearningError('invalid', 'invalid candidate hash');
    const root = entryAt(this.dir);
    if (root && !root.isDirectory()) throw new LearningError('conflict', 'the candidate root is not a regular directory');
    if (create && !root) fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    return path.join(this.dir, `${digest}.json`);
  }

  stage(input, provenance) {
    const skill = skillInput(input);
    const payload = JSON.stringify({ version: 1, skill, ...(provenance ? { provenance } : {}) });
    let bytes;
    try { bytes = this.authority ? this.authority.seal(payload) : payload; }
    catch { throw new LearningError('unavailable', 'skill candidate signing is unavailable'); }
    const digest = candidateHash(bytes);
    const file = this.#file(digest, true);
    if (entryAt(file)) return this.preview(digest);
    // Review notices and receipts key off the original record digest. Look up
    // equivalent content without replacing that record or changing its hash.
    const proposedFile = renderSkill(skill);
    // Count unresolved and published records as well; never silently evict
    // a draft or discard the only receipt supporting a rollback.
    let count = 0;
    const dir = fs.opendirSync(this.dir);
    try {
      for (let entry; (entry = dir.readSync());) {
        const match = CANDIDATE_FILE.exec(entry.name);
        if (!match) continue;
        if (++count > MAX_CANDIDATE_RECORDS) break;
        if (!entry.isFile()) continue;
        let existing;
        try { existing = this.preview(match[1]); }
        catch (error) {
          // Corrupt records still count and remain visible in the review inbox.
          if (error instanceof LearningError || error?.code === 'ENOENT') continue;
          throw error;
        }
        if (existing.proposedFile === proposedFile) return existing;
      }
    } finally {
      dir.closeSync();
    }
    if (count >= MAX_CANDIDATE_RECORDS) throw new LearningError('conflict', 'the candidate inbox is full');
    writeWhole(file, bytes);
    return this.preview(digest);
  }

  preview(digest) {
    const file = this.#file(digest);
    const entry = entryAt(file);
    if (!entry) throw new LearningError('not-found', 'candidate does not exist');
    if (!entry.isFile() || entry.size > 1024 * 1024) throw new LearningError('conflict', 'invalid candidate file');
    const bytes = fs.readFileSync(file);
    if (candidateHash(bytes) !== digest) throw new LearningError('conflict', 'candidate changed after it was staged');
    let record;
    try { record = JSON.parse(bytes); } catch { throw new LearningError('invalid', 'invalid candidate record'); }
    if (this.authority) {
      const payload = this.authority.open(record);
      if (!payload) throw new LearningError('conflict', 'skill candidate origin is not verified');
      try { record = JSON.parse(payload); } catch { throw new LearningError('invalid', 'invalid signed skill candidate'); }
    }
    if (record?.version !== 1 || !record.skill) throw new LearningError('invalid', 'unsupported candidate version');
    const skill = skillInput(record.skill);
    return { digest, skill, proposedFile: renderSkill(skill) };
  }

  // A bounded native inbox can request the exact preview separately. Keep
  // opaque or inconsistent records visible without treating them as approvals.
  list({ after, limit = 20 } = {}) {
    if (after !== undefined) this.#file(after);
    if (!Number.isSafeInteger(limit) || limit < 1 || limit > 50) {
      throw new LearningError('invalid', 'candidate page limit must be between 1 and 50');
    }
    const root = entryAt(this.dir);
    if (!root) return { items: [], next: null };
    if (!root.isDirectory()) throw new LearningError('conflict', 'the candidate root is not a regular directory');
    const hashes = fs.readdirSync(this.dir).flatMap((name) => {
      const digest = CANDIDATE_FILE.exec(name)?.[1];
      return digest && (after === undefined || digest > after) ? [digest] : [];
    }).sort();
    return {
      items: hashes.slice(0, limit).map((digest) => {
        try {
          const { skill, proposedFile } = this.preview(digest);
          const receipt = `${this.#file(digest)}.published`;
          const entry = entryAt(receipt);
          let status = 'pending';
          if (entry) {
            const matches = entry.isFile() && entry.size <= 256 &&
              this.skills.matchesPublication(skill.name, candidateHash(proposedFile), fs.readFileSync(receipt, 'utf8'));
            status = matches ? 'published' : 'needs-attention';
          }
          return { digest, name: skill.name, description: skill.description, status };
        } catch (error) {
          if (!(error instanceof LearningError) && error?.code !== 'ENOENT') throw error;
          return { digest, status: 'needs-attention' };
        }
      }),
      next: hashes.length > limit ? hashes[limit - 1] : null,
    };
  }

  approve(digest) {
    const { skill } = this.preview(digest);
    const receipt = `${this.#file(digest)}.published`;
    if (entryAt(receipt)) throw new LearningError('conflict', 'this candidate already has a publication receipt');
    // Record the identity of the prepared file before it becomes visible to DSH.
    // An interruption before rename cannot authorize rollback of a different file.
    let preparedIdentity;
    const published = this.skills.create(skill, {
      beforePublish(entry) {
        preparedIdentity = fileIdentity(entry);
        writeWhole(receipt, preparedIdentity);
      },
      afterAbortedPublication() {
        const entry = entryAt(receipt);
        if (preparedIdentity && entry?.isFile() && entry.size <= 256 &&
          fs.readFileSync(receipt, 'utf8') === preparedIdentity) fs.unlinkSync(receipt);
      },
    });
    return { digest, published };
  }

  reject(digest) {
    this.preview(digest);
    if (entryAt(`${this.#file(digest)}.published`)) throw new LearningError('conflict', 'roll back the published candidate first');
    fs.unlinkSync(this.#file(digest));
    return { rejected: true };
  }

  rollback(digest) {
    const { skill, proposedFile } = this.preview(digest);
    const receipt = `${this.#file(digest)}.published`;
    const entry = entryAt(receipt);
    if (!entry?.isFile() || entry.size > 256) throw new LearningError('conflict', 'missing publication receipt');
    const result = this.skills.delete({ name: skill.name, expectedHash: candidateHash(proposedFile),
      expectedIdentity: fs.readFileSync(receipt, 'utf8') });
    fs.unlinkSync(receipt);
    return result;
  }
}

export class SkillFiles {
  /** @param {string} dir - the skill root (`skillsDir()`); tests use a temporary folder. */
  constructor(dir) {
    this.dir = dir;
  }

  #root() {
    const entry = entryAt(this.dir);
    if (entry && !entry.isDirectory()) throw new LearningError('conflict', 'the skill root is not a regular directory');
    return entry;
  }

  /** Where `name` lives now. Links and special files reserve names but are never opened. */
  #locate(name) {
    if (!this.#root()) return undefined;
    const folder = path.join(this.dir, name);
    const folderEntry = entryAt(folder);
    if (folderEntry && !folderEntry.isDirectory()) return { kind: 'other' };
    if (folderEntry) {
      const bundle = path.join(folder, 'SKILL.md');
      const bundleEntry = entryAt(bundle);
      if (bundleEntry) return bundleEntry.isFile() ? { kind: 'bundle', file: bundle } : { kind: 'other' };
    }
    const flat = path.join(this.dir, `${name}.md`);
    const flatEntry = entryAt(flat);
    if (flatEntry) return flatEntry.isFile() ? { kind: 'file', file: flat } : { kind: 'other' };
    if (folderEntry) return { kind: 'other' };
    return undefined;
  }

  #summary(name, kind, file) {
    let parsed;
    try { parsed = parseSkill(fs.readFileSync(file, 'utf8')); } catch { parsed = undefined; }
    const meta = parsed?.meta ?? {};
    return {
      name,
      kind,
      description: typeof meta.description === 'string' ? meta.description : '',
      whenToUse: typeof meta.whenToUse === 'string' && meta.whenToUse ? meta.whenToUse : undefined,
      managed: kind === 'bundle' && parsed?.managed === true,
      // What DSH itself needs to take the file: frontmatter with a valid name and a description.
      valid: Boolean(parsed && typeof meta.name === 'string' && isSkillName(meta.name) && meta.description),
    };
  }

  /** Every skill in the root, by name. */
  list() {
    if (!this.#root()) return [];
    let entries;
    try {
      entries = fs.readdirSync(this.dir, { withFileTypes: true });
    } catch (error) {
      if (error.code === 'ENOENT') return [];
      throw error;
    }
    const found = [];
    for (const entry of entries) {
      if (entry.name.startsWith('.')) continue;
      if (entry.isDirectory()) {
        const file = path.join(this.dir, entry.name, 'SKILL.md');
        if (entryAt(file)?.isFile()) found.push(this.#summary(entry.name, 'bundle', file));
      } else if (entry.isFile() && entry.name.endsWith('.md')) {
        found.push(this.#summary(entry.name.slice(0, -3), 'file', path.join(this.dir, entry.name)));
      }
    }
    return found.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  }

  get({ name }) {
    checkName(name);
    const at = this.#locate(name);
    if (!at || at.kind === 'other') throw new LearningError('not-found', `no skill ${name}`);
    const text = fs.readFileSync(at.file, 'utf8');
    return { ...this.#summary(name, at.kind, at.file), body: parseSkill(text)?.body ?? text };
  }

  hasName(name) {
    return Boolean(this.#locate(checkName(name, { creating: true })));
  }

  create(input, { beforePublish, afterAbortedPublication } = {}) {
    const skill = skillInput(input);
    const { name } = skill;
    if (this.#locate(name)) throw new LearningError('conflict', `a skill or file named ${name} already exists`);
    fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    const folder = path.join(this.dir, name);
    fs.mkdirSync(folder, { mode: 0o700 });
    const reservation = fileIdentity(fs.lstatSync(folder));
    try {
      writeWhole(path.join(folder, 'SKILL.md'), renderSkill(skill), beforePublish);
    } catch (error) {
      // Release only this empty reservation. If any file became visible or the
      // directory was replaced, leave both the directory and receipt alone.
      try {
        const current = entryAt(folder);
        if (current?.isDirectory() && fileIdentity(current) === reservation) {
          fs.rmdirSync(folder);
          afterAbortedPublication?.();
        }
      } catch { /* A second filesystem error must not obscure the publication failure. */ }
      throw error;
    }
    return this.get({ name });
  }

  #mine(name) {
    checkName(name);
    const at = this.#locate(name);
    if (!at || at.kind === 'other') throw new LearningError('not-found', `no skill ${name}`);
    if (!this.#summary(name, at.kind, at.file).managed) {
      throw new LearningError('conflict', `${name} was not created in Learning, so it is not changed from here`);
    }
    return at;
  }

  matchesPublication(name, expectedHash, expectedIdentity) {
    const at = this.#locate(checkName(name));
    if (at?.kind !== 'bundle') return false;
    const entry = entryAt(at.file);
    return Boolean(entry?.isFile() && entry.size <= 1024 * 1024 &&
      fileIdentity(entry) === expectedIdentity && candidateHash(fs.readFileSync(at.file)) === expectedHash);
  }

  /** Rewrite a skill this module created. Fields left out keep their value. */
  update({ name, description, whenToUse, body }) {
    const at = this.#mine(name);
    const current = this.get({ name });
    const skill = {
      name,
      description: description === undefined ? current.description
        : field(description, 'description', SKILL_LIMITS.description, { line: true }),
      whenToUse: whenToUse === undefined ? current.whenToUse
        : field(whenToUse, 'whenToUse', SKILL_LIMITS.whenToUse, { required: false, line: true }),
      body: body === undefined ? current.body : field(body, 'body', SKILL_LIMITS.body),
    };
    writeWhole(at.file, renderSkill(skill));
    return this.get({ name });
  }

  /** Delete a skill this module created: its SKILL.md and then its (now empty) folder. */
  delete({ name, expectedHash, expectedIdentity }) {
    const at = this.#mine(name);
    if (expectedIdentity !== undefined) {
      const entry = fs.lstatSync(at.file);
      if (fileIdentity(entry) !== expectedIdentity) {
        throw new LearningError('conflict', 'the published file was replaced; it was left intact');
      }
    }
    if (expectedHash !== undefined && candidateHash(fs.readFileSync(at.file)) !== expectedHash) {
      throw new LearningError('conflict', 'the skill changed after approval; it was left intact');
    }
    const folder = path.dirname(at.file);
    const others = fs.readdirSync(folder).filter((entry) => entry !== 'SKILL.md');
    if (others.length) throw new LearningError('conflict', `${name} holds other files (${others.join(', ')}), so it is left as it is`);
    fs.rmSync(at.file);
    fs.rmdirSync(folder);
    return { deleted: true };
  }
}
