// Native-addon entry points that cannot load on iOS, redirected to JavaScript
// stand-ins in shims/ at module resolution, so engine files stay untouched.
//
// Built-in plugins (plugins/ios-host/pins.json `builtin`) ship in the engine's own
// node_modules. The plugin manager finds their bundle there, but the loader imports
// their components from the profile folder, which holds none of them: a lookup
// that fails there is tried again from the engine's folder. A copy the profile
// installed itself at the shipped version still wins, being found first; an older
// one is removed on start (stale-copies.mjs). DSH's own packages get the same retry,
// for a plugin whose old copy of one was removed then too.
import { fileURLToPath } from 'node:url';
import { existsSync, readFileSync } from 'node:fs';
import { registerHooks } from 'node:module';
import { isOfficial } from './stale-copies.mjs';
import { patchInstalledModule } from './package-compatibility.mjs';

export const REDIRECTS = {
  '@deepseek-ai/node-addon-system/flock': new URL('../shims/flock.mjs', import.meta.url).href,
  '@vscode/ripgrep': new URL('../shims/ripgrep.mjs', import.meta.url).href,
  sharp: new URL('../shims/sharp.mjs', import.meta.url).href,
};

const pins = JSON.parse(readFileSync(new URL('../plugins/ios-host/pins.json', import.meta.url), 'utf8'));
export const BUILTIN_PACKAGES = new Set(Object.entries(pins).filter(([, pin]) => pin.builtin === true).map(([name]) => name));
/** Packages a failed lookup retries from the engine: the builtins, and DSH's own, whose old
 * copies leave the profile on start (stale-copies.mjs). */
const fromEngine = (name) => name !== undefined && (BUILTIN_PACKAGES.has(name) || isOfficial(name));
/** Where the engine's own dependencies resolve from. */
export const ENGINE_PARENT = new URL('../package.json', import.meta.url).href;

const ENGINE_ROOT = new URL('../', import.meta.url).href;
const ENGINE_MODULES = new URL('../node_modules/', import.meta.url).href;

/** A file inside a DSH package: the package's folder, its name, and the path in it (the innermost one). */
const IN_OFFICIAL = /^(file:.*\/(@deepseek-ai\/dsh(?:-[^/]+)?)\/)(.+)$/;
const versions = new Map();
const versionAt = (folder) => {
  if (!versions.has(folder)) {
    let version;
    try {
      version = JSON.parse(readFileSync(new URL('package.json', folder), 'utf8')).version;
    } catch {}
    if (versions.size >= 256) versions.clear();
    versions.set(folder, version);
  }
  return versions.get(folder);
};
const shipped = new Map();
/** The engine's own file for `url` when it lies in a copy of a DSH package the engine ships at that version. */
export function shippedFile(url) {
  if (!url.startsWith('file:') || url.startsWith(ENGINE_ROOT) || !url.includes('/@deepseek-ai/dsh')
      || /[?#]|%2f|%5c/i.test(url)) return undefined;
  const match = IN_OFFICIAL.exec(url);
  if (match === null) return undefined;
  if (!shipped.has(url)) {
    const [, folder, name, rest] = match;
    const own = `${ENGINE_MODULES}${name}/`;
    if (!isOfficial(name) || rest.includes('node_modules/')) return undefined;
    const version = versionAt(own);
    const file = `${own}${rest}`;
    if (shipped.size >= 2048) shipped.clear();
    shipped.set(url, typeof version === 'string' && version.length > 0 && versionAt(folder) === version && existsSync(fileURLToPath(file)) ? file : undefined);
  }
  return shipped.get(url);
}

/** `pkg/sub` → `pkg`, `@scope/pkg/sub` → `@scope/pkg`; relative and URL specifiers → undefined. */
export function packageOf(specifier) {
  if (/^(\.|\/|[a-z][a-z0-9+.-]*:)/i.test(specifier)) return undefined;
  const parts = specifier.split('/');
  return specifier.startsWith('@') ? parts.slice(0, 2).join('/') : parts[0];
}

let installed = false;
export function installModuleRedirects() {
  if (installed) return;
  installed = true;
  registerHooks({
    load(url, context, nextLoad) {
      return patchInstalledModule(url, nextLoad(url, context));
    },
    resolve(specifier, context, nextResolve) {
      const url = REDIRECTS[specifier];
      if (url) return { url, format: 'module', shortCircuit: true };
      try {
        // A linked, incomplete copy of the exact shipped version must not break every plugin.
        const resolved = nextResolve(specifier, context);
        const own = shippedFile(resolved.url);
        return own === undefined ? resolved : { ...resolved, url: own };
      } catch (error) {
        if (error?.code !== 'ERR_MODULE_NOT_FOUND' || !fromEngine(packageOf(specifier)) || context.parentURL === ENGINE_PARENT) throw error;
        return nextResolve(specifier, { ...context, parentURL: ENGINE_PARENT });
      }
    },
  });
}
