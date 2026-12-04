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
  it('a checks-pass failure with "no test command" stops for the owner at once', () => {
    const noChecks: RoundScore = { score: 6, gatesPassed: false, missing: [],
      failed: [{ id: 'checks-pass', pass: false, reason: 'no test command' }] };
    expect(decideNext([noChecks], limits)).toEqual({ action: 'stop', reason: 'needs-owner' });
    expect(decideNext([r(4, false), { ...noChecks, failed: [{ ...noChecks.failed[0], reason: 'no test command: checks.sh exited 2' }] }], limits))
      .toEqual({ action: 'stop', reason: 'needs-owner' });
  });
  it('a checks-pass failure "checks changed git hooks" stops for the owner at once', () => {
    const hooks: RoundScore = { score: 6, gatesPassed: false, missing: [],
      failed: [{ id: 'checks-pass', pass: false, reason: 'checks changed git hooks — needs owner' }] };
    expect(decideNext([hooks], limits)).toEqual({ action: 'stop', reason: 'needs-owner' });
  });
  it('other checks-pass failures and other items saying "no test command" do not stop early', () => {
    const failing: RoundScore = { score: 6, gatesPassed: false, missing: [],
      failed: [{ id: 'checks-pass', pass: false, reason: 'lint fails' }, { id: 'docs', pass: false, reason: 'no test command documented' }] };
    expect(decideNext([failing], limits)).toEqual({ action: 'continue', reason: 'first-round' });
  });
  it('a needs-owner marker stops for the owner, even when the grader wrote another reason or the round scored 10', () => {
    const lint: RoundScore = { score: 6, gatesPassed: false, missing: [],
      failed: [{ id: 'checks-pass', pass: false, reason: 'lint fails' }] };
    const marker = { reason: 'checks changed git hooks — needs owner' };
    expect(decideNext([lint], limits, marker)).toEqual({ action: 'stop', reason: 'needs-owner', detail: marker.reason });
    expect(decideNext([r(10)], limits, marker)).toEqual({ action: 'stop', reason: 'needs-owner', detail: marker.reason });
    expect(decideNext([lint], limits)).toEqual({ action: 'continue', reason: 'first-round' });
  });
  it('throws on empty history', () => {
    expect(() => decideNext([], limits)).toThrow(/empty/);
  });
});
