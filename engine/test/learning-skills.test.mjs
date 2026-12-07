import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { FileSystemSkillProvider } from '@deepseek-ai/dsh-skill-filesystem';
import { parse as parseYaml } from 'yaml';
import Learning, { ROUTE } from '../plugins/learning/index.mjs';
import { MARK_KEY, MARK_VALUE, SKILL_LIMITS, SkillCandidates, SkillFiles, parseSkill, renderSkill, skillsDir } from '../plugins/learning/skills.mjs';
import { createSkillCandidateAuthority } from '../runtime/skill-candidate-auth.mjs';

const root = () => path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-skills-')), 'skills');

/** The frontmatter of a SKILL.md as YAML reads it (what DSH's skill-filesystem does). */
function frontmatter(file) {
  const text = fs.readFileSync(file, 'utf8');
  const lines = text.split('\n').map((line) => line.replace(/\r$/, ''));
  assert.equal(lines[0], '---');
  const end = lines.indexOf('---', 1);
  assert.ok(end > 0);
  return { data: parseYaml(lines.slice(1, end).join('\n')), body: lines.slice(end + 1).join('\n') };
}

const sample = { name: 'exam-review', description: 'Review a chapter before an exam', body: '# Exam review\n\nAsk me three questions.' };

test('a running DSH watcher discovers publication and forgets a withdrawn skill', async () => {
  const catalog = root();
  const home = path.dirname(catalog);
  const controller = new AbortController();
  let notify;
  const provider = new FileSystemSkillProvider({ get: () => undefined, logger: console }, {
    signal: controller.signal, invalidate: () => notify?.(),
  }, { dshHome: home, agentsHome: path.join(home, 'agents'), watch: true, watchUsePolling: true });
  async function afterInvalidation(mutate, predicate) {
    const deadline = new AbortController();
    const expired = delay(5_000, null, { signal: deadline.signal }).then(() => {
      throw new Error('DSH did not converge after catalog mutation');
    });
    try {
      let invalidated = new Promise(resolve => { notify = resolve; });
      mutate();
      do {
        await Promise.race([invalidated, expired]);
        invalidated = new Promise(resolve => { notify = resolve; });
      } while (!await predicate());
    } finally {
      notify = undefined;
      deadline.abort();
    }
  }
  try {
    const candidates = new SkillCandidates(new SkillFiles(catalog));
    candidates.stage({ ...sample, whenToUse: 'Before a test' });
    const skills = result => Array.isArray(result) ? result : result.candidates;
    assert.deepEqual(skills(await provider.list({})), []);
    // Match the native publication layout: content without the Learning editor's ownership mark.
    const folder = path.join(catalog, sample.name);
    const temporary = path.join(folder, '.approval-fixture');
    const published = path.join(folder, 'SKILL.md');
    await afterInvalidation(() => {
      fs.mkdirSync(folder, { recursive: true });
      fs.writeFileSync(temporary, '---\nname: exam-review\ndescription: "Review a chapter before an exam"\nwhenToUse: "Before a test"\n---\n\n' + sample.body + '\n');
      fs.linkSync(temporary, published);
      fs.unlinkSync(temporary);
    }, async () => skills(await provider.list({})).some(entry => entry.name === sample.name));
    const [entry] = skills(await provider.list({}));
    assert.equal(entry?.name, sample.name);
    assert.equal(entry.source, 'user-dsh');
    assert.equal((await provider.get(entry, {})).content, sample.body);
    assert.equal(entry.metadata, undefined);
    const attachment = path.join(folder, 'notes.txt');
    fs.writeFileSync(attachment, 'keep');
    const archived = path.join(home, 'firefly-skill-candidates', '.withdrawn-fixture');
    await afterInvalidation(() => fs.renameSync(published, archived), async () => skills(await provider.list({})).length === 0);
    assert.equal(await provider.get(entry, {}), undefined, 'the old locator cannot load a withdrawn skill');
    assert.equal(fs.readFileSync(attachment, 'utf8'), 'keep');
    assert.match(fs.readFileSync(archived, 'utf8'), /Ask me three questions/);
  } finally {
    await provider.dispose();
    fs.rmSync(home, { recursive: true, force: true });
  }
});

