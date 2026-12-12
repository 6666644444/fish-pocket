import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { planSync } from '../upstream-plan.mjs';

function fixture(t) {
  const cwd = mkdtempSync(path.join(tmpdir(), 'firefly-upstream-plan-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const git = (...args) => execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
  const set = (name, content) => {
    const file = path.join(cwd, name);
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, content + '\n');
  };
  const commit = (message) => {
    git('add', '.');
    git('commit', '-qm', message);
    return git('rev-parse', 'HEAD');
  };
  git('init', '-q', '--initial-branch=stable');
  git('config', 'user.name', 'test');
  git('config', 'user.email', 'test@example.invalid');
  set('docs/architecture.md', 'Baseline');
  set('engine/package.json', '{"dependencies":{"ds-bot":"0.3.8"}}');
  set('engine/boot.mjs', 'export const engine = 1;');
  const base = commit('baseline');
  set('firefly/settings.json', '{}');
  const fork = commit('firefly');
  git('checkout', '-qb', 'upstream', base);
  return { cwd, git, set, commit, base, fork };
}

test('a small nonoverlapping documentation change yields a verifiable two-parent candidate', (t) => {
  const { cwd, git, set, commit, base, fork } = fixture(t);
  set('docs/architecture.md', 'Clarifies the responsibilities of the application.');
  const target = commit('upstream docs');
  const plan = planSync(cwd, fork, target);
  assert.equal(plan.status, 'low-risk');
  assert.equal(plan.base, base);
  assert.deepEqual(plan.conflicts, []);
  const candidate = git('commit-tree', plan.tree, '-p', fork, '-p', target, '-m', 'sync');
  assert.equal(git('rev-list', '--parents', '-n', '1', candidate), [candidate, fork, target].join(' '));
  git('update-ref', 'refs/heads/firefly-upstream-candidate', candidate);
  git('bundle', 'create', 'candidate.bundle', 'refs/heads/firefly-upstream-candidate', '^' + fork);
  git('bundle', 'verify', 'candidate.bundle');
  assert.equal(planSync(cwd, candidate, target).status, 'up-to-date');
});

test('same-path conflicts and automatically mergeable dependencies both require review', (t) => {
  const { cwd, git, set, commit, base, fork } = fixture(t);
  set('engine/boot.mjs', 'export const engine = 2;');
  set('engine/package.json', '{"dependencies":{"ds-bot":"0.4.6"}}');
  const target = commit('upstream upgrade');
  const cleanMerge = planSync(cwd, fork, target);
  assert.equal(cleanMerge.status, 'review');
  assert.deepEqual(cleanMerge.versions['ds-bot'], { before: '0.3.8', after: '0.4.6' });
  assert.deepEqual(cleanMerge.interfaces, ['engine/boot.mjs']);
  git('checkout', '-qb', 'local-core-edit', base);
  set('engine/boot.mjs', 'export const engine = 3;');
  const diverged = commit('firefly core edit');
  const conflict = planSync(cwd, diverged, target);
  assert.equal(conflict.status, 'review');
  assert.deepEqual(conflict.conflicts, ['engine/boot.mjs']);
  assert.deepEqual(conflict.overlap, ['engine/boot.mjs']);
});

test('changes inside existing Markdown fences require review even when the markers are unchanged', (t) => {
  const { cwd, git, set, commit, base } = fixture(t);
  for (const fence of ['```', '~~~~']) {
    git('checkout', '--detach', base);
    set('docs/architecture.md', ['Intro', '', `${fence}bash`, 'run harmless-example', fence, '', 'Outro'].join('\n'));
    const docs = commit('document a command');
    set('firefly/settings.json', '{}');
    const fork = commit('firefly');
    git('checkout', '--detach', docs);
    set('docs/architecture.md', ['Intro', '', `${fence}bash`, 'run changed-example', fence, '', 'Outro'].join('\n'));
    const target = commit('update only the code line');
    const plan = planSync(cwd, fork, target);
    assert.equal(plan.status, 'review', fence);
    assert.deepEqual(plan.manual, ['docs/architecture.md']);

    set('docs/architecture.md', ['New intro', '', `${fence}bash`, 'run harmless-example', fence, '', 'Outro'].join('\n'));
    assert.equal(planSync(cwd, fork, commit('prose only')).status, 'low-risk', fence);
  }
});

test('local customizations block overlapping prose even when Git merges cleanly', (t) => {
  const { cwd, git, set, commit, base } = fixture(t);
  const paragraph = 'a\nb\nc\nd\ne\nf';
  set('docs/architecture.md', paragraph);
  const common = commit('shared document');
  set('docs/architecture.md', paragraph + '\nFirefly');
  const fork = commit('fork customization');
  git('checkout', '--detach', common);
  set('docs/architecture.md', 'Fish Pocket\n' + paragraph);
  const plan = planSync(cwd, fork, commit('upstream prose'));
  assert.deepEqual(plan.conflicts, []);
  assert.deepEqual(plan.overlap, ['docs/architecture.md']);
  assert.equal(plan.status, 'review');
  assert.equal(planSync(cwd, fork, base).status, 'up-to-date');
});

test('workflow edits and removed files cannot enter the automatic path', (t) => {
  const { cwd, git, set, commit, fork } = fixture(t);
  set('.github/workflows/ci.yml', 'name: new');
  git('rm', 'docs/architecture.md');
  const plan = planSync(cwd, fork, commit('workflow and deletion'));
  assert.equal(plan.status, 'review');
  assert.deepEqual(plan.manual, ['.github/workflows/ci.yml', 'docs/architecture.md']);
});
import { queue } from '../upstream-queue.mjs';

test('documentation isolated from pending engine changes keeps a separate history and stable identity', t => {
  const {cwd,git,set,commit,base,fork}=fixture(t);
  set('engine/boot.mjs','high-risk');
  const risky=commit('runtime');
  set('docs/architecture.md','Plain explanation');
  const plan=planSync(cwd,fork,commit('explain'));
  const q=queue(cwd,plan);
  assert.equal(plan.status,'review');
  assert.deepEqual(q.eligible,['docs/architecture.md']);
  assert.equal(git('rev-parse',q.parent+'^'),base);
  assert.equal(git('show',q.tree+':engine/boot.mjs'),git('show',fork+':engine/boot.mjs'));
  assert.equal(git('diff','--name-only',fork,q.tree),'docs/architecture.md');
  assert.equal(git('merge-base',q.parent,risky),base);
  set('engine/boot.mjs','new runtime');
  const next=queue(cwd,planSync(cwd,fork,commit('later code')));
  assert.equal(next.parent,q.parent);
  assert.equal(next.tree,q.tree);
});

test('mixed feature descriptions and local customizations are held even after a later typo fix', t => {
  const {cwd,set,commit,fork}=fixture(t);
  set('engine/boot.mjs','new default');
  set('docs/architecture.md','New runtime default');
  commit('feature and its documentation');
  set('docs/architecture.md','Corrected runtime description');
  const q=queue(cwd,planSync(cwd,fork,commit('typo')));
  assert.deepEqual(q.held,['docs/architecture.md']);
  assert.equal(q.parent,null);
});

test('active markup and inline links cannot pass prose filter', t => {
  const {cwd,set,commit,fork}=fixture(t);
  for (const line of ['Click [here](https://example.invalid)', 'inline <img src=x>', 'hidden\u202etext']) {
    set('docs/architecture.md',line);
    assert.equal(queue(cwd,planSync(cwd,fork,commit('markup'))).parent,null);
  }
});

test('normal prose and no-op retain their previous routing', t => {
  const {cwd,set,commit,fork,base}=fixture(t);
  assert.equal(queue(cwd,planSync(cwd,fork,base)).parent,null);
  set('docs/architecture.md','Ordinary paragraph');
  const target=commit('ordinary');
  assert.equal(queue(cwd,planSync(cwd,fork,target)).parent,target);
});
