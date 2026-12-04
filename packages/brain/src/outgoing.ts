import type { Finding } from './types.js';

// Patterns are assembled from parts so this source never contains a secret-shaped literal.
const SECRET_PATTERNS: RegExp[] = [
  new RegExp(['sk-ant-', '[A-Za-z0-9_-]{20,}'].join('')),
  new RegExp(['ghp', '_[A-Za-z0-9]{36}'].join('')),
  new RegExp(['github_pat', '_[A-Za-z0-9_]{40,}'].join('')),
  new RegExp(['gh[ousr]', '_[A-Za-z0-9]{36}'].join('')),
  new RegExp(['AKI', 'A[0-9A-Z]{16}'].join('')),
  new RegExp(['-----BEGIN ', '[A-Z ]*PRIVATE KEY-----'].join('')),
  new RegExp(['xo', 'x[abps]-[A-Za-z0-9-]+'].join('')),
];

const AI_WORDS = '(?:claude|anthropic|copilot|chatgpt|openai|gpt|gemini|cursor|codeium|devin|ai)';
const ATTRIBUTION_PATTERNS: RegExp[] = [
  new RegExp(`co-authored-by:[^\\n]*\\b${AI_WORDS}\\b`, 'i'),
  new RegExp(`generated (?:with|by)\\b[^\\n]*\\b${AI_WORDS}\\b`, 'i'),
  /🤖\s*generated/i,
];

const redact = (s: string): string => s.slice(0, 6) + '…';

function scan(lines: { text: string; line: number }[], attribution: boolean): Finding[] {
  const out: Finding[] = [];
  for (const { text, line } of lines) {
    for (const p of SECRET_PATTERNS) {
      const m = p.exec(text);
      if (m) out.push({ kind: 'secret', match: redact(m[0]), line });
    }
    if (!attribution) continue;
    for (const p of ATTRIBUTION_PATTERNS) {
      const m = p.exec(text);
      if (m) out.push({ kind: 'ai-attribution', match: m[0], line });
    }
  }
  return out;
}

/** PR bodies, commit messages, comments: AI attribution and secrets. */
export function checkText(text: string): Finding[] {
  return scan(text.split('\n').map((t, i) => ({ text: t, line: i + 1 })), true);
}

/** Diffs: secrets on added lines only. */
export function checkDiff(diff: string): Finding[] {
  const added = diff.split('\n')
    .map((t, i) => ({ text: t, line: i + 1 }))
    .filter(({ text }) => text.startsWith('+') && !text.startsWith('+++'));
  return scan(added, false);
}
