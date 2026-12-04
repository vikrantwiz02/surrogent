import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execa } from 'execa';
import type { BacktestTask } from './dataset.js';
import { isoEnv, isoGit } from './gitenv.js';
import { cachePathFor } from './snapshot.js';
import { safeWrite, setupAndTest } from './validate.js';

// Builds the round's tree in a fresh repo (never the agent's .git, never its config, hooks,
// attributes or filter drivers), overlays the hidden tests from the fix commit and runs setup
// then tests through the credential sandbox.
export async function judgeRound(task: BacktestTask, snapshotDir: string, sha: string, cacheDir: string): Promise<boolean> {
  const tmp = mkdtempSync(join(tmpdir(), 'surrogent-judge-'));
  try {
    const home = join(tmp, 'home'); mkdirSync(home);
    const dir = join(tmp, 'work');
    await isoGit(tmp, ['init', '-q', '--template=', dir], home);
    await isoGit(dir, ['-c', 'protocol.file.allow=always', 'fetch', '-q', '--no-tags', snapshotDir, sha], home);
    await isoGit(dir, ['read-tree', sha], home);
    await isoGit(dir, ['-c', 'core.attributesFile=/dev/null', '-c', 'core.autocrlf=false', 'checkout-index', '-a', '-f'], home);
    await isoGit(dir, ['-c', 'user.name=surrogent-judge', '-c', 'user.email=judge@localhost', '-c', 'commit.gpgsign=false',
      'commit', '-q', '--no-verify', '--allow-empty', '-m', 'judge'], home);
    const cache = cachePathFor(task.repo, cacheDir);
    for (const f of task.test_files) {
      const r = await execa('git', ['-C', cache, 'show', `${task.fix}:${f}`], { encoding: 'buffer', reject: false, env: isoEnv(home), extendEnv: false });
      if (r.exitCode !== 0) throw new Error(`test file missing in fix commit: ${f}`);
      safeWrite(dir, f, Buffer.from(r.stdout));
    }
    return await setupAndTest(dir, task);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}
