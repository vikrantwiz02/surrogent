import { describe, it, expect, afterEach } from 'vitest';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir, homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadProfiles, matchProfiles } from '../src/profiles.js';

const here = dirname(fileURLToPath(import.meta.url));
const base = join(here, 'fixtures/profiles');
const overlay = join(here, 'fixtures/overlay');
const overlayBase = join(here, 'fixtures/overlay-base');
const orgs = join(here, 'fixtures/orgs');
const tmps: string[] = [];
afterEach(() => { while (tmps.length) rmSync(tmps.pop()!, { recursive: true, force: true }); });

function tmpProfile(files: Record<string, string>): string {
  const root = mkdtempSync(join(tmpdir(), 'brain-'));
  tmps.push(root);
  mkdirSync(join(root, 'p'));
  for (const [f, c] of Object.entries(files)) writeFileSync(join(root, 'p', f), c);
  return root;
}

describe('matchProfiles', () => {
  const profiles = loadProfiles([base]);
  it('matches repo pattern', () => {
    expect(matchProfiles(profiles, { repo: 'acme/acme-cli' }).map(p => p.name)).toContain('acme');
    expect(matchProfiles(profiles, { repo: 'acmeapp/x' })).toEqual([]);
  });
  it('matches folder glob with ~', () => {
    const r = matchProfiles(profiles, { folder: join(homedir(), 'Documents/Acme/project-x') });
    expect(r.map(p => p.name)).toEqual(['acme']);
  });
  it('named profile is added', () => {
    expect(matchProfiles(profiles, { named: ['gsoc'] }).map(p => p.name)).toEqual(['gsoc']);
  });
  it('stacks program before org', () => {
    const r = matchProfiles(profiles, { repo: 'example-org/example-repo' });
    expect(r.map(p => p.name)).toEqual(['gsoc', 'example-org']);
    expect(matchProfiles([...profiles].reverse(), { repo: 'example-org/example-repo' }).map(p => p.name))
      .toEqual(['gsoc', 'example-org']);
  });
  it('orders profiles of the same layer by name', () => {
    const two = loadProfiles([orgs]);
    const r = matchProfiles([...two].reverse(), { repo: 'shared/x' });
    expect(r.map(p => p.name)).toEqual(['alpha-org', 'zeta-org']);
  });
});

describe('loadProfiles', () => {
  it('skips folders starting with _', () => {
    expect(loadProfiles([base]).map(p => p.name)).not.toContain('_template');
  });
  it('fills checklist layer and source from the profile', () => {
    const gsoc = loadProfiles([base]).find(p => p.name === 'gsoc')!;
    expect(gsoc.checklist[0]).toMatchObject({ id: 'gsoc-proposal', layer: 'program', source: 'gsoc' });
  });
  it('bad yaml names the file', () => {
    const root = tmpProfile({ 'match.yaml': 'layer: [unclosed', 'rules.md': 'x' });
    expect(() => loadProfiles([root])).toThrow(join(root, 'p', 'match.yaml'));
  });
  it('missing rules.md names the file', () => {
    const root = tmpProfile({ 'match.yaml': 'layer: org' });
    expect(() => loadProfiles([root])).toThrow(join(root, 'p', 'rules.md'));
  });
  it('missing checklist.yaml is an empty list', () => {
    const root = tmpProfile({ 'match.yaml': 'layer: org', 'rules.md': 'x' });
    expect(loadProfiles([root])[0].checklist).toEqual([]);
  });
  it('unknown layer throws with the value', () => {
    const root = tmpProfile({ 'match.yaml': 'layer: galaxy', 'rules.md': 'x' });
    expect(() => loadProfiles([root])).toThrow(/galaxy/);
  });
  it('ignores a dir that does not exist', () => {
    expect(loadProfiles([base, join(base, 'nope')]).length).toBeGreaterThan(0);
  });
  it('overlay merges', () => {
    const merged = loadProfiles([overlayBase, overlay]).find(p => p.name === 'gsoc')!;
    expect(matchProfiles(loadProfiles([overlayBase]), { repo: 'example-org/example-repo' })).toEqual([]);
    expect(matchProfiles([merged], { repo: 'example-org/example-repo' })).toHaveLength(1);
    const a = merged.rules.indexOf('# GSoC rules');
    const b = merged.rules.indexOf('## Owner additions');
    const c = merged.rules.indexOf('# Overlay rules');
    expect(a).toBeGreaterThanOrEqual(0);
    expect(b).toBeGreaterThan(a);
    expect(c).toBeGreaterThan(b);
    expect(merged.checklist.map(i => i.id)).toEqual(['gsoc-proposal', 'gsoc-extra']);
    expect(merged.checklist[0]).toMatchObject({ weight: 5, gate: true });
  });
});
