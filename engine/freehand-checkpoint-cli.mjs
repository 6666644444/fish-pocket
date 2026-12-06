// Local maintainer interface. The iOS app and agent do not run this command.
import { parseArgs } from 'node:util';
import { Context } from '@deepseek-ai/cordis';
import { LocalFileSystem } from '@deepseek-ai/dsh-fs-local';
import { createWorkspaceCheckpointHost } from './runtime/freehand-checkpoint-host.mjs';

const usage = 'Usage: node engine/freehand-checkpoint-cli.mjs --workspace ABS --storage ABS create FILE | inspect | export';

try {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: {
    workspace: { type: 'string' }, storage: { type: 'string' }, help: { type: 'boolean' },
  } });
  if (values.help) {
    console.log(usage);
  } else {
    const [action, file] = positionals;
    if (!values.workspace || !values.storage || !['create', 'inspect', 'export'].includes(action)
      || positionals.length !== (action === 'create' ? 2 : 1)) throw new Error(usage);
    const fs = new LocalFileSystem(new Context(), LocalFileSystem.Config({ cwd: values.workspace }));
    const host = await createWorkspaceCheckpointHost(fs, values);
    const result = await (action === 'create' ? host.create(file) : action === 'inspect' ? host.inspect() : host.exportCopy());
    console.log(JSON.stringify(result));
  }
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
