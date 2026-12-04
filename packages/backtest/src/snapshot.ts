import { existsSync, mkdirSync, readdirSync } from 'node:fs';
import { isAbsolute, join, resolve } from 'node:path';
import { execa } from 'execa';

// Bare clone cached under a sanitized name; local paths work too. Reused with a fetch.
export async function cacheRepo(url: string, cacheDir: string): Promise<string> {
  const source = !/^[a-z][a-z0-9+.-]*:\/\//i.test(url) && !/^[^/@]+@[^/:]+:/.test(url) && !isAbsolute(url) && existsSync(url)
    ? resolve(url) : url;
  const name = source.replace(/\.git$/, '').replace(/^[a-z][a-z0-9+.-]*:\/\//i, '')
    .replace(/[^A-Za-z0-9._-]+/g, '_').replace(/^[._]+/, '') || 'repo';
  const path = join(resolve(cacheDir), `${name}.git`);
  if (existsSync(join(path, 'HEAD'))) {
    await execa('git', ['-C', path, 'fetch', '--prune', '--tags', 'origin', '+refs/heads/*:refs/heads/*']);
  } else {
    mkdirSync(resolve(cacheDir), { recursive: true });
    await execa('git', ['clone', '--bare', source, path]);
  }
  return path;
}

// Writes the tree at `sha` into `dest` with one local commit "base" and no other history.
export async function snapshotAt(cachePath: string, sha: string, dest: string): Promise<void> {
  if (existsSync(dest) && readdirSync(dest).length > 0) throw new Error(`snapshot dest is not empty: ${dest}`);
  mkdirSync(dest, { recursive: true });
  const archive = execa('git', ['-C', cachePath, 'archive', sha], { encoding: 'buffer', buffer: true });
  const { stdout } = await archive;
  await execa('tar', ['-x', '-C', dest], { input: stdout });
  await execa('git', ['init', '-q'], { cwd: dest });
  await execa('git', ['add', '-A'], { cwd: dest });
  // Throwaway local repo, never pushed: neutral identity.
  await execa('git', ['-c', 'user.name=surrogent-snapshot', '-c', 'user.email=snapshot@localhost',
    '-c', 'commit.gpgsign=false', 'commit', '-q', '--allow-empty', '-m', 'base'], { cwd: dest });
}
