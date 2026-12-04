import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { escapeReport, wilsonUpper, type EscapeReport, type LayerStat } from '@surrogent/brain';

export const LAYERS = ['worker-tests', 'grader', 'reviewer2', 'verify', 'final-checks'] as const;
export type LayerName = (typeof LAYERS)[number];

export interface RunResult {
  id: string;
  costUsd: number;
  rounds: string[]; // commit shas, in round order
  finished: boolean;
  contaminated: boolean;
  roundNumbers?: number[]; // the <n> of "surrogent round <n>" for each sha
}

export interface JudgedRun extends RunResult {
  roundPass: boolean[]; // hidden tests passed at that round's commit
  layerFlags: Record<LayerName, boolean[]>; // the layer flagged a failure in that round
  // The layer's file existed in that round. When absent, every layer counts as having run.
  layerRan?: Record<LayerName, boolean[]>;
}

export interface Report {
  runs: number; // non-contaminated runs, the base of every rate
  solveRate: number;
  claimedDoneRate: number;
  observedEscape: { claimedDone: number; escaped: number; upper95: number };
  layers: LayerStat[];
  escape: EscapeReport;
  avgRounds: number;
  avgCost: number;
  contaminated: string[];
}

function readJson(path: string): unknown {
  if (!existsSync(path)) return undefined;
  try { return JSON.parse(readFileSync(path, 'utf8')); } catch { return undefined; }
}

function okFlag(x: unknown): boolean | undefined {
  const ok = (x as { ok?: unknown } | null)?.ok;
  return typeof ok === 'boolean' ? !ok : undefined;
}

// Shapes (see skill/surrogent/SKILL.md and record-round.sh):
//   worker-tests.json, verify.json  {ok, exitCode, logTail, changedTracked}   flagged: ok !== true
//   score.json (grader)             {score, gatesPassed, failed, missing}      flagged: score < 10 or !gatesPassed
//   reviewer2.json                  ItemResult[] {id, pass, reason, evidence?}  flagged: any pass === false
//   final-checks.json               {ok, attribution, checks, ownerDecisions, blocked[]}  flagged: blocked non-empty
// A file that exists but cannot be parsed or has the wrong shape counts as "did not run":
// it is no evidence either way. The functions return undefined for that case.
const judges: Record<LayerName, { file: string; flagged: (x: unknown) => boolean | undefined }> = {
  'worker-tests': { file: 'worker-tests.json', flagged: okFlag },
  grader: { file: 'score.json', flagged: (x) => {
    const s = x as { score?: unknown; gatesPassed?: unknown } | null;
    if (!s || typeof s.score !== 'number') return undefined;
    return s.score < 10 || s.gatesPassed !== true;
  } },
  reviewer2: { file: 'reviewer2.json', flagged: (x) => Array.isArray(x)
    ? x.some((i) => (i as { pass?: unknown } | null)?.pass === false) : undefined },
  verify: { file: 'verify.json', flagged: okFlag },
  'final-checks': { file: 'final-checks.json', flagged: (x) => {
    const b = (x as { blocked?: unknown } | null)?.blocked;
    return Array.isArray(b) ? b.length > 0 : undefined;
  } },
};

/** Reads <runDir>/rounds/<n>/ for each round number. */
export function layerFlags(runDir: string, roundNumbers: number[]):
  { flagged: Record<LayerName, boolean[]>; ran: Record<LayerName, boolean[]> } {
  const flagged = {} as Record<LayerName, boolean[]>;
  const ran = {} as Record<LayerName, boolean[]>;
  for (const layer of LAYERS) {
    flagged[layer] = []; ran[layer] = [];
    for (const n of roundNumbers) {
      const f = judges[layer].flagged(readJson(join(runDir, 'rounds', String(n), judges[layer].file)));
      ran[layer].push(f !== undefined);
      flagged[layer].push(f === true);
    }
  }
  return { flagged, ran };
}

export function buildReport(all: JudgedRun[]): Report {
  const used = all.filter((r) => !r.contaminated);
  const stats = LAYERS.map((name) => ({ name, defectiveSeen: 0, caught: 0 }));
  let solved = 0; let claimed = 0; let escaped = 0; let rounds = 0; let cost = 0;
  for (const r of used) {
    const last = r.roundPass.length - 1;
    const lastPass = last >= 0 && r.roundPass[last] === true;
    if (lastPass) solved++;
    if (r.finished) { claimed++; if (!lastPass) escaped++; }
    rounds += r.rounds.length; cost += r.costUsd;
    r.roundPass.forEach((pass, i) => {
      if (pass) return;
      for (const s of stats) {
        const name = s.name as LayerName;
        if (r.layerRan && r.layerRan[name]?.[i] !== true) continue;
        s.defectiveSeen++;
        if (r.layerFlags[name]?.[i] === true) s.caught++;
      }
    });
  }
  const n = used.length;
  return {
    runs: n,
    solveRate: n ? solved / n : 0,
    claimedDoneRate: n ? claimed / n : 0,
    observedEscape: { claimedDone: claimed, escaped, upper95: wilsonUpper(escaped, claimed) },
    layers: stats,
    escape: escapeReport(stats),
    avgRounds: n ? rounds / n : 0,
    avgCost: n ? cost / n : 0,
    contaminated: all.filter((r) => r.contaminated).map((r) => r.id),
  };
}

const pct = (x: number) => `${(x * 100).toFixed(1)}%`;

export function renderMarkdown(r: Report): string {
  const rows = r.layers.map((l, i) => {
    const e = r.escape.layers[i];
    const rate = l.defectiveSeen ? pct(l.caught / l.defectiveSeen) : 'n/a';
    return `| ${l.name} | ${l.defectiveSeen} | ${l.caught} | ${rate} | ${pct(e.missRate)} | ${pct(e.missUpper95)} |`;
  });
  return [
    '# Backtest report', '',
    `Runs counted: ${r.runs} (contaminated runs are excluded from every figure below)`, '',
    `- Solve rate: ${pct(r.solveRate)}`,
    `- Claimed-done rate: ${pct(r.claimedDoneRate)}`,
    `- Observed escape: ${r.observedEscape.escaped} of ${r.observedEscape.claimedDone} claimed-done runs failed the hidden tests`
      + ` (upper 95% bound ${pct(r.observedEscape.upper95)})`,
    `- Modelled escape (product of layer miss rates): ${pct(r.escape.escapeRate)}, upper 95% bound ${pct(r.escape.escapeUpper95)}`,
    `- Average rounds: ${r.avgRounds.toFixed(2)}`,
    `- Average cost: $${r.avgCost.toFixed(2)}`, '',
    '## Layers', '',
    'A layer is counted in a round that failed the hidden tests and where its file exists. "Caught" means it flagged a failure.', '',
    '| layer | defective rounds seen | caught | catch rate | miss rate | miss upper 95% |',
    '| --- | --- | --- | --- | --- | --- |',
    ...rows, '',
    '## Contaminated runs (excluded)', '',
    r.contaminated.length ? r.contaminated.map((id) => `- ${id}`).join('\n') : 'None.', '',
    '## How layers are read', '',
    '- worker-tests, verify: flagged when `ok` is not true.',
    '- grader (score.json): flagged when `score` < 10 or `gatesPassed` is not true.',
    '- reviewer2: flagged when any item has `pass: false`.',
    '- final-checks: flagged when `blocked` is non-empty.',
    '- A file that is missing, unparseable or the wrong shape counts as the layer not running.', '',
  ].join('\n');
}
