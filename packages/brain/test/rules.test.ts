import { describe, it, expect } from 'vitest';
import { buildRules } from '../src/rules.js';
import type { Profile } from '../src/types.js';

const PRECEDENCE =
  "More specific layers win on conflicts, except safety rules, which always win. When you apply a rule that overrides another, record it in the checklist item's `overrides`.";

function prof(name: string, layer: 'program' | 'org', rules: string): Profile {
  return { name, layer, dir: `/x/${name}`, match: { repos: [], folders: [] }, rules, checklist: [] };
}
const headings = (s: string) => s.split('\n').filter((l) => l.startsWith('## Layer '));

describe('buildRules', () => {
  it('orders layers', () => {
    const out = buildRules({
      safety: 's', universal: 'u', personal: 'p',
      profiles: [prof('alpha-org', 'org', 'o'), prof('prog', 'program', 'g')],
      project: 'pj', task: 't',
    });
    expect(headings(out)).toEqual([
      '## Layer 1: safety (_safety)',
      '## Layer 2: universal (review-playbook)',
      '## Layer 3: personal (_personal)',
      '## Layer 4: program (prog)',
      '## Layer 5: org (alpha-org)',
      '## Layer 6: project (project)',
      '## Layer 7: task (task)',
    ]);
  });

  it('omits empty layers', () => {
    const out = buildRules({ safety: 's', universal: '  \n', personal: '', profiles: [], task: 't' });
    expect(headings(out)).toEqual(['## Layer 1: safety (_safety)', '## Layer 7: task (task)']);
  });

  it('includes every matched profile', () => {
    const out = buildRules({
      safety: 's', universal: 'u', personal: 'p',
      profiles: [prof('zeta-org', 'org', 'z'), prof('alpha-org', 'org', 'a')],
    });
    expect(headings(out).filter((h) => h.includes(': org'))).toEqual([
      '## Layer 5: org (alpha-org)',
      '## Layer 5: org (zeta-org)',
    ]);
  });

  it('starts with the precedence statement verbatim', () => {
    const out = buildRules({ safety: 's', universal: '', personal: '', profiles: [] });
    expect(out.startsWith(PRECEDENCE + '\n\n## Layer 1')).toBe(true);
  });

  it('omits a profile with blank rules', () => {
    const out = buildRules({
      safety: 's', universal: '', personal: '',
      profiles: [prof('alpha-org', 'org', ' \n '), prof('zeta-org', 'org', 'z')],
    });
    expect(out).not.toContain('alpha-org');
    expect(out).toContain('zeta-org');
  });
});