test('the skill root is $DSH_HOME/skills, the root DSH scans for the user', () => {
  assert.equal(skillsDir('/home/dsh/.dsh'), path.join('/home/dsh/.dsh', 'skills'));
  assert.throws(() => skillsDir(''), { kind: 'unavailable' });
});

test('no skill folder yet: an empty list, and nothing is created by looking', () => {
  const dir = root();
  assert.deepEqual(new SkillFiles(dir).list(), []);
  assert.equal(fs.existsSync(dir), false);
});

test('a new skill is <name>/SKILL.md with frontmatter DSH reads, marked as created here', () => {
  const dir = root();
  const skills = new SkillFiles(dir);
  const created = skills.create({ ...sample, whenToUse: 'Before a test' });
  assert.deepEqual(
    { name: created.name, kind: created.kind, managed: created.managed, valid: created.valid, whenToUse: created.whenToUse },
    { name: 'exam-review', kind: 'bundle', managed: true, valid: true, whenToUse: 'Before a test' },
  );
  const file = path.join(dir, 'exam-review', 'SKILL.md');
  const { data, body } = frontmatter(file);
  assert.deepEqual(data, {
    name: 'exam-review', description: 'Review a chapter before an exam', whenToUse: 'Before a test', metadata: { [MARK_KEY]: MARK_VALUE },
  });
  assert.equal(body.trim(), sample.body);
  assert.equal(created.body.trim(), sample.body);
  assert.deepEqual(fs.readdirSync(path.join(dir, 'exam-review')), ['SKILL.md']);
  assert.deepEqual(skills.list().map((s) => s.name), ['exam-review']);
});

test('awkward descriptions survive YAML: quotes, colons, #, backslashes, emoji, CJK; newlines fold', () => {
  const dir = root();
  const skills = new SkillFiles(dir);
  const description = 'Say "hi": #1 \\ path C:\\x — 复习 🙂 \'quoted\'';
  skills.create({ name: 'awkward', description: `${description}\n second line`, body: 'x' });
  const { data } = frontmatter(path.join(dir, 'awkward', 'SKILL.md'));
  assert.equal(data.description, `${description} second line`);
  assert.equal(skills.get({ name: 'awkward' }).description, `${description} second line`);
});

test('bad input is refused before anything is written', () => {
  const dir = root();
  const skills = new SkillFiles(dir);
  for (const name of ['Bad Name', 'UPPER', 'a--b', '-a', 'a-', '', 'x'.repeat(65), 'learning-mine', 42]) {
    assert.throws(() => skills.create({ ...sample, name }), { kind: 'invalid' }, String(name));
  }
  assert.throws(() => skills.create({ ...sample, description: '  ' }), { kind: 'invalid' });
  assert.throws(() => skills.create({ ...sample, description: 'x'.repeat(SKILL_LIMITS.description + 1) }), { kind: 'invalid' });
  assert.throws(() => skills.create({ ...sample, body: '' }), { kind: 'invalid' });
  assert.throws(() => skills.create({ ...sample, body: 'x'.repeat(SKILL_LIMITS.body + 1) }), { kind: 'invalid' });
  assert.equal(fs.existsSync(dir), false);
});

test('a name already taken by a folder or a flat .md is a conflict', () => {
  const dir = root();
  fs.mkdirSync(path.join(dir, 'taken-dir'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'flat.md'), '---\nname: flat\ndescription: d\n---\nbody\n');
  const skills = new SkillFiles(dir);
  assert.throws(() => skills.create({ ...sample, name: 'taken-dir' }), { kind: 'conflict' });
  assert.throws(() => skills.create({ ...sample, name: 'flat' }), { kind: 'conflict' });
});

