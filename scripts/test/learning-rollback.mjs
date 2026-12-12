import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import path from 'node:path';
import { tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';
import assert from 'node:assert/strict';

const root=mkdtempSync(path.join(tmpdir(),'firefly-migration-test-'));
const sha=ref=>execFileSync('git',['rev-parse','--verify',ref+'^{commit}'],{encoding:'utf8'}).trim();
async function version(ref) {
  const folder=path.join(root,ref);
  mkdirSync(folder,{recursive:true});
  for (const file of ['store','kb','quiz','portable']) {
    writeFileSync(path.join(folder,file+'.mjs'),execFileSync('git',['show',ref+':engine/plugins/learning/'+file+'.mjs']));
  }
  const load=name=>import(pathToFileURL(path.join(folder,name+'.mjs')));
  return {...await load('store'),...await load('portable')};
}
try {
 const active=sha(process.argv[2]||'HEAD');
 const current=await version(active);
 if (process.argv.length < 4) throw new Error('Provide a current and a prior commit');
 for(const from of process.argv.slice(3)){
  const old=await version(sha(from));
  const db=path.join(root,sha(from)+'.db');
  const legacy=new old.LearningStore(db);
  const notebookId=legacy.createNotebook({title:'round-trip'}).id;
  legacy.createNote({notebookId,body:'keep-this-note'});
  legacy.createMemory({content:'keep-this-memory'});
  legacy.importDocument({title:'course',kind:'md',text:'sample evidence for preservation'});
  legacy.updateSettings({injectMemories:false});
  legacy.close();
  const fresh=new current.LearningStore(db);
  assert.equal(fresh.getSettings().injectMemories,false);
  fresh.updateSettings({taskEndSkillProposals:false});
  const snapshot=JSON.stringify(current.dumpLibrary(fresh));
  for(const word of ['keep-this-note','keep-this-memory','sample evidence'])assert(snapshot.includes(word));
  const saved=current.backupLibrary(fresh,root);
  fresh.close();
  let older;
  try {older=new old.LearningStore(db)}
  catch(e){assert.equal(e.kind,'conflict');assert(old.SCHEMA_VERSION<current.SCHEMA_VERSION)}
  if(older){
    assert.equal(older.getSettings().injectMemories,false);
    assert.equal(older.listNotebooks()[0].title,'round-trip');
    older.updateSettings({injectMemories:false});
    older.close();
  }
  const reopen=new current.LearningStore(db);
  assert.equal(reopen.taskEndSkillProposalPreference(),false);
  assert.equal(JSON.stringify(current.dumpLibrary(reopen)),snapshot);
  assert.equal(reopen.db.prepare('PRAGMA integrity_check').get().integrity_check,'ok');
  reopen.close();
  const copy=new current.LearningStore(saved.path);
  assert.equal(JSON.stringify(current.dumpLibrary(copy)),snapshot);
  copy.close();
  console.log(JSON.stringify({from:sha(from),to:active,oldSchema:old.SCHEMA_VERSION,schema:current.SCHEMA_VERSION,olderOpened:!!older,roundtrip:true,backup:true}));
 }
} finally {rmSync(root,{recursive:true,force:true})}
