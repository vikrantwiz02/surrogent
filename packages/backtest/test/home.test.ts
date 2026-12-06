import { copyFileSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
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

  it('gives the HOME a copy of the overlay lessons, so a run never writes into the owner\'s lessons', async () => {
    const overlay = mkdtempSync(join(tmpdir(), 'overlay-'));
    copyFileSync(resolve(dirname(fileURLToPath(import.meta.url)), '../../../config/config.yaml'), join(overlay, 'config.yaml'));
    mkdirSync(join(overlay, '.git')); mkdirSync(join(overlay, 'backtest/tasks'), { recursive: true });
    writeFileSync(join(overlay, 'backtest/tasks/t.yml'), 'fix: abc\n');
    mkdirSync(join(overlay, 'lessons')); writeFileSync(join(overlay, 'lessons', 'global.md'), '- owner lesson\n');
    const h = await prepareHome({ skipClaudeCheck: true, overlay });
    try {
      const lessons = join(h.home, '.surrogent/lessons');
      expect(lstatSync(lessons).isSymbolicLink()).toBe(false);
      expect(readFileSync(join(lessons, 'global.md'), 'utf8')).toBe('- owner lesson\n');
      writeFileSync(join(lessons, 'gsoc.md'), '- from a run\n');
      writeFileSync(join(lessons, 'global.md'), '- changed by a run\n');
      expect(existsSync(join(overlay, 'lessons', 'gsoc.md'))).toBe(false);
      expect(readFileSync(join(overlay, 'lessons', 'global.md'), 'utf8')).toBe('- owner lesson\n');
      // No path left in the HOME's .surrogent resolves into the overlay; .git and backtest/ are not copied.
      for (const name of ['personal', 'config.yaml', 'lessons']) {
        const p = join(h.home, '.surrogent', name);
        expect(lstatSync(p).isSymbolicLink()).toBe(false);
        expect(realpathSync(p).startsWith(realpathSync(overlay))).toBe(false);
      }
      expect(existsSync(join(h.home, '.surrogent/personal/config.yaml'))).toBe(true);
      expect(existsSync(join(h.home, '.surrogent/personal/.git'))).toBe(false);
      expect(existsSync(join(h.home, '.surrogent/personal/backtest'))).toBe(false);
    } finally {
      h.cleanup(); rmSync(overlay, { recursive: true, force: true });
    }
  }, 180_000);
});
