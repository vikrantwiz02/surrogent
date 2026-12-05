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
const VERBS = '(?:generated|created|written|made|built|authored|assisted|produced|drafted)';
const ATTRIBUTION_PATTERNS: RegExp[] = [
  new RegExp(`co-authored-by:[^\\n]*\\b${AI_WORDS}\\b`, 'i'),
  new RegExp(`\\b${VERBS} (?:with|by|using)\\b[^\\n]*\\b${AI_WORDS}\\b`, 'i'),
  new RegExp(`\\bwith the help of ${AI_WORDS}\\b`, 'i'),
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

/**
 * Diffs: secrets on added lines only. A "+++ " line is a file header only when it follows a
 * "--- " line outside a hunk; inside a hunk (tracked via @@ line counts) every "+" line is content.
 */
export function checkDiff(diff: string): Finding[] {
  const added: { text: string; line: number }[] = [];
  const lines = diff.split('\n');
  let oldLeft = 0;
  let newLeft = 0;
  lines.forEach((text, i) => {
    const line = i + 1;
    if (oldLeft > 0 || newLeft > 0) {
      if (text.startsWith('+')) { newLeft--; added.push({ text, line }); }
      else if (text.startsWith('-')) oldLeft--;
      else if (text.startsWith(' ') || text === '') { oldLeft--; newLeft--; }
      return;
    }
    const h = /^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/.exec(text);
    if (h) { oldLeft = h[1] === undefined ? 1 : Number(h[1]); newLeft = h[2] === undefined ? 1 : Number(h[2]); return; }
    if (!text.startsWith('+')) return;
    if (text.startsWith('+++') && (lines[i - 1] ?? '').startsWith('--- ')) return;
    added.push({ text, line });
  });
  return scan(added, false);
}
