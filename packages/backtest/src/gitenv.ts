import { mkdtempSync } from 'node:fs';
import { join } from 'node:path';
import { execa } from 'execa';

// Git calls that touch repos an agent could have written to. Nothing from the parent
// environment is passed (no tokens, no agent sockets), and no user, system or repo-level
// config is read for the work-tree repo we create ourselves.
export function isoEnv(home: string): Record<string, string> {
  const env: Record<string, string> = { HOME: home, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1',
    GIT_TERMINAL_PROMPT: '0', LC_ALL: 'C' };
  if (process.env.PATH) env.PATH = process.env.PATH;
  return env;
}

export async function isoGit(cwd: string, args: string[], home: string, extraEnv: Record<string, string> = {}): Promise<string> {
  const r = await execa('git', args, { cwd, env: { ...isoEnv(home), ...extraEnv }, extendEnv: false });
  return r.stdout;
}

/** A fresh bare repo in `tmp` holding every ref and HEAD of `snapshot`. Never reads the snapshot's config. */
export async function trustedCopy(snapshot: string, tmp: string): Promise<string> {
  const home = mkdtempSync(join(tmp, 'home-'));
  const repo = join(tmp, 'trusted.git');
  await isoGit(tmp, ['init', '-q', '--bare', '--template=', repo], home);
  await isoGit(repo, ['-c', 'protocol.file.allow=always', 'fetch', '-q', '--no-tags', snapshot,
    '+refs/*:refs/snap/*', '+HEAD:refs/snap/HEAD'], home);
  return repo;
}
