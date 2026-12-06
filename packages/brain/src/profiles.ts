import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import picomatch from 'picomatch';
import { parse } from 'yaml';
import { z } from 'zod';
import { expandHome } from './config.js';
import { autonomyLevels, type Autonomy, type AutonomyLevel, type ChecklistItem, type Identity, type MatchContext, type Profile } from './types.js';

const layers = ['safety', 'universal', 'personal', 'program', 'org', 'project', 'task'] as const;
// One line, no angle brackets: git writes it as "name <email>" into every commit.
const identitySchema = z.object({
  name: z.string().trim().min(1).regex(/^[^\n\r<>]+$/, 'one line, without < or >'),
  email: z.string().trim().email(),
}).strict();
// Strict, so a misspelled key (such as "identiy") is an error instead of silently dropped.
const matchSchema = z.object({
  layer: z.enum(['program', 'org']),
  repos: z.array(z.string()).default([]),
  folders: z.array(z.string()).default([]),
  identity: identitySchema.optional(),
  autonomy: z.enum(autonomyLevels).optional(),
  autonomy_cap: z.enum(autonomyLevels).optional(),
}).strict();
// _personal/match.yaml holds only the owner's default identity; empty or all comments is none.
const personalSchema = z.object({ identity: identitySchema.optional() }).strict();
const itemSchema = z.object({
  id: z.string().min(1),
  text: z.string().min(1),
  weight: z.number().int().min(1).max(5),
  gate: z.boolean(),
  overrides: z.string().optional(),
});
const checklistSchema = z.array(itemSchema);

function readYaml<T>(file: string, schema: z.ZodType<T, z.ZodTypeDef, unknown>, empty?: unknown): T {
  let raw: unknown;
  try {
    raw = parse(readFileSync(file, 'utf8'));
  } catch (e) {
    throw new Error(`Cannot read ${file}: ${(e as Error).message}`);
  }
  if (raw === null || raw === undefined) raw = empty;
  const r = schema.safeParse(raw);
  if (!r.success) {
    const issues = r.error.issues.map(i => `${i.path.join('.') || '(root)'}: ${i.message}`).join('; ');
    throw new Error(`Invalid ${file}: ${issues}`);
  }
  return r.data;
}

function loadOne(dir: string, name: string): Profile {
  const match = readYaml(join(dir, 'match.yaml'), matchSchema);
  const rulesPath = join(dir, 'rules.md');
  if (!existsSync(rulesPath)) throw new Error(`Missing rules.md: ${rulesPath}`);
  const checklistPath = join(dir, 'checklist.yaml');
  const items = existsSync(checklistPath) ? readYaml(checklistPath, checklistSchema, []) : [];
  const checklist: ChecklistItem[] = items.map(i => ({ ...i, layer: match.layer, source: name }));
  return {
    name,
    layer: match.layer,
    dir,
    match: { repos: match.repos, folders: match.folders },
    rules: readFileSync(rulesPath, 'utf8'),
    checklist,
    ...(match.identity ? { identity: match.identity } : {}),
    ...(match.autonomy ? { autonomy: match.autonomy } : {}),
    ...(match.autonomy_cap ? { autonomyCap: match.autonomy_cap } : {}),
  };
}

const rankOf = (l: AutonomyLevel) => autonomyLevels.indexOf(l);
/** The lower of two optional levels; undefined only when both are. */
function lowerLevel(a: AutonomyLevel | undefined, b: AutonomyLevel | undefined): AutonomyLevel | undefined {
  if (a === undefined || b === undefined) return a ?? b;
  return rankOf(a) <= rankOf(b) ? a : b;
}

function merge(base: Profile, over: Profile): Profile {
  const checklist = [...base.checklist];
  for (const item of over.checklist) {
    const i = checklist.findIndex(c => c.id === item.id);
    if (i >= 0) checklist[i] = item;
    else checklist.push(item);
  }
  const union = (a: string[], b: string[]) => [...new Set([...a, ...b])];
  return {
    ...base,
    match: {
      repos: union(base.match.repos, over.match.repos),
      folders: union(base.match.folders, over.match.folders),
    },
    rules: `${base.rules.trimEnd()}\n\n## Owner additions\n\n${over.rules.trimStart()}`,
    checklist,
    // The overlay's identity replaces the public one; without one the public one stays.
    ...(over.identity ?? base.identity ? { identity: over.identity ?? base.identity } : {}),
    // The overlay's autonomy replaces the public one too. A cap can only be lowered: the lower
    // of the two applies, so an overlay can never lift a program's cap.
    ...(over.autonomy ?? base.autonomy ? { autonomy: over.autonomy ?? base.autonomy } : {}),
    ...(over.autonomyCap ?? base.autonomyCap ? { autonomyCap: lowerLevel(base.autonomyCap, over.autonomyCap) } : {}),
  };
}

