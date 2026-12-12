// Summarize discovery surfaces as review leads. Never execute the upstream tree.
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { queue } from './upstream-queue.mjs';

const [fork, target, out] = process.argv.slice(2);
const plan = JSON.parse(readFileSync(path.join(out,'plan.json'),'utf8'));
if (fork !== plan.fork || target !== plan.target ||
    ![fork, target, plan.base].every(x => /^[a-f0-9]{40}$/.test(x))) throw Error('Unexpected analysis refs');
const slice=queue(process.cwd(),plan);
slice.testRisk=slice.parent ? 'low-risk' : 'none';
if (plan.status==='low-risk' && slice.parent!==target) {
  slice.full='review';
  plan.status='review';
  writeFileSync(path.join(out,'plan.json'),JSON.stringify(plan,null,2)+'\n');
  writeFileSync(path.join(out,'plan.md'),readFileSync(path.join(out,'plan.md'),'utf8').replace('- Decision: low-risk','- Decision: review (historical coupling)'));
}
writeFileSync(path.join(out,'queue.json'),JSON.stringify(slice,null,2)+'\n');
const surfaces = {
  'Tool registration, agent and permissions': /^(engine\/(plugins|skills|runtime|shims)\/|native\/|app\/DshIOS\/(Native|MiniApps|Models)\/)/,
  'Settings, migration and personal data': /setting|permission|migrat|store|schema|backup|memory|history|profile|bot-config/i,
  'Native interface, extensions and signing': /^app\//,
  'Dependency, automation or build': /^scripts\/|^\.github\/|lock|pins\.json|project\.yml|package\.json/i,
};
const groups=Object.fromEntries(Object.entries(surfaces).map(([name,re])=>
  [name,plan.upstream.filter(c=>re.test(c.file))]));
const commits=execFileSync('git',['log','--no-merges','--format=%H%x00%s%x00',fork+'..'+target,'--'],
  {encoding:'utf8',maxBuffer:32*1024*1024}).split('\0');
const records=[];
for (let i=0;i+1<commits.length;i+=2) {
  const sha=commits[i].trim();
  if (!/^[0-9a-f]{40}$/.test(sha)) throw Error('Unexpected commit record');
  // Exclude credential-like values, links and control characters from untrusted titles.
  const title=commits[i+1].replace(/https?:\/\/\S+|[\w-]{28,}|[\p{Cc}\p{Cf}]/gu,'…').slice(0,160);
  records.push({sha,title});
}
const added=plan.upstream.filter(c=>c.status==='A').map(c=>c.file);
writeFileSync(path.join(out,'changes.json'),JSON.stringify({fork,target,added,groups,commits:records},null,2)+'\n');
writeFileSync(path.join(out,'plan.md'),[
  '## Independent documentation queue', '',
  'Full decision: '+plan.status+'. Standalone paths: '+slice.eligible.length+'. Held with associated changes: '+slice.held.length+'.',
  'See queue.json for the exact paths, source, test parent and tree. A subset never clears pending review.', '',
  readFileSync(path.join(out,'plan.md'),'utf8'),
  '', '## Feature discovery leads', '',
  'Review changes.json for '+records.length+' non-merge commits and '+added.length+' added paths.',
  ...Object.entries(groups).map(([key,items])=>'- '+key+': '+items.length),
  '', 'Check registration → permissions → actual tool result, saved opt-outs, migration and rollback. Counts overlap and do not prove runtime availability.', ''
].join('\n'));
