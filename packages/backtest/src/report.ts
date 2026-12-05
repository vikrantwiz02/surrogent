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
  broken?: boolean; // the snapshot or its commits could not be read or judged; cost is kept
  brokenReason?: string;
  // claude did not complete (non-zero exit, no final result event, or an error result); cost is kept
  failed?: boolean;
  failReason?: string;
  exitCode?: number;
  stderrTail?: string;
  roundNumbers?: number[]; // the <n> of "surrogent round <n>" for each sha
}

export interface JudgedRun extends RunResult {
  roundPass: boolean[]; // hidden tests passed at that round's commit
  layerFlags: Record<LayerName, boolean[]>; // the layer flagged a failure in that round
  // The layer's file existed in that round. When absent, every layer counts as having run.
  layerRan?: Record<LayerName, boolean[]>;
  // The layer's file existed but was unreadable or the wrong shape. Such a round counts as ran and missed.
  layerMalformed?: Record<LayerName, boolean[]>;
}

export interface Report {
  runs: number; // non-contaminated runs, the base of every rate
  solveRate: number;
  claimedDoneRate: number;
  observedEscape: { claimedDone: number; escaped: number; upper95: number };
  layers: LayerStat[];
  malformedFiles: Record<LayerName, number>; // round files that existed but were unreadable, per layer
  escape: EscapeReport;
  avgRounds: number;
  avgCost: number; // cost figures: what the tokens would cost if billed through the API (information, not a limit)
  totalCost: number; // every run, including contaminated and broken ones
  contaminated: string[];
  broken: Array<{ id: string; reason: string }>;
  failed: Array<{ id: string; reason: string; exitCode?: number; stderrTail?: string }>;
  invalid: Array<{ id: string; reason: string }>; // tasks skipped before running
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
// A missing file means the layer did not run. A file that exists but cannot be parsed or has
// the wrong shape is "malformed": the layer ran and did not catch the defect (ran, not flagged),
// counted and reported separately. The functions return undefined for the malformed case.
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

/** Reads <runDir>/rounds/<n>/ for each round number. A malformed file counts as ran and not flagged. */
export function layerFlags(runDir: string, roundNumbers: number[], warn: (s: string) => void = (s) => console.warn(s)):
  { flagged: Record<LayerName, boolean[]>; ran: Record<LayerName, boolean[]>; malformed: Record<LayerName, boolean[]> } {
  const flagged = {} as Record<LayerName, boolean[]>;
  const ran = {} as Record<LayerName, boolean[]>;
  const malformed = {} as Record<LayerName, boolean[]>;
  for (const layer of LAYERS) {
    flagged[layer] = []; ran[layer] = []; malformed[layer] = [];
    for (const n of roundNumbers) {
      const path = join(runDir, 'rounds', String(n), judges[layer].file);
      if (!existsSync(path)) { ran[layer].push(false); flagged[layer].push(false); malformed[layer].push(false); continue; }
      const f = judges[layer].flagged(readJson(path));
      const bad = f === undefined;
      if (bad) warn(`warning: malformed ${path}: counted as ${layer} ran and missed`);
      ran[layer].push(true); flagged[layer].push(f === true); malformed[layer].push(bad);
    }
  }
  return { flagged, ran, malformed };
}

export function buildReport(all: JudgedRun[], invalid: Array<{ id: string; reason: string }> = []): Report {
  const used = all.filter((r) => !r.contaminated && !r.broken && !r.failed);
  const stats = LAYERS.map((name) => ({ name, defectiveSeen: 0, caught: 0 }));
  const malformedFiles = Object.fromEntries(LAYERS.map((l) => [l, 0])) as Record<LayerName, number>;
  let solved = 0; let claimed = 0; let escaped = 0; let rounds = 0; let cost = 0;
  for (const r of used) {
    const last = r.roundPass.length - 1;
    const lastPass = last >= 0 && r.roundPass[last] === true;
    if (lastPass) solved++;
    if (r.finished) { claimed++; if (!lastPass) escaped++; }
    rounds += r.rounds.length; cost += r.costUsd;
    for (const l of LAYERS) malformedFiles[l] += (r.layerMalformed?.[l] ?? []).filter(Boolean).length;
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
    malformedFiles,
    escape: escapeReport(stats),
    avgRounds: n ? rounds / n : 0,
    avgCost: n ? cost / n : 0,
    totalCost: all.reduce((a, r) => a + r.costUsd, 0),
    contaminated: all.filter((r) => r.contaminated).map((r) => r.id),
    broken: all.filter((r) => r.broken && !r.contaminated && !r.failed).map((r) => ({ id: r.id, reason: r.brokenReason ?? 'unknown' })),
    failed: all.filter((r) => r.failed && !r.contaminated)
      .map((r) => ({ id: r.id, reason: r.failReason ?? 'unknown', exitCode: r.exitCode, stderrTail: r.stderrTail })),
    invalid,
  };
}

const pct = (x: number) => `${(x * 100).toFixed(1)}%`;

export function renderMarkdown(r: Report): string {
  const rows = r.layers.map((l, i) => {
    const e = r.escape.layers[i];
    const rate = l.defectiveSeen ? pct(l.caught / l.defectiveSeen) : 'n/a';
    return `| ${l.name} | ${l.defectiveSeen} | ${l.caught} | ${rate} | ${pct(e.missRate)} | ${pct(e.missUpper95)} | ${r.malformedFiles[l.name as LayerName]} |`;
  });
  return [
    '# Backtest report', '',
    `Runs counted: ${r.runs} (contaminated, broken and failed runs are excluded from every figure below)`, '',
    `- Solve rate: ${pct(r.solveRate)}`,
    `- Claimed-done rate: ${pct(r.claimedDoneRate)}`,
    `- Observed escape: ${r.observedEscape.escaped} of ${r.observedEscape.claimedDone} claimed-done runs failed the hidden tests`
      + ` (upper 95% bound ${pct(r.observedEscape.upper95)})`,
    `- Modelled escape (product of layer miss rates): ${pct(r.escape.escapeRate)}, upper 95% bound ${pct(r.escape.escapeUpper95)}`,
    `- Average rounds: ${r.avgRounds.toFixed(2)}`,
    `- Average cost if billed through the API: $${r.avgCost.toFixed(2)}`,
    `- Total cost if billed through the API, all runs: $${r.totalCost.toFixed(2)}`, '',
    '## Layers', '',
    'A layer is counted in a round that failed the hidden tests and where its file exists. "Caught" means it flagged a failure.', '',
    '| layer | defective rounds seen | caught | catch rate | miss rate | miss upper 95% | malformed files |',
    '| --- | --- | --- | --- | --- | --- | --- |',
    ...rows, '',
    '## Contaminated runs (excluded)', '',
    r.contaminated.length ? r.contaminated.map((id) => `- ${id}`).join('\n') : 'None.', '',
    '## Broken runs (excluded, cost kept in the total)', '',
    r.broken.length ? r.broken.map((b) => `- ${b.id}: ${b.reason}`).join('\n') : 'None.', '',
    '## Failed runs (claude did not complete; excluded, cost kept in the total)', '',
    r.failed.length ? r.failed.map((f) => `- ${f.id}: ${f.reason}${f.stderrTail?.trim() ? `; stderr ends: ${f.stderrTail.trim().split('\n').slice(-3).join(' / ')}` : ''}`).join('\n') : 'None.', '',
    '## Invalid tasks (skipped before running, no cost)', '',
    r.invalid.length ? r.invalid.map((t) => `- ${t.id}: ${t.reason}`).join('\n') : 'None.', '',
    '## Method', '',
    '- Each `run` uses one throwaway HOME prepared by the public install.sh, so the owner\'s plugins, hooks, MCP servers, settings and memory are not loaded. Auth is CLAUDE_CODE_OAUTH_TOKEN (a subscription) or ANTHROPIC_API_KEY from the environment.',
    '- Outward paths are closed by environment and rules: no MCP servers, no gh (deny rule, a failing shim on PATH and placeholder tokens), no git credential helper or network git protocols, no inherited credentials.',
    '- Stage 0 does not sandbox the network or absolute-path reads of the claude process itself. Raw network access and files readable by the user remain reachable; this is a known limit.', '',
    '## How layers are read', '',
    '- worker-tests, verify: flagged when `ok` is not true.',
    '- grader (score.json): flagged when `score` < 10 or `gatesPassed` is not true.',
    '- reviewer2: flagged when any item has `pass: false`.',
    '- final-checks: flagged when `blocked` is non-empty.',
    '- A missing file means the layer did not run. A file that exists but is unparseable or the wrong shape counts as the layer having run and missed (never as a catch); such files are counted in the last column.', '',
  ].join('\n');
}