export function loadProfiles(dirs: string[]): Profile[] {
  const byName = new Map<string, Profile>();
  for (const root of dirs) {
    if (!existsSync(root) || !statSync(root).isDirectory()) continue;
    const names = readdirSync(root, { withFileTypes: true })
      .filter(d => d.isDirectory() && !d.name.startsWith('_'))
      .map(d => d.name)
      .sort();
    for (const name of names) {
      const p = loadOne(join(root, name), name);
      const prev = byName.get(name);
      byName.set(name, prev ? merge(prev, p) : p);
    }
  }
  return [...byName.values()];
}

export function matchProfiles(profiles: Profile[], ctx: MatchContext): Profile[] {
  const named = new Set(ctx.named ?? []);
  const hit = profiles.filter(p => {
    if (named.has(p.name)) return true;
    if (ctx.repo !== undefined && p.match.repos.some(g => picomatch.isMatch(ctx.repo!, g))) return true;
    if (ctx.folder !== undefined &&
        p.match.folders.some(g => picomatch.isMatch(ctx.folder!, expandHome(g), { dot: true }))) return true;
    return false;
  });
  const rank = (p: Profile) => layers.indexOf(p.layer);
  return hit.sort((a, b) => rank(a) - rank(b) || a.name.localeCompare(b.name));
}

/** The owner's default identity from `<dir>/_personal/match.yaml`; a later dir (the overlay) wins. */
export function loadPersonalIdentity(dirs: string[]): Identity | undefined {
  let identity: Identity | undefined;
  for (const root of dirs) {
    const f = join(root, '_personal', 'match.yaml');
    if (!existsSync(f)) continue;
    const p = readYaml(f, personalSchema, {});
    if (p.identity) identity = p.identity;
  }
  return identity;
}

const identityLayers = ['org', 'program'] as const; // most specific first; _personal comes last

/**
 * The commit identity for a task: among the matched profiles, the most specific layer that
 * defines one wins (org, then program), else the _personal identity, else null (the repo's own
 * git config applies). Two profiles at that layer with different identities is an error.
 */
export function resolveIdentity(matched: Profile[], personal: Identity | undefined): Identity | null {
  for (const layer of identityLayers) {
    const defs = matched.filter(p => p.layer === layer && p.identity)
      .sort((a, b) => a.name.localeCompare(b.name));
    if (defs.length === 0) continue;
    const key = (i: Identity) => `${i.name} <${i.email}>`;
    if (new Set(defs.map(p => key(p.identity!))).size > 1) {
      const list = defs.map(p => `${p.name} (${key(p.identity!)})`).join(', ');
      throw new Error(`conflicting identity at layer ${layer}: ${list}; give one of them the other's identity, ` +
        'or remove one, so a single identity applies');
    }
    return defs[0]!.identity!;
  }
  return personal ?? null;
}

/** The profile with the lowest value of `get` (ties: first by name), or undefined if none sets it. */
function lowest(ps: Profile[], get: (p: Profile) => AutonomyLevel | undefined): Profile | undefined {
  return ps.filter(p => get(p) !== undefined)
    .sort((a, b) => rankOf(get(a)!) - rankOf(get(b)!) || a.name.localeCompare(b.name))[0];
}

/**
 * The autonomy level for a task. Like identity, the most specific matched layer that sets
 * `autonomy` wins (org, then program), else the config default; two profiles at that layer that
 * disagree give the lower level. Then the lowest `autonomy_cap` among all matched profiles, of
 * any layer, lowers the level if it is above the cap.
 */
export function resolveAutonomy(matched: Profile[], configDefault: AutonomyLevel): Autonomy {
  let level = configDefault;
  let source = 'config';
  for (const layer of identityLayers) {
    const p = lowest(matched.filter(m => m.layer === layer), m => m.autonomy);
    if (p) { level = p.autonomy!; source = `profile:${p.name}`; break; }
  }
  const capper = lowest(matched, m => m.autonomyCap);
  const cap = capper?.autonomyCap ?? null;
  if (cap !== null && rankOf(cap) < rankOf(level)) level = cap;
  return { level, source, cap, capSource: capper ? `profile:${capper.name}` : null };
}