test("skills that were already there are listed and readable, but never changed or deleted from here", () => {
  const dir = root();
  const theirs = '---\nname: agent-made\ndescription: >\n  Written by\n  the agent\n---\n\nBody of theirs.\n';
  fs.mkdirSync(path.join(dir, 'agent-made'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'agent-made', 'SKILL.md'), theirs);
  fs.writeFileSync(path.join(dir, 'flat.md'), '---\r\nname: flat\r\ndescription: "A flat one"\r\n---\r\nFlat body\r\n');
  fs.writeFileSync(path.join(dir, 'notes.txt'), 'not a skill');
  fs.mkdirSync(path.join(dir, '.hidden'));
  const skills = new SkillFiles(dir);
  assert.deepEqual(skills.list().map(({ name, kind, managed, valid, description }) => ({ name, kind, managed, valid, description })), [
    { name: 'agent-made', kind: 'bundle', managed: false, valid: true, description: 'Written by the agent' },
    { name: 'flat', kind: 'file', managed: false, valid: true, description: 'A flat one' },
  ]);
  assert.equal(skills.get({ name: 'agent-made' }).body.trim(), 'Body of theirs.');
  assert.equal(skills.get({ name: 'flat' }).body.trim(), 'Flat body');
  assert.throws(() => skills.update({ name: 'agent-made', body: 'mine now' }), { kind: 'conflict' });
  assert.throws(() => skills.delete({ name: 'agent-made' }), { kind: 'conflict' });
  assert.throws(() => skills.delete({ name: 'flat' }), { kind: 'conflict' });
  assert.equal(fs.readFileSync(path.join(dir, 'agent-made', 'SKILL.md'), 'utf8'), theirs);
  assert.throws(() => skills.get({ name: 'missing' }), { kind: 'not-found' });
});

test('a skill with no usable frontmatter is listed as invalid, the way DSH would skip it', () => {
  const dir = root();
  fs.mkdirSync(path.join(dir, 'broken'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'broken', 'SKILL.md'), 'no frontmatter here');
  const [broken] = new SkillFiles(dir).list();
  assert.deepEqual({ name: broken.name, valid: broken.valid, managed: broken.managed }, { name: 'broken', valid: false, managed: false });
});

test('Learning refuses linked skill folders and leaves their contents untouched', () => {
  const dir = root();
  const outside = path.join(path.dirname(dir), 'outside');
  fs.mkdirSync(dir);
  fs.mkdirSync(outside);
  const contents = renderSkill(sample);
  const externalFile = path.join(outside, 'SKILL.md');
  fs.writeFileSync(externalFile, contents);
  fs.symlinkSync(outside, path.join(dir, sample.name), 'junction');
  const skills = new SkillFiles(dir);
  assert.deepEqual(skills.list(), []);
  for (const action of ['get', 'update', 'delete']) {
    assert.throws(() => skills[action](sample), { kind: 'not-found' }, action);
  }
  assert.throws(() => skills.create(sample), { kind: 'conflict' });
  assert.equal(fs.readFileSync(externalFile, 'utf8'), contents);

  const linkedRoot = path.join(path.dirname(dir), 'linked-root');
  fs.symlinkSync(dir, linkedRoot, 'junction');
  assert.throws(() => new SkillFiles(linkedRoot).list(), { kind: 'conflict' });
  assert.throws(() => new SkillFiles(linkedRoot).create(sample), { kind: 'conflict' });
});

test('Learning does not open linked skill files or use dangling links as free names', (t) => {
  const dir = root();
  const managed = path.join(dir, sample.name);
  fs.mkdirSync(managed, { recursive: true });
  const externalFile = path.join(path.dirname(dir), 'outside.md');
  fs.writeFileSync(externalFile, renderSkill(sample));
  try {
    fs.symlinkSync(externalFile, path.join(managed, 'SKILL.md'), 'file');
  } catch (error) {
    if (process.platform === 'win32' && error.code === 'EPERM') return t.skip('Windows file links require developer mode or privileges');
    throw error;
  }
  fs.symlinkSync(path.join(dir, 'missing'), path.join(dir, 'dangling.md'), 'file');
  const skills = new SkillFiles(dir);
  assert.deepEqual(skills.list(), []);
  assert.throws(() => skills.get(sample), { kind: 'not-found' });
  assert.throws(() => skills.update(sample), { kind: 'not-found' });
  assert.throws(() => skills.create({ ...sample, name: 'dangling' }), { kind: 'conflict' });
  assert.equal(fs.readFileSync(externalFile, 'utf8'), renderSkill(sample));
});

