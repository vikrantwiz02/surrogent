#!/usr/bin/env node
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Command } from 'commander';
import { loadConfig } from './config.js';
import { loadPersonalIdentity, loadProfiles, matchProfiles, resolveAutonomy, resolveIdentity } from './profiles.js';
import { buildRules } from './rules.js';
import { scoreRound, validateChecklist } from './checklist.js';
import { decideNext, type NeedsOwnerMarker } from './stop.js';
import { checkDiff, checkText } from './outgoing.js';
import { escapeReport } from './escape.js';
import type { Config } from './types.js';

class BadInput extends Error {}

const surrogentHome = (): string =>
  process.env.SURROGENT_HOME ?? resolve(dirname(fileURLToPath(import.meta.url)), '../../..');

function readText(file: string): string {
  try {
    return readFileSync(file, 'utf8');
  } catch (e) {
    throw new BadInput(`Cannot read ${file}: ${(e as Error).message}`);
  }
}

function readJson(file: string): unknown {
  const text = readText(file);
  try {
    return JSON.parse(text);
  } catch (e) {
    throw new BadInput(`Invalid JSON in ${file}: ${(e as Error).message}`);
  }
}

function resolveConfig(explicit?: string): Config {
  const userCfg = join(homedir(), '.surrogent', 'config.yaml');
  const path =
    explicit ??
    process.env.SURROGENT_CONFIG ??
    (existsSync(userCfg) ? userCfg : join(surrogentHome(), 'config', 'config.yaml'));
  return loadConfig(path);
}

function readStdin(): string {
  if (process.stdin.isTTY) throw new BadInput('no input: pass --file or pipe text on stdin');
  try {
    return readFileSync(0, 'utf8');
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === 'EOF') return '';
    throw new BadInput(`Cannot read stdin: ${(e as Error).message}`);
  }
}

const collect = (v: string, prev: string[]): string[] => [...prev, v];
const out = (v: unknown): void => { process.stdout.write(JSON.stringify(v, null, 2) + '\n'); };

const program = new Command();
program.name('surrogent-brain').exitOverride();
program.configureOutput({ writeErr: s => process.stderr.write(s) });

const selection = (c: Command): Command =>
  c.option('--repo <owner/name>').option('--folder <path>')
    .option('--use <name>', 'named profile (repeatable)', collect, [] as string[])
    .option('--config <file>');

function select(o: { repo?: string; folder?: string; use: string[]; config?: string }) {
  const config = resolveConfig(o.config);
  const all = loadProfiles(config.profileDirs);
  const matched = matchProfiles(all, { repo: o.repo, folder: o.folder, named: o.use });
  return { config, matched };
}

// The commit identity for the selection (see resolveIdentity); a same-layer conflict exits 2.
function identityOf(config: Config, matched: ReturnType<typeof matchProfiles>) {
  return resolveIdentity(matched, loadPersonalIdentity(config.profileDirs));
}

selection(program.command('profiles')).action(o => {
  const { config, matched } = select(o);
  const identity = identityOf(config, matched);
  out({ profiles: matched.map(p => ({ name: p.name, layer: p.layer, dir: p.dir })), identity });
});

selection(program.command('identity')).action(o => {
  const { config, matched } = select(o);
  out(identityOf(config, matched));
});

// {"level", "source", "cap", "capSource"} for the selection (see resolveAutonomy).
selection(program.command('autonomy')).action(o => {
  const { config, matched } = select(o);
  out(resolveAutonomy(matched, config.autonomy.default));
});

selection(program.command('rules'))
  .option('--project <file>').option('--task <file>')
  .action(o => {
    const { config, matched } = select(o);
    const dirs = config.profileDirs;
    if (dirs.length === 0) throw new BadInput('config has no profileDirs');
    const safetyFile = join(dirs[0]!, '_safety', 'rules.md');
    if (!existsSync(safetyFile)) throw new BadInput(`Missing safety rules: ${safetyFile}`);
    const safety = readText(safetyFile);
    let personal = '';
    for (const d of dirs) {
      const f = join(d, '_personal', 'rules.md');
      if (existsSync(f)) personal = readText(f);
    }
    const playbook = join(surrogentHome(), 'docs', 'review-playbook.md');
    if (!existsSync(playbook)) throw new BadInput(`Missing universal rules: ${playbook}`);
    const universal = readText(playbook);
    const project = o.project ? readText(o.project) : undefined;
    const task = o.task ? readText(o.task) : undefined;
    process.stdout.write(buildRules({ safety, universal, personal, profiles: matched, project, task }) + '\n');
  });

program.command('score').requiredOption('--checklist <file>').requiredOption('--results <file>')
  .action(o => {
    let items;
    try { items = validateChecklist(readJson(o.checklist)); }
    catch (e) { throw new BadInput(e instanceof BadInput ? e.message : `Invalid checklist ${o.checklist}: ${(e as Error).message}`); }
    const results = readJson(o.results);
    if (!Array.isArray(results)) throw new BadInput(`Invalid results ${o.results}: must be an array`);
    let score;
    try { score = scoreRound(items, results); }
    catch (e) { throw new BadInput(`Invalid results ${o.results}: ${(e as Error).message}`); }
    out(score);
    process.exitCode = score.gatesPassed ? 0 : 1;
  });

// The first existing needs-owner marker file, or undefined. Its first line is the reason.
function needsOwnerMarker(files: string[]): NeedsOwnerMarker | undefined {
  for (const f of files) {
    if (!existsSync(f)) continue;
    let reason = '';
    try { reason = readFileSync(f, 'utf8').split('\n')[0]!.trim(); } catch { /* exists but unreadable: still a stop */ }
    return { reason: reason || `needs-owner marker ${f}` };
  }
  return undefined;
}

program.command('next').requiredOption('--history <file>').option('--config <file>')
  .option('--needs-owner-marker <file>', 'stop for the owner if this file exists (repeatable)', collect, [] as string[])
  .action(o => {
    const history = readJson(o.history);
    if (!Array.isArray(history)) throw new BadInput(`Invalid history ${o.history}: must be an array`);
    const decision = decideNext(history, resolveConfig(o.config).limits, needsOwnerMarker(o.needsOwnerMarker));
    out(decision);
    process.exitCode = decision.action === 'finish' ? 0 : 1;
  });

program.command('check-text').option('--file <file>').action(o => {
  const findings = checkText(o.file ? readText(o.file) : readStdin());
  out(findings);
  process.exitCode = findings.length > 0 ? 1 : 0;
});

program.command('check-diff').action(() => {
  const findings = checkDiff(readStdin());
  out(findings);
  process.exitCode = findings.length > 0 ? 1 : 0;
});

program.command('escape').requiredOption('--stats <file>').action(o => {
  const stats = readJson(o.stats);
  if (!Array.isArray(stats)) throw new BadInput(`Invalid stats ${o.stats}: must be an array`);
  try { out(escapeReport(stats)); }
  catch (e) { throw new BadInput(`Invalid stats ${o.stats}: ${(e as Error).message}`); }
});

program.command('config').option('--config <file>').action(o => { out(resolveConfig(o.config)); });

try {
  program.parse(process.argv);
} catch (e) {
  const err = e as { code?: string; exitCode?: number; message: string };
  if (err.code === 'commander.helpDisplayed' || err.code === 'commander.version') process.exit(0);
  if (typeof err.code === 'string' && err.code.startsWith('commander.')) process.exit(2);
  process.stderr.write(`surrogent-brain: ${err.message.split('\n')[0]}\n`);
  process.exit(2);
}
