import { existsSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { isAbsolute, join, resolve } from 'node:path';
import { execa } from 'execa';
import { repairCache } from './cachemode.js';

function sourceOf(url: string): string {
  return !/^[a-z][a-z0-9+.-]*:\/\//i.test(url) && !/^[^/@]+@[^/:]+:/.test(url) && !isAbsolute(url) && existsSync(url)
    ? resolve(url) : url;
}

// Where cacheRepo keeps the bare clone of `url`. No network, no checks.
export function cachePathFor(url: string, cacheDir: string): string {
  const name = sourceOf(url).replace(/\.git$/, '').replace(/^[a-z][a-z0-9+.-]*:\/\//i, '')
    .replace(/[^A-Za-z0-9._-]+/g, '_').replace(/^[._]+/, '') || 'repo';
  return join(resolve(cacheDir), `${name}.git`);
}

// Bare clone cached under a sanitized name; local paths work too. Reused with a fetch.
export async function cacheRepo(url: string, cacheDir: string): Promise<string> {
  repairCache(cacheDir);
  const source = sourceOf(url);
  const path = cachePathFor(url, cacheDir);
  if (existsSync(join(path, 'HEAD'))) {
    await execa('git', ['-C', path, 'fetch', '--prune', '--tags', 'origin', '+refs/heads/*:refs/heads/*']);
  } else {
    mkdirSync(resolve(cacheDir), { recursive: true });
    await execa('git', ['clone', '--bare', source, path]);
  }
  return path;
}

// Writes the exact tree of `sha` into `dest` (no export-ignore/export-subst) with one
// local commit "base" and no other history.
export async function snapshotAt(cachePath: string, sha: string, dest: string): Promise<void> {
  if (existsSync(dest) && readdirSync(dest).length > 0) throw new Error(`snapshot dest is not empty: ${dest}`);
  mkdirSync(dest, { recursive: true });
  const absDest = realpathSync(dest);
  const tmp = mkdtempSync(join(tmpdir(), 'surrogent-index-'));
  try {
    const env = { GIT_INDEX_FILE: join(tmp, 'index'), GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' };
    const gd = ['--git-dir', resolve(cachePath), '--work-tree', absDest, '-c', 'core.autocrlf=false'];
    await execa('git', [...gd, 'read-tree', sha], { env });
    await execa('git', [...gd, 'checkout-index', '-a'], { env });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  // Isolated config: no global excludes, hooks or template dir can change or act on the snapshot.
  const iso = { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' };
  await execa('git', ['init', '-q', '--template='], { cwd: dest, env: iso });
  await execa('git', ['add', '-A'], { cwd: dest, env: iso });
  // Throwaway local repo, never pushed: neutral identity.
  await execa('git', ['-c', 'user.name=surrogent-snapshot', '-c', 'user.email=snapshot@localhost',
    '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null', 'commit', '-q', '--no-verify',
    '--allow-empty', '-m', 'base'], { cwd: dest, env: iso });
}
