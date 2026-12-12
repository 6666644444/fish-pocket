import { spawnSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

function git(cwd, args, allowed = [0]) {
  const result = spawnSync('git', args, { cwd, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  if (result.error) throw result.error;
  if (!allowed.includes(result.status)) throw new Error(result.stderr.trim() || 'git ' + args[0] + ' failed');
  return result;
}

function changed(cwd, base, tip) {
  const fields = git(cwd, ['diff', '--no-renames', '--name-status', '-z', base, tip, '--']).stdout.split('\0');
  fields.pop();
  const changes = [];
  for (let index = 0; index < fields.length; index += 2) {
    changes.push({ status: fields[index], file: fields[index + 1] });
  }
  return changes;
}

function dependencyVersions(cwd, commit) {
  const dependencies = {};
  for (const file of ['engine/package.json', 'engine/plugins/ios-host/pins.json']) {
    const result = git(cwd, ['show', commit + ':' + file], [0, 128]);
    if (result.status === 0) {
      const data = JSON.parse(result.stdout);
      if (file.endsWith('/package.json')) Object.assign(dependencies, data.dependencies, data.overrides);
      else for (const [name, pin] of Object.entries(data)) dependencies[name] = pin.version;
    }
  }
  return dependencies;
}

const dependencyPath = /(?:^|\/)(?:package(?:-lock)?\.json|pins\.json|Package\.(?:swift|resolved)|project\.yml|(?:build|fetch)-[^/]+\.sh)$/;
const interfacePath = /^(?:native\/|engine\/(?:boot\.mjs|main\.mjs|plugins\/|runtime\/|ios\.patch\.yml)|app\/(?:Shared\/|[^/]+\/(?:Browser|Core|Models|Native|Remote)\/)|docs\/(?:remote-control\.md|action-catalog\.md|export-format\.md|webui\/))/;
const lowRiskFile = /^docs\/(?:architecture|action-catalog|remote-control|export-format|webui\/(?:parity|protocol|settings-plugins|shell))\.md$/;
const looksLikeCode = /^(?:[ \t]{0,3}(?:<|!?\[)| {4}|\t)|(?:!include|javascript:|data:|<|!\[|\]\s*[\[(]|\b(?:https?|file):|[\p{Cc}\p{Cf}])/iu;

function proseLines(source) {
  const prose = [false]; // Match Git's one-based diff line numbers.
  let open;
  for (const text of source.split(/\r?\n/)) {
    const fence = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(text);
    // Containers and ambiguous fence-like text go to manual review. The
    // automatic path deliberately handles only ordinary paragraphs and fences.
    if (!fence && /`{3,}|~{3,}/.test(text)) return null;
    prose.push(!open && !fence && !looksLikeCode.test(text));
    if (!fence) continue;
    const [, marker, tail] = fence;
    if (!open) open = marker;
    else if (marker[0] === open[0] && marker.length >= open.length && !tail.trim()) open = undefined;
  }
  return open ? null : prose;
}

function proseOnly(cwd, base, target, change) {
  if (change.status !== 'M' || !lowRiskFile.test(change.file)) return false;
  const diff = git(cwd, ['diff', '--no-ext-diff', '--no-textconv', '--numstat', base, target, '--', change.file]).stdout;
  const [added, deleted] = diff.split('\t');
  if (!/^\d+$/.test(added) || !/^\d+$/.test(deleted) || Number(added) + Number(deleted) > 80) return false;
  if ([base,target].some(ref => git(cwd,['ls-tree',ref,'--',change.file]).stdout.split(' ')[0] !== '100644')) return false;
  const [before, after] = [base, target].map(ref => proseLines(git(cwd, ['show', `${ref}:${change.file}`]).stdout));
  if (!before || !after) return false;
  const patch = git(cwd, ['diff', '--no-ext-diff', '--no-textconv', '--unified=0', base, target, '--', change.file]).stdout;
  const rangeIsProse = (lines, start, count) => {
    for (let offset = 0; offset < Number(count ?? 1); offset++) if (!lines[Number(start) + offset]) return false;
    return true;
  };
  const hunks = [...patch.matchAll(/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/gm)];
  return hunks.length > 0 && hunks.every(([, oldLine, oldCount, newLine, newCount]) =>
    rangeIsProse(before, oldLine, oldCount) && rangeIsProse(after, newLine, newCount));
}

export function planSync(cwd, fork, target) {
  for (const hash of [fork, target]) if (!/^[0-9a-f]{40}$/.test(hash)) throw new Error('Expected pinned commit IDs');
  const ancestors = git(cwd, ['merge-base', '--all', fork, target], [0, 1]).stdout.trim().split('\n').filter(Boolean);
  if (ancestors.length !== 1) throw new Error('Expected exactly one common ancestor for automated sync');
  const base = ancestors[0];
  const upstream = changed(cwd, base, target);
  const forkChanges = changed(cwd, base, fork);
  const forkPaths = new Set(forkChanges.map(({ file }) => file));
  const overlap = upstream.filter(({ file }) => forkPaths.has(file)).map(({ file }) => file);
  const merge = git(cwd, ['merge-tree', '--write-tree', '--name-only', '--no-messages', '-z', fork, target], [0, 1]);
  const [tree, ...conflicts] = merge.stdout.split('\0').filter(Boolean);
  if (!/^[0-9a-f]{40}$/.test(tree)) throw new Error('Could not calculate a merge tree');
  const dependencies = upstream.filter(({ file }) => dependencyPath.test(file)).map(({ file }) => file);
  const interfaces = upstream.filter(({ file }) => interfacePath.test(file)).map(({ file }) => file);
  const oldVersions = dependencyVersions(cwd, base);
  const newVersions = dependencyVersions(cwd, target);
  const versions = Object.fromEntries([...new Set([...Object.keys(oldVersions), ...Object.keys(newVersions)])]
    .filter(name => oldVersions[name] !== newVersions[name])
    .sort()
    .map(name => [name, { before: oldVersions[name] ?? null, after: newVersions[name] ?? null }]));
  const manual = upstream.filter(change => !proseOnly(cwd, base, target, change)).map(({ file }) => file);
  const status = base === target ? 'up-to-date'
    : merge.status === 0 && overlap.length === 0 && manual.length === 0 && upstream.length > 0 && upstream.length <= 8
      ? 'low-risk' : 'review';
  return { status, base, fork, target, tree, conflicts, overlap, dependencies, versions, interfaces, manual, upstream, forkChanges };
}

function markdown(plan) {
  const sections = [
    ['Text conflicts', plan.conflicts],
    ['Paths also changed by Firefly', plan.overlap],
    ['Dependency and build surfaces', plan.dependencies],
    ['Interface and migration surfaces', plan.interfaces],
    ['Paths requiring functional review', plan.manual],
  ];
  const summary = [
    '# Fish Pocket upstream sync', '',
    '- Decision: ' + plan.status,
    '- Common ancestor: ' + plan.base,
    '- Firefly: ' + plan.fork,
    '- Fish Pocket: ' + plan.target,
    '- Paths changed upstream: ' + plan.upstream.length,
    '- Paths changed in Firefly: ' + plan.forkChanges.length,
    '',
  ];
  for (const [title, paths] of sections) {
    summary.push('## ' + title, '', ...(paths.length > 0 ? paths.map(file => '- ' + JSON.stringify(file)) : ['- None']), '');
  }
  summary.push('## Declared version changes', '');
  for (const [name, version] of Object.entries(plan.versions)) summary.push('- ' + name + ': ' + (version.before ?? 'absent') + ' → ' + (version.after ?? 'absent'));
  summary.push('', 'See plan.json for all changed paths. Passing checks on a test branch leaves release promotion to a maintainer.', '');
  return summary.join('\n');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [fork, target, out] = process.argv.slice(2);
  const plan = planSync(process.cwd(), fork, target);
  mkdirSync(out, { recursive: true });
  writeFileSync(path.join(out, 'plan.json'), JSON.stringify(plan, null, 2) + '\n');
  writeFileSync(path.join(out, 'plan.md'), markdown(plan));
  console.log(plan.status);
}