test('update rewrites the fields given and keeps the rest; an empty whenToUse clears it', () => {
  const dir = root();
  const skills = new SkillFiles(dir);
  skills.create({ ...sample, whenToUse: 'Before a test' });
  const updated = skills.update({ name: 'exam-review', body: 'New body' });
  assert.equal(updated.description, sample.description);
  assert.equal(updated.whenToUse, 'Before a test');
  assert.equal(updated.body.trim(), 'New body');
  const cleared = skills.update({ name: 'exam-review', whenToUse: '', description: 'Shorter' });
  assert.equal(cleared.whenToUse, undefined);
  assert.equal(cleared.description, 'Shorter');
  assert.equal(frontmatter(path.join(dir, 'exam-review', 'SKILL.md')).data.whenToUse, undefined);
  assert.equal(cleared.managed, true);
  assert.deepEqual(fs.readdirSync(path.join(dir, 'exam-review')), ['SKILL.md']);
  assert.throws(() => skills.update({ name: 'exam-review', description: '' }), { kind: 'invalid' });
  assert.throws(() => skills.update({ name: 'missing', body: 'x' }), { kind: 'not-found' });
});

test('delete removes the skill and its folder, but leaves a folder that holds other files', () => {
  const dir = root();
  const skills = new SkillFiles(dir);
  skills.create(sample);
  assert.deepEqual(skills.delete({ name: 'exam-review' }), { deleted: true });
  assert.equal(fs.existsSync(path.join(dir, 'exam-review')), false);
  assert.deepEqual(skills.list(), []);
  skills.create(sample);
  fs.writeFileSync(path.join(dir, 'exam-review', 'extra.txt'), 'x');
  assert.throws(() => skills.delete({ name: 'exam-review' }), { kind: 'conflict' });
  assert.equal(fs.existsSync(path.join(dir, 'exam-review', 'SKILL.md')), true);
});

test('parseSkill: CRLF, block scalars, the mark only under metadata, no frontmatter', () => {
  const parsed = parseSkill('---\r\nname: a\r\ndescription: |\r\n  one\r\n  two\r\nmetadata:\r\n  created-by: dsh-learning\r\n---\r\nBody\r\n');
  assert.equal(parsed.meta.description, 'one\ntwo');
  assert.equal(parsed.managed, true);
  assert.equal(parsed.body.trim(), 'Body');
  assert.equal(parseSkill('---\nname: a\ndescription: d\ncreated-by: dsh-learning\n---\n').managed, false);
  assert.equal(parseSkill('# no frontmatter'), undefined);
  assert.equal(parseSkill('---\nname: a\n'), undefined);
  assert.match(renderSkill(sample), /^---\nname: exam-review\n/);
});

test('a nested ownership marker or duplicate metadata must not grant edit or deletion rights', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const folder = path.join(dir, sample.name);
  fs.mkdirSync(folder, { recursive: true });
  const filename = path.join(folder, 'SKILL.md');
  const skills = new SkillFiles(dir);
  for (const header of [
    'metadata:\n  other:\n    created-by: dsh-learning',
    'metadata:\n  created-by: dsh-learning\nmetadata:\n  owner: external',
  ]) {
    const original = `---\nname: ${sample.name}\ndescription: External\n${header}\n---\nOriginal body\n`;
    fs.writeFileSync(filename, original);
    assert.equal(skills.list()[0].managed, false);
    assert.throws(() => skills.update({ name: sample.name, body: 'replacement' }), { kind: 'conflict' });
    assert.throws(() => skills.delete({ name: sample.name }), { kind: 'conflict' });
    assert.equal(fs.readFileSync(filename, 'utf8'), original);
  }
});

