import { describe, it, expect, afterEach } from 'vitest';
import { mkdtempSync, writeFileSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir, homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadConfig } from '../src/config.js';

const real = join(dirname(fileURLToPath(import.meta.url)), '../../../config/config.yaml');
const tmps: string[] = [];
afterEach(() => { while (tmps.length) rmSync(tmps.pop()!, { recursive: true, force: true }); });
function write(text: string): string {
  const d = mkdtempSync(join(tmpdir(), 'cfg-')); tmps.push(d);
  const p = join(d, 'config.yaml'); writeFileSync(p, text); return p;
}

describe('loadConfig', () => {
  it('loads the shipped config and expands ~', () => {
    const c = loadConfig(real);
    expect(c.roles.reviewer2).toEqual({ model: 'fable', effort: 'high' });
    expect(c.limits).toEqual({ maxRounds: 5, plateauRounds: 2 });
    expect(c.attribution).toBe('ask');
    expect(c.profileDirs).toEqual([join(homedir(), '.surrogent/public/profiles')]);
  });
  it('config defaults are not used silently', () => {
    const text = readFileSync(real, 'utf8').replace(/ {2}grader:.*\n/, '');
    expect(() => loadConfig(write(text))).toThrow(/grader/);
  });
  it('rejects bad attribution and non-positive limits', () => {
    const t = readFileSync(real, 'utf8');
    expect(() => loadConfig(write(t.replace('attribution: ask', 'attribution: maybe')))).toThrow(/attribution/);
    expect(() => loadConfig(write(t.replace('maxRounds: 5', 'maxRounds: 0')))).toThrow(/maxRounds/);
  });
});
