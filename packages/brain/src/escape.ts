import type { EscapeReport, LayerStat } from './types.js';

/** Wilson score interval upper limit for k events in n trials, clamped to [0, 1]. */
export function wilsonUpper(k: number, n: number, z = 1.96): number {
  if (n === 0) return 1;
  const p = k / n;
  const z2 = z * z;
  const denom = 1 + z2 / n;
  const centre = p + z2 / (2 * n);
  const margin = z * Math.sqrt((p * (1 - p)) / n + z2 / (4 * n * n));
  return Math.min(1, Math.max(0, (centre + margin) / denom));
}

function validate(s: LayerStat): void {
  const bad = (m: string) => new Error(`layer "${s.name}": ${m}`);
  if (!Number.isInteger(s.defectiveSeen) || s.defectiveSeen < 0) throw bad(`defectiveSeen must be a non-negative integer, got ${s.defectiveSeen}`);
  if (!Number.isInteger(s.caught) || s.caught < 0) throw bad(`caught must be a non-negative integer, got ${s.caught}`);
  if (s.caught > s.defectiveSeen) throw bad(`caught (${s.caught}) exceeds defectiveSeen (${s.defectiveSeen})`);
}

export function escapeReport(stats: LayerStat[]): EscapeReport {
  if (stats.length === 0) throw new Error('escapeReport: no layers given');
  let escapeRate = 1;
  let escapeUpper95 = 1;
  const layers = stats.map(s => {
    validate(s);
    const misses = s.defectiveSeen - s.caught;
    const missRate = s.defectiveSeen === 0 ? 1 : misses / s.defectiveSeen;
    const missUpper95 = wilsonUpper(misses, s.defectiveSeen);
    escapeRate *= missRate;
    escapeUpper95 *= missUpper95;
    return { name: s.name, missRate, missUpper95 };
  });
  return { layers, escapeRate, escapeUpper95 };
}