test('skill routes work without opening the learning library', async () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-learning-skill-routes-'));
  const file = path.join(base, 'learning', 'learning.db');
  const dir = path.join(base, 'skills');
  const routes = new Map();
  const ctx = {
    effect: (run) => run(),
    on: () => {},
    connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => {}; } } },
  };
  new Learning(ctx, { file, skillsDir: dir });
  assert.equal([...routes.keys()].some((route) => /candidate|approv|rollback/i.test(route)), false);
  const post = async (method, body) => {
    const response = await routes.get(`${ROUTE}/${method}`).fetch(new Request(`http://x${ROUTE}/${method}`, { method: 'POST', body: JSON.stringify(body) }));
    return { status: response.status, body: await response.json() };
  };
  assert.equal((await post('skills.create', sample)).status, 200);
  assert.equal((await post('skills.create', sample)).status, 409);
  assert.equal((await post('skills.create', { ...sample, name: 'Bad' })).status, 400);
  assert.deepEqual((await post('skills.list', {})).body.result.map((s) => s.name), ['exam-review']);
  assert.equal((await post('skills.get', { name: 'exam-review' })).body.result.body.trim(), sample.body);
  assert.equal((await post('skills.update', { name: 'exam-review', body: 'B' })).body.result.body.trim(), 'B');
  assert.equal((await post('skills.get', { name: 'nope' })).status, 404);
  assert.deepEqual((await post('skills.delete', { name: 'exam-review' })).body, { ok: true, result: { deleted: true } });
  assert.equal(fs.existsSync(path.dirname(file)), false);
});

test('candidate review survives restart and publication is exact, deduplicated, and reversible', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const skills = new SkillFiles(dir);
  const proposals = new SkillCandidates(skills);
  const { digest, proposedFile } = proposals.stage(sample);
  assert.equal(proposals.stage(sample).digest, digest);
  assert.deepEqual(skills.list(), []);
  const reopened = new SkillCandidates(skills);
  assert.equal(reopened.preview(digest).proposedFile, proposedFile);
  assert.equal(reopened.approve(digest).published.name, sample.name);
  assert.equal(fs.readFileSync(path.join(dir, sample.name, 'SKILL.md'), 'utf8'), proposedFile);
  assert.throws(() => reopened.approve(digest), { kind: 'conflict' });
  assert.deepEqual(reopened.rollback(digest), { deleted: true });
  assert.deepEqual(skills.list(), []);
  reopened.approve(digest);
  skills.update({ name: sample.name, body: 'User edited this later.' });
  assert.throws(() => reopened.rollback(digest), { kind: 'conflict' });
  assert.equal(skills.get({ name: sample.name }).body.trim(), 'User edited this later.');
});

test('repeated task evidence preserves the first draft and does not consume another inbox slot', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const skills = new SkillFiles(dir);
  const first = new SkillCandidates(skills);
  const provenance = { kind: 'completed-task', turn: 7, toolResultEvents: [4, 6] };
  const { digest } = first.stage(sample, provenance);
  const file = path.join(first.dir, `${digest}.json`);
  const original = fs.readFileSync(file);
  const reopened = new SkillCandidates(skills);
  assert.equal(reopened.stage(sample, { ...provenance, turn: 9, toolResultEvents: [16, 18] }).digest, digest);
  assert.equal(reopened.stage(sample).digest, digest);
  assert.deepEqual(fs.readFileSync(file), original);
  assert.deepEqual(fs.readdirSync(first.dir), [`${digest}.json`]);
  assert.notEqual(reopened.stage({ ...sample, body: 'New version' }, provenance).digest, digest);
});

