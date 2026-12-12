// Extract only standalone, nonoverlapping documentation when the full history needs review.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import path from 'node:path';
import { tmpdir } from 'node:os';
import { planSync } from './upstream-plan.mjs';

export function queue(cwd, plan) {
  const { base, fork, target } = plan;
  const git = (...args) => execFileSync('git',args,{cwd,encoding:'utf8',maxBuffer:32*1024*1024}).trim();
  const result = { fork, target, full: plan.status, eligible: [], held: [], parent: null, tree: null };
  if (plan.status === 'up-to-date') return result;
  const pending = new Set([...plan.overlap,...plan.conflicts,...plan.manual]);
  let candidates = plan.upstream.map(x => x.file).filter(f => !pending.has(f));
  if (!candidates.length) return result;
  const chain = git('rev-list','--first-parent',base+'..'+target).split('\n');
  if (git('rev-parse',chain.at(-1)+'^1') !== base) {
    result.held = candidates;
    return result;
  }
  // Do not separate a manual, changed default or API description from its implementation.
  // If a mixed commit touched one document, also retain all interdependent documents.
  const groups = new Map();
  const paths = new Set(candidates);
  for (const file of candidates) {
    for (const commit of git('log','--first-parent','--format=%H',base+'..'+target,'--',file).split('\n')) {
      if (!commit) { paths.delete(file); continue; }
      if (!groups.has(commit)) {
        const files=git('diff','--no-renames','--name-only','-z',commit+'^1',commit,'--').split('\0').filter(Boolean);
        groups.set(commit,files);
      }
      if (!groups.get(commit).includes(file)) paths.delete(file);
    }
  }
  for (let n=paths.size+1; n>paths.size;) {
    n=paths.size;
    for (const files of groups.values()) if (files.some(f=>!paths.has(f))) for (const f of files) paths.delete(f);
  }
  result.held=candidates.filter(f=>!paths.has(f));
  result.eligible=[...paths].sort();
  if (!paths.size || paths.size>8) return result;
  if (plan.status==='low-risk' && !result.held.length) return {...result,parent:target,tree:plan.tree};
  const folder=mkdtempSync(path.join(tmpdir(),'firefly-queue-'));
  try {
    const env={...process.env,GIT_INDEX_FILE:path.join(folder,'index')};
    for (const role of ['AUTHOR','COMMITTER']) {
      env['GIT_'+role+'_NAME']='firefly-upstream-sync';
      env['GIT_'+role+'_EMAIL']='firefly-upstream-sync@users.noreply.github.com';
      env['GIT_'+role+'_DATE']=git('show','-s','--format=%cI',base);
    }
    const index=(...args)=>execFileSync('git',args,{cwd,env,encoding:'utf8'}).trim();
    index('read-tree',base);
    for (const f of result.eligible) {
      const oid=git('rev-parse',target+':'+f);
      index('update-index','--add','--cacheinfo','100644',oid,f);
    }
    // A deterministic synthetic parent never acknowledges the unresolved upstream history.
    const parent=index('commit-tree',index('write-tree'),'-p',base,'-m','Isolate standalone Fish Pocket prose for review');
    const second=planSync(cwd,fork,parent);
    if (second.status!=='low-risk' || second.base!==base ||
        JSON.stringify(second.upstream.map(x=>x.file).sort())!==JSON.stringify(result.eligible) ||
        JSON.stringify(git('diff','--name-only',fork,second.tree,'--').split('\n').sort())!==JSON.stringify(result.eligible))
      throw Error('Projection failed independent scope check');
    for (const f of result.eligible)
      if (git('rev-parse',second.tree+':'+f)!==git('rev-parse',target+':'+f)) throw Error('Projection content drift');
    return {...result,parent,tree:second.tree};
  } finally { rmSync(folder,{force:true,recursive:true}); }
}
