import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { parse } from 'yaml';
import { z } from 'zod';

const taskSchema = z.object({
  id: z.string().min(1),
  repo: z.string().min(1),
  base: z.string().min(1),
  fix: z.string().min(1),
  issue: z.string().min(1),
  test_files: z.array(z.string().min(1)).min(1),
  test_command: z.string().trim().min(1),
  setup_command: z.string().optional(),
  kind: z.enum(['bugfix', 'feature', 'tests', 'docs', 'review']),
  profiles: z.array(z.string()).optional(),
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
