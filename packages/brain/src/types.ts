export type Layer = 'safety' | 'universal' | 'personal' | 'program' | 'org' | 'project' | 'task';
/** The git author and committer for commits made under a profile. */
export interface Identity { name: string; email: string }
export interface Profile { name: string; layer: 'program' | 'org'; dir: string;
  match: { repos: string[]; folders: string[] }; rules: string; checklist: ChecklistItem[]; identity?: Identity }
export interface MatchContext { repo?: string /* "owner/name" */; folder?: string /* absolute */; named?: string[] }
export interface ChecklistItem { id: string; text: string; weight: number /* 1–5 */; gate: boolean;
  layer: Layer; source: string; overrides?: string /* id or rule it wins over, with reason */ }
export interface ItemResult { id: string; pass: boolean; reason: string; evidence?: string }
export interface RoundScore { score: number /* 0–10, one decimal */; gatesPassed: boolean; failed: ItemResult[]; missing: string[] }
export type Decision = { action: 'finish'; reason: 'ten' }
  | { action: 'continue'; reason: 'improving' | 'first-round' }
  | { action: 'stop'; reason: 'plateau' | 'round-limit' | 'needs-owner' /* no test command, or checks changed git hooks */;
      detail?: string /* the needs-owner marker's reason, when a marker caused the stop */ };
export interface Finding { kind: 'ai-attribution' | 'secret'; match: string; line: number }
export interface LayerStat { name: string; defectiveSeen: number; caught: number }
export interface EscapeReport { layers: { name: string; missRate: number; missUpper95: number }[];
  escapeRate: number; escapeUpper95: number }
export interface Config { attribution: 'ask' | 'none'; profileDirs: string[]; roles: Record<'planner'|'worker'|'grader'|'reviewer2'|'lessons', { model: string; effort: string }>;
  limits: { maxRounds: number; plateauRounds: number } }
