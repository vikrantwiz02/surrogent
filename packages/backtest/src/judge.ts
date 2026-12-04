import { cpSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execa } from 'execa';
import type { BacktestTask } from './dataset.js';
import { cachePathFor } from './snapshot.js';
import { safeWrite, setupAndTest } from './validate.js';

// Checks out `sha` in a temp copy of the snapshot, overlays the hidden tests from the
// fix commit and runs setup then tests through the credential sandbox.
export async function judgeRound(task: BacktestTask, snapshotDir: string, sha: string, cacheDir: string): Promise<boolean> {
  const tmp = mkdtempSync(join(tmpdir(), 'surrogent-judge-'));
  try {
    const dir = join(tmp, 'work');
    cpSync(snapshotDir, dir, { recursive: true, verbatimSymlinks: true });
    // The agent could have planted hooks or config in the copied .git: neutralise both.
    const env = { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' };
    const g = ['-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false'];
    await execa('git', [...g, 'checkout', '-q', '-f', '--detach', sha], { cwd: dir, env });
    await execa('git', [...g, 'clean', '-qfdx'], { cwd: dir, env });
    const cache = cachePathFor(task.repo, cacheDir);
    for (const f of task.test_files) {
      const r = await execa('git', ['-C', cache, 'show', `${task.fix}:${f}`], { encoding: 'buffer', reject: false });
      if (r.exitCode !== 0) throw new Error(`test file missing in fix commit: ${f}`);
      safeWrite(dir, f, Buffer.from(r.stdout));
    }
    return await setupAndTest(dir, task);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}
