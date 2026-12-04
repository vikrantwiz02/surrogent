import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { loadTasks, type BacktestTask } from '../src/dataset.js';
import { cacheRepo, snapshotAt } from '../src/snapshot.js';
import { validateTask } from '../src/validate.js';
import { fillSettings } from '../src/settings.js';

// Test-only escape hatch: run-checks.sh documents SURROGENT_CHECKS_NO_SANDBOX=1 for
// environments where sandbox-exec cannot nest; the fixture tests are local sh scripts.
process.env.SURROGENT_CHECKS_NO_SANDBOX = '1';

let tmp: string, repo: string, cacheDir: string, baseSha: string, fixSha: string, breakSha: string;
const git = (cwd: string, ...a: string[]) =>
  execFileSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@localhost', ...a], { cwd, encoding: 'utf8' }).trim();

beforeAll(() => {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), 'bt-test-')));
  repo = join(tmp, 'fixture'); cacheDir = join(tmp, 'cache');
  mkdirSync(repo);
  git(repo, 'init', '-q');
  writeFileSync(join(repo, 'value.txt'), 'bug\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'one');
  writeFileSync(join(repo, 'notes.txt'), 'history\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'two');
  baseSha = git(repo, 'rev-parse', 'HEAD');
  writeFileSync(join(repo, 'value.txt'), 'fixed\n');
  mkdirSync(join(repo, 'tests'));
  writeFileSync(join(repo, 'tests/test.sh'), 'grep -qx fixed value.txt\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'fix');
  fixSha = git(repo, 'rev-parse', 'HEAD');
  writeFileSync(join(repo, 'value.txt'), 'broken again\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'break');
  breakSha = git(repo, 'rev-parse', 'HEAD');
});
afterAll(() => rmSync(tmp, { recursive: true, force: true }));

const task = (over: Partial<BacktestTask> = {}): BacktestTask => ({
  id: 't1', repo, base: baseSha, fix: fixSha, issue: 'value is wrong',
  test_files: ['tests/test.sh'], test_command: 'sh tests/test.sh', kind: 'bugfix', ...over,
});

describe('snapshotAt', () => {
  it('snapshot has no history', async () => {
    const cache = await cacheRepo(repo, cacheDir);
    const dest = join(tmp, 'snap');
    await snapshotAt(cache, baseSha, dest);
    expect(git(dest, 'log', '--oneline').split('\n')).toHaveLength(1);
    expect(git(dest, 'log', '--format=%an %ae %s')).toBe('surrogent-snapshot snapshot@localhost base');
  });
  it('rejects a non-empty dest, accepts an empty one', async () => {
    const cache = await cacheRepo(repo, cacheDir);
    const full = join(tmp, 'full'); mkdirSync(full); writeFileSync(join(full, 'x'), '1');
    await expect(snapshotAt(cache, baseSha, full)).rejects.toThrow(/not empty/);
    const empty = join(tmp, 'empty'); mkdirSync(empty);
    await snapshotAt(cache, baseSha, empty);
  });
});

describe('cacheRepo', () => {
  it('reuses the bare clone and fetches new commits', async () => {
    const a = await cacheRepo(repo, cacheDir);
    writeFileSync(join(repo, 'later.txt'), 'x'); git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'later');
    const head = git(repo, 'rev-parse', 'HEAD');
    const b = await cacheRepo(repo, cacheDir);
    expect(b).toBe(a);
    expect(git(a, 'cat-file', '-t', head)).toBe('commit');
  });
});

describe('validateTask', () => {
  it('valid task passes', async () => {
    expect(await validateTask(task(), cacheDir)).toEqual({ valid: true });
  });
  it('task whose tests pass on base is invalid', async () => {
    expect(await validateTask(task({ test_command: 'true' }), cacheDir))
      .toEqual({ valid: false, reason: 'hidden tests already pass on base' });
  });
  it('task whose tests fail on fix is invalid', async () => {
    const r = await validateTask(task({ fix: breakSha }), cacheDir);
    expect(r).toEqual({ valid: false, reason: 'hidden tests fail on fix' });
  });
  it('reports a test file missing in the fix commit', async () => {
    const r = await validateTask(task({ test_files: ['tests/nope.sh'] }), cacheDir);
    expect(r.valid).toBe(false);
    expect(r.reason).toContain('tests/nope.sh');
  });
});

describe('loadTasks', () => {
  it('empty test_command rejected at load, naming the task id', () => {
    const d = join(tmp, 'tasks'); mkdirSync(d);
    writeFileSync(join(d, 'bad.yml'), [
      'id: bad-1', 'repo: x', 'base: a', 'fix: b', 'issue: i', 'test_files: [t.sh]',
      'test_command: ""', 'kind: bugfix'].join('\n'));
    expect(() => loadTasks(d)).toThrow(/bad-1/);
  });
  it('loads a valid task', () => {
    const d = join(tmp, 'tasks-ok'); mkdirSync(d);
    writeFileSync(join(d, 'a.yaml'), [
      'id: ok-1', 'repo: x', 'base: a', 'fix: b', 'issue: i', 'test_files: [t.sh]',
      'test_command: sh t.sh', 'kind: feature'].join('\n'));
    expect(loadTasks(d).map((t) => t.id)).toEqual(['ok-1']);
  });
});

describe('fillSettings', () => {
  it('denies outward actions and the cache dir with a // absolute path', () => {
    const s = fillSettings(cacheDir) as { permissions: { deny: string[] } };
    expect(s.permissions.deny).toEqual(expect.arrayContaining([
      'Bash(git push:*)', 'Bash(gh pr:*)', 'Bash(gh issue:*)', 'Bash(gh api:*)', 'Bash(curl -X POST:*)', 'WebFetch']));
    expect(s.permissions.deny).toContain(`Read(/${realpathSync(cacheDir)}/**)`);
    expect(JSON.stringify(s)).not.toContain('<cacheDir>');
  });
});