test('signed staging refuses to adopt unsigned drafts and rejects a new digest with a copied tag', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const skills = new SkillFiles(dir);
  const legacy = new SkillCandidates(skills).stage(sample);
  const key = '12'.repeat(32);
  const sealed = new SkillCandidates(skills, createSkillCandidateAuthority(key));
  assert.throws(() => sealed.approve(legacy.digest), /origin is not verified/);
  const admitted = sealed.stage(sample, { kind: 'learner-turn', turn: 1 });
  assert.notEqual(admitted.digest, legacy.digest);
  const record = JSON.parse(fs.readFileSync(path.join(sealed.dir, `${admitted.digest}.json`)));
  assert.equal(new SkillCandidates(skills, createSkillCandidateAuthority(key)).stage(sample).digest, admitted.digest);
  assert.throws(() => new SkillCandidates(skills, createSkillCandidateAuthority('34'.repeat(32))).approve(admitted.digest), /origin is not verified/);
  const original = JSON.parse(Buffer.from(record.payload, 'base64'));
  const modified = { ...original, skill: { ...original.skill, body: 'Different body' } };
  const forged = JSON.stringify({ ...record, payload: Buffer.from(JSON.stringify(modified)).toString('base64') });
  const forgedDigest = createHash('sha256').update(forged).digest('hex');
  fs.writeFileSync(path.join(sealed.dir, `${forgedDigest}.json`), forged);
  assert.throws(() => sealed.approve(forgedDigest), /origin is not verified/);
  assert.throws(() => new SkillCandidates(skills, createSkillCandidateAuthority(undefined)).stage(sample), /signing is unavailable/);
  assert.equal(fs.existsSync(dir), false);
  assert.deepEqual(sealed.preview(admitted.digest).skill, admitted.skill);
});

test('candidate approval refuses stale bytes, rejected hashes and occupied names', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const skills = new SkillFiles(dir);
  const proposals = new SkillCandidates(skills);
  const { digest } = proposals.stage(sample);
  const filename = path.join(proposals.dir, `${digest}.json`);
  const originalBytes = fs.readFileSync(filename);
  fs.appendFileSync(filename, ' ');
  assert.throws(() => proposals.approve(digest), { kind: 'conflict' });
  fs.writeFileSync(filename, originalBytes);
  assert.throws(() => proposals.preview('../skills'), { kind: 'invalid' });
  assert.deepEqual(skills.list(), []);
  const second = proposals.stage({ ...sample, body: 'Alternative' });
  assert.deepEqual(proposals.reject(second.digest), { rejected: true });
  assert.throws(() => proposals.approve(second.digest), { kind: 'not-found' });
  const third = proposals.stage({ ...sample, body: 'New proposal' });
  skills.create(sample);
  assert.throws(() => proposals.approve(third.digest), { kind: 'conflict' });
  const identical = proposals.stage(sample);
  assert.throws(() => proposals.rollback(identical.digest), { kind: 'conflict' });
  assert.equal(skills.get({ name: sample.name }).body.trim(), sample.body);
});

test('an interrupted approval keeps its rollback receipt once the skill is visible', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const stop = new Error('engine stopped before approve returned');
  class InterruptedSkillFiles extends SkillFiles {
    create(...args) {
      super.create(...args);
      throw stop;
    }
  }
  const interrupted = new SkillCandidates(new InterruptedSkillFiles(dir));
  const { digest, proposedFile } = interrupted.stage(sample);
  assert.throws(() => interrupted.approve(digest), stop);
  const reopened = new SkillCandidates(new SkillFiles(dir));
  const published = path.join(dir, sample.name, 'SKILL.md');
  assert.equal(fs.readFileSync(published, 'utf8'), proposedFile);
  assert.deepEqual(reopened.rollback(digest), { deleted: true });
  assert.equal(fs.existsSync(published), false);
});

