import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Real shapes of the files the skill writes (see skill/surrogent/SKILL.md steps 5-8).
export const checksOk = { ok: true, exitCode: 0, logTail: 'pass', changedTracked: [] };
export const checksFail = { ok: false, exitCode: 1, logTail: 'FAIL', changedTracked: [] };
export const scoreTen = { score: 10, gatesPassed: true, failed: [], missing: [] };
export const scoreLow = { score: 6.5, gatesPassed: false, failed: [{ id: 'tests-added', pass: false, reason: 'no test' }], missing: [] };
export const itemPass = [{ id: 'x', pass: true, reason: 'fine' }];
export const itemFail = [{ id: 'extra-edge', pass: false, reason: 'misses the empty case', evidence: 'diff' }];
export const finalOk = { ok: true, attribution: 'none', checks: [{ source: 'diff.patch', findings: [] }], ownerDecisions: [], blocked: [] };
export const finalBlocked = { ok: false, attribution: 'none',
  checks: [{ source: 'commits.txt', findings: [{ kind: 'ai-attribution', match: 'x', line: 3 }] }], ownerDecisions: [], blocked: ['no-ai-attribution'] };

export type RoundFiles = Partial<Record<'worker-tests' | 'score' | 'reviewer2' | 'verify' | 'final-checks', unknown>>;

// Writes <runDir>/rounds/<n>/<name>.json for each given file, and history.json.
export function writeRun(runDir: string, rounds: Record<number, RoundFiles>, decisions: Array<'finish' | 'continue' | 'stop'>): void {
  const history: unknown[] = [];
  for (const [n, files] of Object.entries(rounds)) {
    const dir = join(runDir, 'rounds', n);
    mkdirSync(dir, { recursive: true });
    for (const [name, body] of Object.entries(files)) writeFileSync(join(dir, `${name}.json`), JSON.stringify(body));
    const d = decisions[Number(n) - 1];
    history.push({ round: Number(n), score: 10, gatesPassed: true, failed: [], missing: [],
      decision: d === 'finish' ? { action: 'finish', reason: 'ten' } : d === 'stop' ? { action: 'stop', reason: 'plateau' } : { action: 'continue', reason: 'improving' } });
  }
  mkdirSync(runDir, { recursive: true });
  writeFileSync(join(runDir, 'history.json'), JSON.stringify(history, null, 2));
}
