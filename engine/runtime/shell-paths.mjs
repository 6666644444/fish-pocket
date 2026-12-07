import path from 'node:path';
import { realpathSync } from 'node:fs';

// just-bash mounts one host root, with POSIX paths inside it. Match Node's
// resolution of '/' on Windows; another drive or UNC share is not that root.
export function shellPath(value) {
  if (process.platform !== 'win32' || value === undefined || !path.win32.isAbsolute(value) || value.startsWith('/') && !value.startsWith('//')) return value;
  let resolved = path.resolve(value);
  const hostRoot = path.resolve('/').toLowerCase();
  const verifyRoot = (candidate) => {
    const root = path.parse(candidate).root;
    if (root.toLowerCase() !== hostRoot) throw new Error('Shell path is outside the mounted host drive');
    return root;
  };
  verifyRoot(resolved);
  // DOS aliases differ lexically from the directory names used by the
  // sandbox's mount matcher. Resolve an alias before entering that namespace.
  try { resolved = realpathSync.native(resolved); } catch { /* shell reports nonexistent paths */ }
  const root = verifyRoot(resolved);
  return `/${resolved.slice(root.length).split('\\').join('/')}`;
}
