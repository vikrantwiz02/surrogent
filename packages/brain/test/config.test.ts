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
    expect(c.roles.reviewer2).toEqual({ model: 'opus', effort: 'high' });
    expect(c.limits).toEqual({ maxRounds: 5, plateauRounds: 2 });
    expect(c.attribution).toBe('ask');
    expect(c.autonomy).toEqual({ default: 'ask' });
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
  it('autonomy.default is ask when the config leaves it out, and must be a known level', () => {
    const t = readFileSync(real, 'utf8');
    const without = t.replace(/^autonomy:\n(?: {2}.*\n)+/m, '');
    expect(without).not.toMatch(/^\s*autonomy/m);
    expect(loadConfig(write(without)).autonomy).toEqual({ default: 'ask' });
    expect(loadConfig(write(`${without}autonomy:\n  default: review\n`)).autonomy).toEqual({ default: 'review' });
    expect(() => loadConfig(write(`${without}autonomy:\n  default: always\n`))).toThrow(/autonomy\.default/);
    expect(() => loadConfig(write(`${without}autonomy:\n  defualt: review\n`))).toThrow(/autonomy/);
  });
});
