import { cpSync, existsSync, lstatSync, mkdtempSync, readdirSync, realpathSync, rmSync, unlinkSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execa } from 'execa';

const here = dirname(fileURLToPath(import.meta.url));

export interface HermeticHome { home: string; cleanup: () => void }
export interface HomeOptions { overlay?: string; skipClaudeCheck?: boolean; installer?: string }

/**
 * A throwaway HOME with Surrogent installed by the public install.sh, so a backtest run sees
 * the skill and the brain but none of the owner's plugins, hooks, MCP servers, settings or
 * memory. Removed by cleanup(), and on SIGINT, SIGTERM and SIGHUP (then the signal is raised again).
 * No credential is ever written here: auth is CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY, passed in the environment.
 */
export async function prepareHome(opts: HomeOptions = {}): Promise<HermeticHome> {
  const root = process.env.SURROGENT_HOME ?? resolve(here, '../../..');
  const installer = opts.installer ?? join(root, 'install.sh');
  const home = realpathSync(mkdtempSync(join(tmpdir(), 'surrogent-home-')));
  const real = homedir();
  if (home === real || home.startsWith(real + '/.claude') || home.startsWith(real + '/.surrogent')) {
    rmSync(home, { recursive: true, force: true });
    throw new Error(`refusing: temp HOME ${home} overlaps the real home`);
  }
  const sigs: NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];
  const handlers = new Map<NodeJS.Signals, () => void>();
  let done = false;
  const cleanup = () => {
    if (done) return;
    done = true;
    for (const [s, h] of handlers) process.removeListener(s, h);
    // A process the run left behind can still be writing here (ENOTEMPTY); retry, and never let cleanup fail the run.
    try { rmSync(home, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch (e) {
      console.warn(`warning: could not remove the temp HOME ${home}: ${(e as Error).message}`);
    }
  };
  for (const s of sigs) { const h = () => { cleanup(); process.kill(process.pid, s); }; handlers.set(s, h); process.on(s, h); }
  try {
    // Minimal env for the installer: toolchain locations only, no credentials.
    const env: Record<string, string> = { HOME: home };
    for (const k of ['PATH', 'TMPDIR', 'LANG', 'PNPM_HOME']) if (process.env[k]) env[k] = process.env[k]!;
    if (!env.PNPM_HOME) {
      for (const p of [join(real, 'Library/pnpm'), join(real, '.local/share/pnpm')]) if (existsSync(p)) { env.PNPM_HOME = p; break; }
    }
    if (opts.skipClaudeCheck) env.SURROGENT_SKIP_CLAUDE_CHECK = '1'; // tests only
    const args = [installer, ...(opts.overlay ? ['--overlay', resolve(opts.overlay)] : [])];
    const r = await execa('bash', args, { env, extendEnv: false, reject: false, stdin: 'ignore' });
    if (r.exitCode !== 0) throw new Error(`install.sh failed for the backtest home (exit ${r.exitCode}): ${r.stderr || r.stdout}`);
    if (opts.overlay) detachOverlay(join(home, '.surrogent'), realpathSync(resolve(opts.overlay)));
    return { home, cleanup };
  } catch (e) {
    cleanup();
    throw e;
  }
}

/**
 * install.sh links ~/.surrogent/personal, config.yaml and lessons into the owner's private overlay.
 * A backtest run may read them but must never write into them, so every top-level link that
 * resolves into the overlay is replaced by a copy. The copy leaves out the overlay's .git and
 * backtest/ folders (git history and the task files, which name the fix commits).
 */
export function detachOverlay(surDir: string, overlayReal: string): void {
  const inside = (p: string) => p === overlayReal || p.startsWith(overlayReal + '/');
  for (const name of readdirSync(surDir)) {
    const link = join(surDir, name);
    if (!lstatSync(link).isSymbolicLink()) continue;
    const target = realpathSync(link);
    if (!inside(target)) continue;
    unlinkSync(link);
    const skip = new Set([join(overlayReal, '.git'), join(overlayReal, 'backtest')]);
    cpSync(target, link, { recursive: true, dereference: true, filter: (src) => !skip.has(src) });
  }
}
