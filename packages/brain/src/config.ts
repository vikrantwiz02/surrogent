import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { parse } from 'yaml';
import { z } from 'zod';
import { autonomyLevels, type Config } from './types.js';

const role = z.object({ model: z.string().min(1), effort: z.string().min(1) });
const schema = z.object({
  attribution: z.enum(['ask', 'none']),
  // Optional, unlike the rest: a config written before autonomy levels existed keeps today's behaviour.
  autonomy: z.object({ default: z.enum(autonomyLevels).default('ask') }).strict().default({ default: 'ask' }),
  profileDirs: z.array(z.string()),
  roles: z.object({ planner: role, worker: role, grader: role, reviewer2: role, lessons: role }),
  limits: z.object({
    maxRounds: z.number().int().positive(),
    plateauRounds: z.number().int().positive(),
  }),
});

export function expandHome(p: string): string {
  if (p === '~') return homedir();
  return p.startsWith('~/') ? join(homedir(), p.slice(2)) : p;
}

export function loadConfig(path: string): Config {
  let raw: unknown;
  try {
    raw = parse(readFileSync(path, 'utf8'));
  } catch (e) {
    throw new Error(`Cannot read config ${path}: ${(e as Error).message}`);
  }
  const r = schema.safeParse(raw);
  if (!r.success) {
    const issues = r.error.issues.map(i => `${i.path.join('.') || '(root)'}: ${i.message}`).join('; ');
    throw new Error(`Invalid config ${path}: ${issues}`);
  }
  return { ...r.data, profileDirs: r.data.profileDirs.map(expandHome) };
}
