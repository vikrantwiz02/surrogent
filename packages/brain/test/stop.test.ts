import { describe, it, expect } from 'vitest';
import { decideNext } from '../src/stop.js';
import type { RoundScore } from '../src/types.js';

const limits = { maxRounds: 5, plateauRounds: 2 };
const r = (score: number, gatesPassed = true): RoundScore => ({ score, gatesPassed, failed: [], missing: [] });

describe('decideNext', () => {
  it('finishes on 10 with gates', () => {
    expect(decideNext([r(10)], limits)).toEqual({ action: 'finish', reason: 'ten' });
  });
  it('10 with a failed gate is not finish', () => {
    expect(decideNext([r(10, false)], limits).action).not.toBe('finish');
  });
  it('first round continues', () => {
    expect(decideNext([r(6)], limits)).toEqual({ action: 'continue', reason: 'first-round' });
  });
  it('improving continues', () => {
    expect(decideNext([r(6), r(8)], limits)).toEqual({ action: 'continue', reason: 'improving' });
  });
  it('plateau stops', () => {
    expect(decideNext([r(8), r(7), r(8)], limits)).toEqual({ action: 'stop', reason: 'plateau' });
  });
  it('round limit stops', () => {
    expect(decideNext([r(5), r(6), r(7), r(8), r(9)], limits)).toEqual({ action: 'stop', reason: 'round-limit' });
  });
  it('finish beats round-limit', () => {
    expect(decideNext([r(5), r(6), r(7), r(8), r(10)], limits)).toEqual({ action: 'finish', reason: 'ten' });
  });
  it('takes numbers from limits', () => {
    const l = { maxRounds: 3, plateauRounds: 1 };
    expect(decideNext([r(5), r(6), r(6)], l)).toEqual({ action: 'stop', reason: 'plateau' });
    expect(decideNext([r(5), r(6), r(7)], l)).toEqual({ action: 'stop', reason: 'round-limit' });
  });
  it('throws on empty history', () => {
    expect(() => decideNext([], limits)).toThrow(/empty/);
  });
});
