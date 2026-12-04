import { lstatSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execa } from 'execa';
import type { BacktestTask } from './dataset.js';
import { cacheRepo, snapshotAt } from './snapshot.js';

// Writes `data` at base/rel without following symlinks or leaving base.
export function safeWrite(base: string, rel: string, data: Buffer): void {
  const realBase = realpathSync(base);
  const parts = rel.split('/').filter(Boolean);
  let cur = realBase;
  for (const part of parts.slice(0, -1)) {
    cur = join(cur, part);
    let st;
    try { st = lstatSync(cur); } catch { mkdirSync(cur); continue; }
    if (st.isSymbolicLink() || !st.isDirectory()) throw new Error(`refusing to write test file through symlink or non-directory: ${rel}`);
  }
  const parent = realpathSync(cur);
  if (parent !== realBase && !parent.startsWith(realBase + sep)) throw new Error(`test file escapes snapshot: ${rel}`);
  const target = join(parent, parts[parts.length - 1]);
  try {
    if (lstatSync(target).isDirectory()) throw new Error(`test file path is a directory: ${rel}`);
    rmSync(target, { force: true });
  } catch (e) { if ((e as NodeJS.ErrnoException).code !== 'ENOENT') throw e; }
  writeFileSync(target, data, { flag: 'wx' });
}

const here = dirname(fileURLToPath(import.meta.url));

function runChecksPath(): string {
  const root = process.env.SURROGENT_HOME ?? resolve(here, '../../..');
  return join(root, 'skill/surrogent/scripts/run-checks.sh');
}

// Runs a project command through the credential sandbox; true when it passed.
async function passes(dir: string, command: string): Promise<boolean> {
  const r = await execa('bash', [runChecksPath(), dir, 'sh', '-c', command], { reject: false });
  if (r.exitCode === 2) throw new Error(`run-checks.sh failed to run: ${r.stderr}`);
  try {
    return (JSON.parse(r.stdout.trim().split('\n').pop() ?? '') as { ok: boolean }).ok === true;
  } catch {
    throw new Error(`run-checks.sh gave unreadable output: ${r.stdout} ${r.stderr}`);
  }
}

export async function setupAndTest(dir: string, task: BacktestTask): Promise<boolean> {
  if (task.setup_command && !(await passes(dir, task.setup_command))) return false;
  return passes(dir, task.test_command);
}

export async function validateTask(task: BacktestTask, cacheDir: string): Promise<{ valid: boolean; reason?: string }> {
  const cache = await cacheRepo(task.repo, cacheDir);
  const tmp = mkdtempSync(join(tmpdir(), 'surrogent-validate-'));
  try {
    const contents: Record<string, Buffer> = {};
    for (const f of task.test_files) {
      const r = await execa('git', ['-C', cache, 'show', `${task.fix}:${f}`], { encoding: 'buffer', reject: false });
      if (r.exitCode !== 0) return { valid: false, reason: `test file missing in fix commit: ${f}` };
      contents[f] = Buffer.from(r.stdout);
    }
    const base = join(tmp, 'base');
    await snapshotAt(cache, task.base, base);
    for (const [f, data] of Object.entries(contents)) {
      safeWrite(base, f, data);
    }
    if (await setupAndTest(base, task)) return { valid: false, reason: 'hidden tests already pass on base' };
    const fix = join(tmp, 'fix');
    await snapshotAt(cache, task.fix, fix);
    if (!(await setupAndTest(fix, task))) return { valid: false, reason: 'hidden tests fail on fix' };
    return { valid: true };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}
