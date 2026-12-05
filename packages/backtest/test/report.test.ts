import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { buildReport, layerFlags, LAYERS, renderMarkdown, type JudgedRun } from '../src/report.js';
import { checksFail, checksOk, finalBlocked, finalOk, itemFail, itemPass, scoreLow, scoreTen, writeRun } from './helpers.js';

const empty = () => Object.fromEntries(LAYERS.map((l) => [l, [] as boolean[]])) as JudgedRun['layerFlags'];
const run = (over: Partial<JudgedRun>): JudgedRun => ({
  id: 'r', costUsd: 1, rounds: ['a'], finished: false, contaminated: false, roundPass: [true],
  layerFlags: empty(), ...over,
});
const stat = (r: ReturnType<typeof buildReport>, name: string) => r.layers.find((l) => l.name === name)!;

describe('buildReport', () => {
  it('counts a grader catch', () => {
    const lf = empty(); lf.grader = [true, false];
    const r = buildReport([run({ rounds: ['a', 'b'], roundPass: [false, true], layerFlags: lf, finished: true })]);
    expect(stat(r, 'grader')).toMatchObject({ defectiveSeen: 1, caught: 1 });
    expect(r.solveRate).toBe(1);
    expect(r.avgRounds).toBe(2);
  });

  it('claimed done but hidden fail is an escape', () => {
    const lf = empty(); lf.grader = [false];
    const r = buildReport([
      run({ id: 'bad', finished: true, roundPass: [false], layerFlags: lf }),
      run({ id: 'good', finished: true, roundPass: [true] }),
      run({ id: 'gaveup', finished: false, roundPass: [false] }),
    ]);
    expect(r.claimedDoneRate).toBeCloseTo(2 / 3);
    expect(r.observedEscape).toMatchObject({ claimedDone: 2, escaped: 1 });
    expect(r.observedEscape.upper95).toBeGreaterThan(0.5);
    expect(stat(r, 'grader')).toMatchObject({ defectiveSeen: 2, caught: 0 }); // 'bad' and 'gaveup' rounds
  });

  it('contaminated runs are excluded from every rate and listed', () => {
    const lf = empty(); lf.grader = [true];
    const r = buildReport([
      run({ id: 'dirty', contaminated: true, finished: true, roundPass: [false], layerFlags: lf, costUsd: 100 }),
      run({ id: 'clean', roundPass: [true], costUsd: 2 }),
    ]);
    expect(r.contaminated).toEqual(['dirty']);
    expect(r.runs).toBe(1);
    expect(r.solveRate).toBe(1);
    expect(r.avgCost).toBe(2);
    expect(r.observedEscape.claimedDone).toBe(0);
    expect(stat(r, 'grader').defectiveSeen).toBe(0);
  });

  it('only counts a layer in rounds where it ran', () => {
    const lf = empty(); lf.reviewer2 = [false, true]; // layerRan says it ran only in round 2
    const r = buildReport([run({ rounds: ['a', 'b'], roundPass: [false, false], layerFlags: lf,
      layerRan: { ...Object.fromEntries(LAYERS.map((l) => [l, [true, true]])), reviewer2: [false, true] } as JudgedRun['layerRan'] })]);
    expect(stat(r, 'reviewer2')).toMatchObject({ defectiveSeen: 1, caught: 1 });
  });

  it('broken runs are excluded from rates, listed, and their cost is in the total', () => {
    const r = buildReport([run({ id: 'wrecked', broken: true, brokenReason: 'snapshot damaged', finished: true, roundPass: [], costUsd: 5 }),
      run({ id: 'fine', costUsd: 1 })]);
    expect(r.runs).toBe(1);
    expect(r.broken).toEqual([{ id: 'wrecked', reason: 'snapshot damaged' }]);
    expect(r.observedEscape.claimedDone).toBe(0);
    expect(r.avgCost).toBe(1);
    expect(r.totalCost).toBe(6);
    expect(renderMarkdown(r)).toContain('wrecked');
    expect(renderMarkdown(r)).toContain('- Average cost if billed through the API: $1.00');
    expect(renderMarkdown(r)).toContain('- Total cost if billed through the API, all runs: $6.00');
    expect(renderMarkdown(r)).toContain('does not sandbox the network');
  });

  it('failed runs (claude did not complete) are excluded from rates, listed, and their cost is in the total', () => {
    const r = buildReport([run({ id: 'nokey', failed: true, failReason: 'claude exited with code 1', exitCode: 1, stderrTail: 'auth', roundPass: [], rounds: [], costUsd: 0.5 }),
      run({ id: 'fine', roundPass: [false], costUsd: 1 })], [{ id: 'stale', reason: 'hidden tests fail on fix' }]);
    expect(r.runs).toBe(1);
    expect(r.solveRate).toBe(0);
    expect(r.totalCost).toBe(1.5);
    expect(r.failed).toEqual([{ id: 'nokey', reason: 'claude exited with code 1', exitCode: 1, stderrTail: 'auth' }]);
    expect(r.broken).toEqual([]);
    expect(r.invalid).toEqual([{ id: 'stale', reason: 'hidden tests fail on fix' }]);
    const md = renderMarkdown(r);
    expect(md).toContain('- nokey: claude exited with code 1; stderr ends: auth');
    expect(md).toContain('- stale: hidden tests fail on fix');
  });

  it('renders readable markdown', () => {
    const r = buildReport([run({ id: 'dirty', contaminated: true }), run({ finished: true })]);
    const md = renderMarkdown(r);
    expect(md).toContain('Solve rate');
    expect(md).toContain('| grader |');
    expect(md).toContain('upper 95%');
    expect(md).toContain('dirty');
  });
});

