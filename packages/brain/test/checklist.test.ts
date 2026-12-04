import { describe, it, expect } from 'vitest';
import { validateChecklist, scoreRound } from '../src/checklist.js';
import type { ChecklistItem, ItemResult } from '../src/types.js';

const item = (id: string, weight = 1, gate = false): ChecklistItem =>
  ({ id, text: `do ${id}`, weight, gate, layer: 'universal', source: 'test' });
const pass = (id: string): ItemResult => ({ id, pass: true, reason: 'ok' });
const fail = (id: string, reason = 'bad'): ItemResult => ({ id, pass: false, reason });

describe('validateChecklist', () => {
  const ok = [item('a', 1, true), item('b', 2)];
  it('accepts a valid checklist', () => { expect(validateChecklist(ok)).toEqual(ok); });
  it('accepts optional overrides', () => {
    expect(validateChecklist([{ ...item('a', 1, true), overrides: 'b: reason' }])).toHaveLength(1);
  });
  it('rejects a non-array', () => { expect(() => validateChecklist({})).toThrow(/array/); });
  it('rejects duplicate ids and names the id', () => {
    expect(() => validateChecklist([item('a', 1, true), item('a')])).toThrow(/duplicate.*a/i);
  });
  it('rejects weight outside 1-5 and non-integers', () => {
    expect(() => validateChecklist([item('a', 1, true), item('b', 6)])).toThrow(/weight/);
    expect(() => validateChecklist([item('a', 1, true), item('b', 0)])).toThrow(/weight/);
    expect(() => validateChecklist([item('a', 1, true), item('b', 2.5)])).toThrow(/weight/);
  });
  it('names the item and field on invalid items', () => {
    expect(() => validateChecklist([item('a', 1, true), { ...item('b'), text: '' }])).toThrow(/1.*text|b.*text/);
    expect(() => validateChecklist([item('a', 1, true), { ...item('b'), layer: 'nope' }])).toThrow(/layer/);
  });
  it('requires at least one gate', () => {
    expect(() => validateChecklist([item('a'), item('b')])).toThrow(/gate/);
  });
});

describe('scoreRound', () => {
  it('all pass -> 10', () => {
    const s = scoreRound([item('a', 1, true), item('b', 3)], [pass('a'), pass('b')]);
    expect(s).toEqual({ score: 10, gatesPassed: true, failed: [], missing: [] });
  });
  it('weighted', () => {
    const s = scoreRound([item('a', 3, true), item('b', 1)], [pass('a'), fail('b')]);
    expect(s.score).toBe(7.5);
    expect(s.gatesPassed).toBe(true);
    expect(s.failed.map(f => f.id)).toEqual(['b']);
  });
  it('gate fail caps at 6', () => {
    const items = [item('g', 1, true), item('b', 19)];
    const s = scoreRound(items, [fail('g'), pass('b')]);
    expect(s.score).toBe(6);
    expect(s.gatesPassed).toBe(false);
  });
  it('gate fail with a low raw score is not raised', () => {
    const s = scoreRound([item('g', 5, true), item('b', 5)], [fail('g'), fail('b')]);
    expect(s.score).toBe(0);
  });
  it('missing result counts as fail', () => {
    const s = scoreRound([item('a', 1, true), item('b', 1)], [pass('a')]);
    expect(s.missing).toEqual(['b']);
    expect(s.score).toBe(5);
    expect(s.score).toBeLessThan(10);
  });
  it('missing gate fails gates', () => {
    const s = scoreRound([item('g', 1, true), item('b', 1)], [pass('b')]);
    expect(s.missing).toEqual(['g']);
    expect(s.gatesPassed).toBe(false);
    expect(s.score).toBe(5);
  });
  it('no test command gate fails and can never finish', () => {
    const items = [item('checks', 1, true), item('b', 1)];
    const s = scoreRound(items, [fail('checks', 'no test command'), pass('b')]);
    expect(s.failed[0].reason).toBe('no test command');
    expect(s.gatesPassed).toBe(false);
    expect(s.score).toBeLessThanOrEqual(6);
  });
  it('never rounds a failed item up to 10 (total weight 1000, one weight-1 failure)', () => {
    const items = [item('g', 5, true), ...Array.from({ length: 198 }, (_, i) => item(`w${i}`, 5)),
      ...Array.from({ length: 5 }, (_, i) => item(`o${i}`, 1))];
    expect(items.reduce((a, i) => a + i.weight, 0)).toBe(1000);
    const results = items.map(i => (i.id === 'o0' ? fail('o0') : pass(i.id)));
    const s = scoreRound(items, results);
    expect(s.gatesPassed).toBe(true);
    expect(s.score).toBe(9.9);
    expect(scoreRound(items, results.filter(r => r.id !== 'o0')).score).toBe(9.9); // missing, not failed
    expect(scoreRound(items, items.map(i => pass(i.id))).score).toBe(10);
  });
  it('throws on unknown result ids', () => {
    expect(() => scoreRound([item('a', 1, true)], [pass('a'), pass('zzz')])).toThrow(/zzz/);
  });
  it('throws on duplicate result ids', () => {
    expect(() => scoreRound([item('a', 1, true)], [pass('a'), fail('a')])).toThrow(/duplicate.*a/i);
  });
  it('rounds to one decimal', () => {
    const s = scoreRound([item('a', 1, true), item('b', 1), item('c', 1)], [pass('a'), pass('b'), fail('c')]);
    expect(s.score).toBe(6.7);
  });
});
