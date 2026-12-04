import { z } from 'zod';
import type { ChecklistItem, ItemResult, RoundScore } from './types.js';

const itemSchema = z.object({
  id: z.string().min(1),
  text: z.string().min(1),
  weight: z.number().int().min(1).max(5),
  gate: z.boolean(),
  layer: z.enum(['safety', 'universal', 'personal', 'program', 'org', 'project', 'task']),
  source: z.string().min(1),
  overrides: z.string().optional(),
});

export function validateChecklist(items: unknown): ChecklistItem[] {
  if (!Array.isArray(items)) throw new Error('checklist must be an array');
  const seen = new Set<string>();
  const out: ChecklistItem[] = [];
  items.forEach((raw, i) => {
    const parsed = itemSchema.safeParse(raw);
    if (!parsed.success) {
      const id = (raw as { id?: unknown } | null)?.id;
      const label = typeof id === 'string' && id ? `item ${i} (${id})` : `item ${i}`;
      const detail = parsed.error.issues.map(e => `${e.path.join('.') || 'value'}: ${e.message}`).join('; ');
      throw new Error(`checklist ${label} invalid: ${detail}`);
    }
    const item = parsed.data as ChecklistItem;
    if (seen.has(item.id)) throw new Error(`checklist has duplicate id: ${item.id}`);
    seen.add(item.id);
    out.push(item);
  });
  if (!out.some(i => i.gate)) throw new Error('checklist needs at least one gate item');
  return out;
}

export function scoreRound(items: ChecklistItem[], results: ItemResult[]): RoundScore {
  const byId = new Map<string, ItemResult>();
  const known = new Set(items.map(i => i.id));
  for (const r of results) {
    if (!known.has(r.id)) throw new Error(`result for unknown checklist id: ${r.id}`);
    if (byId.has(r.id)) throw new Error(`duplicate result for id: ${r.id}`);
    byId.set(r.id, r);
  }
  const missing = items.filter(i => !byId.has(i.id)).map(i => i.id);
  const failed = results.filter(r => !r.pass);
  let total = 0, passed = 0, gatesPassed = true;
  for (const i of items) {
    total += i.weight;
    if (byId.get(i.id)?.pass === true) passed += i.weight;
    else if (i.gate) gatesPassed = false;
  }
  let score = total === 0 ? 0 : Math.round((passed / total) * 100) / 10;
  // Rounding must never turn a failed or missing item into a 10 (999/1000 rounds to 10.0).
  if (failed.length > 0 || missing.length > 0) score = Math.min(score, 9.9);
  if (!gatesPassed) score = Math.min(score, 6);
  return { score, gatesPassed, failed, missing };
}
