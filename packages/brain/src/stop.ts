import type { Config, Decision, RoundScore } from './types.js';

/**
 * checks-pass failure reasons that more rounds cannot fix, only the owner: checks.sh has no
 * real check ("no test command"), or the checks changed the git hooks a commit would run.
 */
export const NEEDS_OWNER = /^(no test command|checks changed git hooks)\b/;

export function decideNext(history: RoundScore[], limits: Config['limits']): Decision {
  if (history.length === 0) throw new Error('decideNext: history is empty');
  const last = history[history.length - 1];
  if (last.score === 10 && last.gatesPassed) return { action: 'finish', reason: 'ten' };
  // No runnable checks, or checks that changed the git hooks: only the owner can fix that.
  if ((last.failed ?? []).some(f => f.id === 'checks-pass' && NEEDS_OWNER.test(f.reason ?? ''))) {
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
