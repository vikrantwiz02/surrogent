import { describe, it, expect } from 'vitest';
import { escapeReport, wilsonUpper } from '../src/escape.js';
import type { LayerStat } from '../src/types.js';

const layer = (name: string, defectiveSeen: number, caught: number): LayerStat =>
  ({ name, defectiveSeen, caught });

describe('wilsonUpper', () => {
  it('matches the known value for 0 misses in 30', () => {
    expect(Math.abs(wilsonUpper(0, 30) - 0.1135)).toBeLessThan(0.001);
  });
  it('returns 1 when there is no data', () => { expect(wilsonUpper(0, 0)).toBe(1); });
  it('is at least the point estimate and within [0, 1]', () => {
    for (const [k, n] of [[0, 5], [1, 10], [3, 10], [10, 10], [7, 100], [50, 60]] as const) {
      const u = wilsonUpper(k, n);
      expect(u).toBeGreaterThanOrEqual(k / n);
      expect(u).toBeLessThanOrEqual(1);
      expect(u).toBeGreaterThanOrEqual(0);
    }
  });
});

describe('escapeReport', () => {
  it('multiplies miss rates', () => {
    const r = escapeReport([layer('a', 10, 7), layer('b', 10, 8)]);
    expect(r.escapeRate).toBeCloseTo(0.06, 10);
    expect(r.layers.map(l => l.name)).toEqual(['a', 'b']);
    expect(r.layers[0].missRate).toBeCloseTo(0.3, 10);
    expect(r.layers[0].missUpper95).toBeCloseTo(wilsonUpper(3, 10), 10);
    expect(r.escapeUpper95).toBeCloseTo(wilsonUpper(3, 10) * wilsonUpper(2, 10), 10);
  });
  it('a layer with no data claims nothing', () => {
    const r = escapeReport([layer('a', 10, 7), layer('empty', 0, 0)]);
    expect(r.layers[1]).toEqual({ name: 'empty', missRate: 1, missUpper95: 1 });
    expect(r.escapeUpper95).toBeCloseTo(wilsonUpper(3, 10), 10);
  });
  it('throws when caught exceeds seen, naming the layer', () => {
    expect(() => escapeReport([layer('big', 5, 6)])).toThrow(/big/);
  });
  it('throws on negative or non-integer counts, naming the layer', () => {
    expect(() => escapeReport([layer('neg', -1, 0)])).toThrow(/neg/);
    expect(() => escapeReport([layer('frac', 5, 1.5)])).toThrow(/frac/);
  });
  it('throws on an empty list', () => { expect(() => escapeReport([])).toThrow(/empty|no layers/i); });
});
