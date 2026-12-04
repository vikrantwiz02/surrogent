import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, describe, expect, it } from 'vitest';
import { parse } from 'yaml';
import { assertReadOnlyGh, harvest, type GhRunner } from '../src/harvest.js';

const A = 'a'.repeat(40); const F = 'f'.repeat(40);
const calls: string[][] = [];
const gh: GhRunner = async (args) => {
  calls.push(args);
  if (args[0] === 'pr' && args[1] === 'list') return JSON.stringify([
    { number: 7, mergeCommit: { oid: F }, closingIssuesReferences: [{ number: 3 }], files: [{ path: 'src/a.py' }, { path: 'tests/test_a.py' }] },
    { number: 8, mergeCommit: { oid: F }, closingIssuesReferences: [], files: [{ path: 'tests/test_b.py' }] },
    { number: 9, mergeCommit: { oid: F }, closingIssuesReferences: [{ number: 4 }], files: [{ path: 'src/c.py' }] },
  ]);
  if (args[0] === 'api') return JSON.stringify({ parents: [{ sha: A }] });
  if (args[0] === 'issue' && args[1] === 'view') return JSON.stringify({ title: 'Crash on empty input', body: 'It crashes.' });
  throw new Error(`unexpected ${args.join(' ')}`);
};
const out = mkdtempSync(join(tmpdir(), 'bt-harvest-'));
afterAll(() => rmSync(out, { recursive: true, force: true }));

describe('harvest', () => {
  it('writes draft YAMLs for merged PRs that link an issue and change tests', async () => {
    const written = await harvest({ repo: 'o/r', limit: 10, out }, gh);
    expect(written).toHaveLength(1);
    expect(readdirSync(out)).toHaveLength(1);
    const y = parse(readFileSync(written[0], 'utf8')) as Record<string, unknown>;
    expect(y).toMatchObject({ repo: 'https://github.com/o/r', base: A, fix: F, test_files: ['tests/test_a.py'], test_command: '' });
    expect(String(y.issue)).toContain('Crash on empty input');
    expect(String(y.id)).toMatch(/o-r-7/);
  });
  it('only makes read-only gh calls', () => {
    for (const c of calls) expect(() => assertReadOnlyGh(c)).not.toThrow();
    expect(() => assertReadOnlyGh(['pr', 'merge', '1'])).toThrow();
    expect(() => assertReadOnlyGh(['pr', 'comment', '1'])).toThrow();
    expect(() => assertReadOnlyGh(['api', '-X', 'POST', 'x'])).toThrow();
    expect(() => assertReadOnlyGh(['api', 'x', '-f', 'a=b'])).toThrow();
    expect(() => assertReadOnlyGh(['issue', 'create'])).toThrow();
  });
});
