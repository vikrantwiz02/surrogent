import { describe, it, expect, afterEach } from 'vitest';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir, homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadPersonalIdentity, loadProfiles, matchProfiles, resolveAutonomy, resolveIdentity } from '../src/profiles.js';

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

// root/<name>/<file> for each entry; returns root.
function tmpTree(tree: Record<string, Record<string, string>>): string {
  const root = mkdtempSync(join(tmpdir(), 'brain-id-'));
  tmps.push(root);
  for (const [name, files] of Object.entries(tree)) {
    mkdirSync(join(root, name));
    for (const [f, c] of Object.entries(files)) writeFileSync(join(root, name, f), c);
  }
  return root;
}
const prof = (match: string) => ({ 'match.yaml': match, 'rules.md': 'r' });
const ACME = { name: 'Dev One', email: 'dev@acme.example.com' };
const OSS = { name: 'Dev One', email: 'dev@users.example.com' };
const PROG = { name: 'Dev One', email: 'dev-program@example.com' };
const idYaml = (i: { name: string; email: string }) => `identity: { name: "${i.name}", email: "${i.email}" }\n`;

describe('identity', () => {
  it('a profile reads identity from match.yaml; without it there is none', () => {
    const root = tmpTree({
      acme: prof(`layer: org\nrepos: ["acme/*"]\n${idYaml(ACME)}`),
      gsoc: prof('layer: program\nrepos: ["example-org/*"]\n'),
    });
    const ps = loadProfiles([root]);
    expect(ps.find(p => p.name === 'acme')!.identity).toEqual(ACME);
    expect(ps.find(p => p.name === 'gsoc')!.identity).toBeUndefined();
  });

  it('rejects an identity without an email, a bad email, or an unknown key (a typo must not drop it)', () => {
    for (const bad of [
      'layer: org\nidentity: { name: "Dev One" }\n',
      'layer: org\nidentity: { name: "Dev One", email: "not an email" }\n',
      'layer: org\nidentity: { name: "Dev\\nOne", email: "dev@example.com" }\n',
      'layer: org\nidentiy: { name: "Dev One", email: "dev@example.com" }\n',
    ]) {
      const root = tmpProfile({ 'match.yaml': bad, 'rules.md': 'x' });
      expect(() => loadProfiles([root]), bad).toThrow(join(root, 'p', 'match.yaml'));
    }
  });

  it('most specific layer wins: org over program over _personal', () => {
    const root = tmpTree({
      acme: prof(`layer: org\nrepos: ["acme/*"]\n${idYaml(ACME)}`),
      prog: prof(`layer: program\nrepos: ["acme/*", "example-org/*"]\n${idYaml(PROG)}`),
      plain: prof('layer: program\nrepos: ["*/*"]\n'),
    });
    const ps = loadProfiles([root]);
    expect(resolveIdentity(matchProfiles(ps, { repo: 'acme/x' }), OSS)).toEqual(ACME);
    expect(resolveIdentity(matchProfiles(ps, { repo: 'example-org/x' }), OSS)).toEqual(PROG);
    expect(resolveIdentity(matchProfiles(ps, { repo: 'other/x' }), OSS)).toEqual(OSS);
  });

  it('no identity anywhere resolves to null', () => {
    const ps = loadProfiles([base]);
    expect(resolveIdentity(matchProfiles(ps, { repo: 'example-org/example-repo' }), undefined)).toBeNull();
    expect(resolveIdentity([], undefined)).toBeNull();
  });

  it('two profiles at the same layer with different identities is an error naming both', () => {
    const root = tmpTree({
      'alpha-org': prof(`layer: org\nrepos: ["shared/*"]\n${idYaml(ACME)}`),
      'zeta-org': prof(`layer: org\nrepos: ["shared/*"]\n${idYaml(OSS)}`),
    });
    const m = matchProfiles(loadProfiles([root]), { repo: 'shared/x' });
    expect(() => resolveIdentity(m, PROG)).toThrow(/org.*alpha-org.*dev@acme\.example\.com.*zeta-org.*dev@users\.example\.com/);
  });

  it('two profiles at the same layer with the same identity is not an error', () => {
    const root = tmpTree({
      'alpha-org': prof(`layer: org\nrepos: ["shared/*"]\n${idYaml(ACME)}`),
      'zeta-org': prof(`layer: org\nrepos: ["shared/*"]\n${idYaml(ACME)}`),
    });
    expect(resolveIdentity(matchProfiles(loadProfiles([root]), { repo: 'shared/x' }), undefined)).toEqual(ACME);
  });

  it('a tie below the winning layer does not matter: the more specific layer decides', () => {
    const root = tmpTree({
      acme: prof(`layer: org\nrepos: ["shared/*"]\n${idYaml(ACME)}`),
      p1: prof(`layer: program\nrepos: ["shared/*"]\n${idYaml(PROG)}`),
      p2: prof(`layer: program\nrepos: ["shared/*"]\n${idYaml(OSS)}`),
    });
    expect(resolveIdentity(matchProfiles(loadProfiles([root]), { repo: 'shared/x' }), undefined)).toEqual(ACME);
  });

  it('overlay merge: an overlay identity replaces the public one; without one the public one stays', () => {
    const pub = tmpTree({
      acme: prof(`layer: org\nrepos: ["acme/*"]\n${idYaml(PROG)}`),
      gsoc: prof(`layer: program\nrepos: []\n${idYaml(PROG)}`),
    });
    const over = tmpTree({
      acme: prof(`layer: org\n${idYaml(ACME)}`),
      gsoc: prof('layer: program\nrepos: ["example-org/*"]\n'),
    });
    const ps = loadProfiles([pub, over]);
    expect(ps.find(p => p.name === 'acme')!.identity).toEqual(ACME);
    expect(ps.find(p => p.name === 'gsoc')!.identity).toEqual(PROG);
    // Same name merged from two folders is one profile, never a tie.
    expect(resolveIdentity(matchProfiles(ps, { repo: 'acme/x' }), undefined)).toEqual(ACME);
  });

  it('_personal identity: read from _personal/match.yaml, the overlay over the public one', () => {
    const pub = tmpTree({ _personal: { 'match.yaml': '# identity:\n#   name: You\n#   email: you@example.com\n' } });
    const over = tmpTree({ _personal: { 'match.yaml': idYaml(OSS) } });
    const none = tmpTree({});
    expect(loadPersonalIdentity([pub])).toBeUndefined();
    expect(loadPersonalIdentity([none])).toBeUndefined();
    expect(loadPersonalIdentity([pub, over])).toEqual(OSS);
    const later = tmpTree({ _personal: { 'match.yaml': idYaml(ACME) } });
    expect(loadPersonalIdentity([over, later])).toEqual(ACME);
    expect(loadPersonalIdentity([over, pub])).toEqual(OSS); // a commented-out template removes nothing
    const bad = tmpTree({ _personal: { 'match.yaml': 'layer: org\n' } });
    expect(() => loadPersonalIdentity([bad])).toThrow(join(bad, '_personal', 'match.yaml'));
  });
});

