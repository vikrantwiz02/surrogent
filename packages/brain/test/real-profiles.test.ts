import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadPersonalIdentity, loadProfiles } from '../src/profiles.js';

const here = dirname(fileURLToPath(import.meta.url));
const profilesDir = join(here, '../../../profiles');
const programs = [
  'c4gt', 'esoc', 'gsoc', 'gssoc', 'hacktoberfest',
  'lfx', 'mlh-fellowship', 'outreachy', 'season-of-docs', 'sob',
];
const sourced = /https:\/\/\S+ \(checked \d{4}-\d{2}-\d{2}\)$/;

describe('public profiles', () => {
  const profiles = loadProfiles([profilesDir]);

  it('contains exactly the ten programs', () => {
    expect(profiles.map(p => p.name).sort()).toEqual(programs);
  });

  it.each(programs)('%s is a program with a checklist', name => {
    const p = profiles.find(x => x.name === name)!;
    expect(p.layer).toBe('program');
    expect(p.match.repos).toEqual([]);
    expect(p.checklist.length).toBeGreaterThanOrEqual(1);
    expect(p.checklist.some(c => c.gate)).toBe(true);
    // The owner's _personal profile sets the commit identity, never a public program.
    expect(p.identity).toBeUndefined();
    // Programs judge the contributor's own understanding: never above review.
    expect(p.autonomyCap).toBe('review');
    expect(p.autonomy).toBeUndefined();
  });

  it.each(programs)('%s rules are all sourced and dated', name => {
    const p = profiles.find(x => x.name === name)!;
    const bullets = p.rules.split('\n').filter(l => /^\s*[-*] /.test(l));
    expect(bullets.length).toBeGreaterThan(0);
    for (const b of bullets) expect(b, b).toMatch(sourced);
  });

  it('_safety holds S-1 to S-13', () => {
    const rules = readFileSync(join(profilesDir, '_safety/rules.md'), 'utf8');
    for (let i = 1; i <= 13; i++) expect(rules).toContain(`**S-${i}. `);
  });

  it('_personal/match.yaml documents identity, commented out, so it sets none', () => {
    const text = readFileSync(join(profilesDir, '_personal/match.yaml'), 'utf8');
    expect(text).toMatch(/^# identity:/m);
    expect(text).not.toMatch(/^[^#\s]/m);
    expect(loadPersonalIdentity([profilesDir])).toBeUndefined();
  });

  it('_personal is a template with no rules', () => {
    const rules = readFileSync(join(profilesDir, '_personal/rules.md'), 'utf8');
    expect(rules).toContain('<!--');
    expect(rules).not.toMatch(/^\s*[-*] /m);
  });
});
