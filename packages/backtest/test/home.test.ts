import { existsSync, lstatSync, mkdtempSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { prepareHome } from '../src/home.js';

describe('prepareHome', () => {
  it('installs the skill and the brain into a throwaway HOME and removes it afterwards', async () => {
    // SURROGENT_SKIP_CLAUDE_CHECK: the test machine may have no claude; real runs do not skip it.
    const h = await prepareHome({ skipClaudeCheck: true });
    try {
      expect(realpathSync(h.home).startsWith(realpathSync(tmpdir()))).toBe(true);
      expect(lstatSync(join(h.home, '.claude/skills/surrogent')).isSymbolicLink()).toBe(true);
      expect(existsSync(join(h.home, '.claude/skills/surrogent/SKILL.md'))).toBe(true);
      expect(existsSync(join(h.home, '.surrogent/bin/surrogent-brain'))).toBe(true);
    } finally {
      h.cleanup();
    }
    expect(existsSync(h.home)).toBe(false);
  }, 180_000);
});
