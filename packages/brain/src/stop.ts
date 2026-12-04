import type { Config, Decision, RoundScore } from './types.js';

/** The reason the checks-pass gate fails with when checks.sh has no real check (it exits 2, "no test command"). */
export const NO_TEST_COMMAND = /^no test command\b/;

export function decideNext(history: RoundScore[], limits: Config['limits']): Decision {
  if (history.length === 0) throw new Error('decideNext: history is empty');
  const last = history[history.length - 1];
  if (last.score === 10 && last.gatesPassed) return { action: 'finish', reason: 'ten' };
  // No runnable checks: more rounds cannot fix that, only the owner can (add a test command).
  if ((last.failed ?? []).some(f => f.id === 'checks-pass' && NO_TEST_COMMAND.test(f.reason ?? ''))) {
    return { action: 'stop', reason: 'needs-owner' };
  }
  const { maxRounds, plateauRounds } = limits;
  if (history.length > plateauRounds) {
    const best = (rs: RoundScore[]) => Math.max(...rs.map(r => r.score));
    const recent = history.slice(-plateauRounds);
    const earlier = history.slice(0, -plateauRounds);
    if (best(recent) <= best(earlier)) return { action: 'stop', reason: 'plateau' };
  }
  if (history.length >= maxRounds) return { action: 'stop', reason: 'round-limit' };
  return { action: 'continue', reason: history.length === 1 ? 'first-round' : 'improving' };
}