describe('autonomy', () => {
  const resolve = (root: string, repo: string, def: 'ask' | 'review' | 'trusted' | 'full' = 'ask') =>
    resolveAutonomy(matchProfiles(loadProfiles([root]), { repo }), def);

  it('without any setting the level is the config default, ask by default, with no cap', () => {
    const root = tmpTree({ gsoc: prof('layer: program\nrepos: ["example-org/*"]\n') });
    expect(resolve(root, 'example-org/x')).toEqual({ level: 'ask', source: 'config', cap: null, capSource: null });
    expect(resolve(root, 'example-org/x', 'trusted')).toEqual({ level: 'trusted', source: 'config', cap: null, capSource: null });
    expect(resolveAutonomy([], 'review')).toEqual({ level: 'review', source: 'config', cap: null, capSource: null });
  });

  it('a matched profile sets the level', () => {
    const root = tmpTree({ acme: prof('layer: org\nrepos: ["acme/*"]\nautonomy: trusted\n') });
    expect(resolve(root, 'acme/x')).toEqual({ level: 'trusted', source: 'profile:acme', cap: null, capSource: null });
    expect(resolve(root, 'other/x', 'review')).toEqual({ level: 'review', source: 'config', cap: null, capSource: null });
  });

  it('the most specific layer that sets autonomy wins: org over program over config', () => {
    const root = tmpTree({
      acme: prof('layer: org\nrepos: ["acme/*"]\nautonomy: review\n'),
      prog: prof('layer: program\nrepos: ["acme/*", "example-org/*"]\nautonomy: trusted\n'),
      plain: prof('layer: org\nrepos: ["example-org/*"]\n'),
    });
    expect(resolve(root, 'acme/x', 'full')).toMatchObject({ level: 'review', source: 'profile:acme' });
    expect(resolve(root, 'example-org/x')).toMatchObject({ level: 'trusted', source: 'profile:prog' });
  });

  it('two profiles at the winning layer that disagree: the lower level applies', () => {
    const root = tmpTree({
      'alpha-org': prof('layer: org\nrepos: ["shared/*"]\nautonomy: trusted\n'),
      'zeta-org': prof('layer: org\nrepos: ["shared/*"]\nautonomy: review\n'),
    });
    expect(resolve(root, 'shared/x')).toMatchObject({ level: 'review', source: 'profile:zeta-org' });
  });

  it('a cap lowers the level, and never raises it', () => {
    const root = tmpTree({
      acme: prof('layer: org\nrepos: ["acme/*", "low/*"]\nautonomy: trusted\n'),
      gsoc: prof('layer: program\nrepos: ["acme/*"]\nautonomy_cap: review\n'),
      low: prof('layer: org\nrepos: ["low/*"]\nautonomy: ask\nautonomy_cap: trusted\n'),
    });
    expect(resolve(root, 'acme/x')).toEqual({ level: 'review', source: 'profile:acme', cap: 'review', capSource: 'profile:gsoc' });
    expect(resolve(root, 'low/x')).toEqual({ level: 'ask', source: 'profile:low', cap: 'trusted', capSource: 'profile:low' });
  });

  it('a cap also lowers the config default', () => {
    const root = tmpTree({ gsoc: prof('layer: program\nrepos: ["example-org/*"]\nautonomy_cap: review\n') });
    expect(resolve(root, 'example-org/x', 'trusted'))
      .toEqual({ level: 'review', source: 'config', cap: 'review', capSource: 'profile:gsoc' });
  });

  it('the lowest of several caps applies, whatever their layers', () => {
    const root = tmpTree({
      acme: prof('layer: org\nrepos: ["shared/*"]\nautonomy: full\nautonomy_cap: trusted\n'),
      p1: prof('layer: program\nrepos: ["shared/*"]\nautonomy_cap: ask\n'),
      p2: prof('layer: program\nrepos: ["shared/*"]\nautonomy_cap: review\n'),
    });
    expect(resolve(root, 'shared/x')).toEqual({ level: 'ask', source: 'profile:acme', cap: 'ask', capSource: 'profile:p1' });
  });

  it('rejects an unknown level or cap, naming the file', () => {
    for (const bad of [
      'layer: org\nautonomy: yolo\n',
      'layer: org\nautonomy_cap: always\n',
      'layer: org\nautonomy: Trusted\n',
      'layer: org\nautonomy-cap: review\n',
    ]) {
      const root = tmpProfile({ 'match.yaml': bad, 'rules.md': 'x' });
      expect(() => loadProfiles([root]), bad).toThrow(join(root, 'p', 'match.yaml'));
    }
  });

  it('overlay merge: an overlay level replaces the public one; without one the public one stays', () => {
    const pub = tmpTree({
      gsoc: prof('layer: program\nrepos: []\nautonomy_cap: review\n'),
      acme: prof('layer: org\nrepos: []\nautonomy: review\n'),
    });
    const over = tmpTree({
      gsoc: prof('layer: program\nrepos: ["example-org/*"]\n'),
      acme: prof('layer: org\nautonomy: trusted\nautonomy_cap: trusted\n'),
    });
    const ps = loadProfiles([pub, over]);
    expect(ps.find(p => p.name === 'gsoc')).toMatchObject({ autonomyCap: 'review' });
    expect(ps.find(p => p.name === 'gsoc')!.autonomy).toBeUndefined();
    expect(ps.find(p => p.name === 'acme')).toMatchObject({ autonomy: 'trusted', autonomyCap: 'trusted' });
  });

  it('overlay merge: a cap can only be lowered, never raised; the lowest across every folder applies', () => {
    const pub = tmpTree({ gsoc: prof('layer: program\nrepos: []\nautonomy_cap: review\n') });
    const raise = tmpTree({ gsoc: prof('layer: program\nrepos: ["example-org/*"]\nautonomy_cap: full\n') });
    const lower = tmpTree({ gsoc: prof('layer: program\nautonomy_cap: ask\n') });
    expect(loadProfiles([pub, raise]).find(p => p.name === 'gsoc')!.autonomyCap).toBe('review');
    expect(loadProfiles([raise, pub]).find(p => p.name === 'gsoc')!.autonomyCap).toBe('review');
    expect(loadProfiles([pub, lower]).find(p => p.name === 'gsoc')!.autonomyCap).toBe('ask');
    expect(loadProfiles([lower, raise, pub]).find(p => p.name === 'gsoc')!.autonomyCap).toBe('ask');
    const ps = loadProfiles([pub, raise]);
    expect(resolveAutonomy(matchProfiles(ps, { repo: 'example-org/x' }), 'full'))
      .toEqual({ level: 'review', source: 'config', cap: 'review', capSource: 'profile:gsoc' });
  });
});
