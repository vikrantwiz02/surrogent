import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { parse } from 'yaml';
import { z } from 'zod';

const safePath = z.string().min(1).refine(
  (p) => !p.includes('\0') && !p.startsWith('/') && !/^[A-Za-z]:/.test(p) && !p.split(/[\\/]/).includes('..'),
  'must be a relative path without ".." segments',
);

const taskSchema = z.object({
  id: z.string().min(1),
  // A local path or a git URL; it is cloned as given.
  repo: z.string().min(1),
  // owner/name for SURROGENT_REPO (repo-matched profiles), when repo is not a GitHub URL.
  slug: z.string().regex(/^[A-Za-z0-9_][A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]+$/, 'must be owner/name').optional(),
  base: z.string().regex(/^[0-9a-f]{40}$/, 'must be a full 40-hex sha'),
  fix: z.string().regex(/^[0-9a-f]{40}$/, 'must be a full 40-hex sha'),
  issue: z.string().min(1),
  test_files: z.array(safePath).min(1),
  test_command: z.string().trim().min(1),
  setup_command: z.string().optional(),
  kind: z.enum(['bugfix', 'feature', 'tests', 'docs', 'review']),
  // Passed to the skill in the prompt ("Use profiles: a, b"), so plain profile names only.
  profiles: z.array(z.string().regex(/^[a-z0-9][a-z0-9._-]*$/, 'must be a profile name (a-z, 0-9, ., _, -)')).optional(),
});

export type BacktestTask = z.infer<typeof taskSchema>;

export function loadTasks(dir: string): BacktestTask[] {
  const files = readdirSync(dir).filter((f) => /\.ya?ml$/.test(f)).sort();
  const tasks: BacktestTask[] = [];
  const seen = new Set<string>();
  for (const f of files) {
    const raw = parse(readFileSync(join(dir, f), 'utf8')) as unknown;
    const res = taskSchema.safeParse(raw);
    if (!res.success) {
      const id = (raw as { id?: unknown } | null)?.id ?? f;
      const why = res.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; ');
      throw new Error(`invalid task ${String(id)} (${f}): ${why}`);
    }
    if (seen.has(res.data.id)) throw new Error(`duplicate task id ${res.data.id} (${f})`);
    seen.add(res.data.id);
    tasks.push(res.data);
  }
  return tasks;
}
