// The iOS engine installs its module hook before loading either host. Browser
// assets, however, are read as static files. Adapt just those two copies in
// the assembled app. Leave the npm cache and development install untouched.
import { lstatSync, readFileSync, writeFileSync } from 'node:fs';
import { patchInstalledModule } from '../engine/runtime/package-compatibility.mjs';

export function prepareViewClients(dir) {
  const clients = [];
  for (const file of ['deep-view/src/core/views.js', 'deep-view/src/core/tool-schema.js',
    'ds-bot/src/host/prompt.js', 'deep-view/client.js', 'ds-bot/client.js']) {
    const url = new URL(file, dir);
    if (!lstatSync(url).isFile()) throw new Error('Expected regular file for ' + file);
    const raw = { format: 'module', source: readFileSync(url) };
    const adapted = patchInstalledModule(url.href, raw);
    if (adapted === raw) throw new Error('Review show_view compatibility for ' + file);
    if (file.endsWith('/client.js')) clients.push([url, adapted.source]);
  }
  for (const [url, source] of clients) {
    writeFileSync(url, '// Modified by Fish: show_view retains schema validation without an aggregate byte limit.\n' + source);
  }
}

if (import.meta.main) prepareViewClients(new URL('../app/build/nodejs-project/node_modules/', import.meta.url));