describe('layerFlags', () => {
  let tmp = '';
  afterEach(() => rmSync(tmp, { recursive: true, force: true }));

  it('derives ran and flagged from the real file shapes', () => {
    tmp = mkdtempSync(join(tmpdir(), 'bt-flags-'));
    writeRun(tmp, {
      1: { 'worker-tests': checksFail, score: scoreLow },
      2: { 'worker-tests': checksOk, score: scoreTen, reviewer2: itemFail, verify: checksFail, 'final-checks': finalBlocked },
      3: { 'worker-tests': checksOk, score: scoreTen, reviewer2: itemPass, verify: checksOk, 'final-checks': finalOk },
    }, ['continue', 'continue', 'finish']);
    const { flagged, ran } = layerFlags(tmp, [1, 2, 3]);
    expect(flagged['worker-tests']).toEqual([true, false, false]);
    expect(flagged.grader).toEqual([true, false, false]);
    expect(flagged.reviewer2).toEqual([false, true, false]);
    expect(flagged.verify).toEqual([false, true, false]);
    expect(flagged['final-checks']).toEqual([false, true, false]);
    expect(ran.reviewer2).toEqual([false, true, true]);
    expect(ran.grader).toEqual([true, true, true]);
  });

  it('a grader with gates failed is flagged even at score 10', () => {
    tmp = mkdtempSync(join(tmpdir(), 'bt-flags-'));
    writeRun(tmp, { 1: { score: { ...scoreTen, gatesPassed: false } } }, ['stop']);
    expect(layerFlags(tmp, [1]).flagged.grader).toEqual([true]);
  });

  it('a malformed file counts as ran and missed, is counted and warned about', () => {
    tmp = mkdtempSync(join(tmpdir(), 'bt-flags-'));
    writeRun(tmp, { 1: { score: scoreLow } }, ['continue']);
    writeFileSync(join(tmp, 'rounds', '1', 'reviewer2.json'), '{not json');
    mkdirSync(join(tmp, 'rounds', '1'), { recursive: true });
    writeFileSync(join(tmp, 'rounds', '1', 'verify.json'), JSON.stringify({ nope: 1 }));
    const warnings: string[] = [];
    const { flagged, ran, malformed } = layerFlags(tmp, [1], (w) => warnings.push(w));
    expect(ran.reviewer2).toEqual([true]);
    expect(flagged.reviewer2).toEqual([false]);
    expect(malformed.reviewer2).toEqual([true]);
    expect(malformed.verify).toEqual([true]);
    expect(malformed.grader).toEqual([false]);
    expect(ran['final-checks']).toEqual([false]);
    expect(warnings).toHaveLength(2);
    const r = buildReport([run({ roundPass: [false], layerFlags: flagged, layerRan: ran, layerMalformed: malformed })]);
    expect(stat(r, 'reviewer2')).toMatchObject({ defectiveSeen: 1, caught: 0 });
    expect(r.malformedFiles).toMatchObject({ reviewer2: 1, verify: 1, grader: 0 });
    expect(renderMarkdown(r)).toContain('malformed files');
  });
});