test('a failed approval before publication releases its reservation and can retry', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const fault = new Error('publish aborted before file rename');
  class FailedSkillFiles extends SkillFiles {
    create(input, { beforePublish, afterAbortedPublication }) {
      return super.create(input, {
        beforePublish(entry) {
          beforePublish(entry);
          throw fault;
        },
        afterAbortedPublication,
      });
    }
  }
  const candidates = new SkillCandidates(new FailedSkillFiles(dir));
  const { digest, proposedFile } = candidates.stage(sample);
  assert.throws(() => candidates.approve(digest), fault);
  assert.equal(fs.existsSync(path.join(dir, sample.name)), false);
  assert.equal(new SkillCandidates(new SkillFiles(dir)).list().items[0].status, 'pending');

  const reopened = new SkillCandidates(new SkillFiles(dir));
  reopened.approve(digest);
  assert.equal(fs.readFileSync(path.join(dir, sample.name, 'SKILL.md'), 'utf8'), proposedFile);
  reopened.rollback(digest);
});

test('failed publication leaves a racing external file and the reviewed draft intact', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const external = path.join(dir, sample.name, 'notes.txt');
  const fault = new Error('publish aborted after an external writer added a file');
  class RacingSkillFiles extends SkillFiles {
    create(input, { beforePublish, afterAbortedPublication }) {
      return super.create(input, {
        beforePublish(entry) {
          beforePublish(entry);
          fs.writeFileSync(external, 'leave this file intact');
          throw fault;
        },
        afterAbortedPublication,
      });
    }
  }
  const candidates = new SkillCandidates(new RacingSkillFiles(dir));
  const staged = candidates.stage(sample);
  assert.throws(() => candidates.approve(staged.digest), fault);
  assert.equal(fs.readFileSync(external, 'utf8'), 'leave this file intact');
  assert.equal(candidates.list().items[0].status, 'needs-attention');
  assert.deepEqual(candidates.preview(staged.digest), staged);
});

test('candidate review pages do not hide corrupt drafts or report edited skills as published', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const skills = new SkillFiles(dir);
  const candidates = new SkillCandidates(skills);
  assert.deepEqual(candidates.list(), { items: [], next: null });
  assert.equal(fs.existsSync(candidates.dir), false);
  const pending = candidates.stage(sample).digest;
  const published = candidates.stage({ ...sample, name: 'another-skill' }).digest;
  const corrupt = candidates.stage({ ...sample, name: 'corrupt-record' }).digest;
  candidates.approve(published);
  fs.appendFileSync(path.join(candidates.dir, `${corrupt}.json`), ' ');
  fs.writeFileSync(path.join(candidates.dir, 'temporary.tmp'), 'ignored');
  const first = candidates.list({ limit: 1 });
  const second = candidates.list({ after: first.next, limit: 2 });
  const items = [...first.items, ...second.items];
  assert.equal(second.next, null);
  assert.deepEqual(items.map(({ digest }) => digest), [pending, published, corrupt].sort());
  const status = (digest) => items.find((item) => item.digest === digest).status;
  assert.equal(status(pending), 'pending');
  assert.equal(status(published), 'published');
  assert.equal(status(corrupt), 'needs-attention');
  assert.equal(items.some((item) => 'body' in item || 'proposedFile' in item), false);
  skills.update({ name: 'another-skill', body: 'Edited by the user.' });
  assert.equal(candidates.list().items.find(({ digest }) => digest === published).status, 'needs-attention');
  assert.equal(skills.get({ name: 'another-skill' }).body.trim(), 'Edited by the user.');
});

test('a full candidate inbox never evicts a review record or breaks exact deduplication', (t) => {
  const dir = root();
  t.after(() => fs.rmSync(path.dirname(dir), { recursive: true, force: true }));
  const candidates = new SkillCandidates(new SkillFiles(dir));
  const existing = candidates.stage(sample);
  for (let i = 1; i < 128; i++) candidates.stage({ ...sample, body: `Draft ${i}` });
  assert.throws(() => candidates.stage({ ...sample, body: 'One too many' }), { kind: 'conflict' });
  assert.deepEqual(candidates.stage(sample), existing);
  candidates.reject(existing.digest);
  assert.equal(candidates.stage({ ...sample, body: 'One too many' }).skill.body, 'One too many');
});
