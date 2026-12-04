#!/usr/bin/env node
import { mkdirSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { Command } from 'commander';
import { loadTasks } from './dataset.js';
import { harvest } from './harvest.js';
import { buildReport, renderMarkdown } from './report.js';
import { loadInvalidTasks, loadJudgedRuns, runBacktest } from './run.js';
import { validateTask } from './validate.js';

const defaultCache = join(homedir(), '.surrogent', 'backtest', 'cache');
const program = new Command('surrogent-backtest').description('Replay merged PRs against the surrogent skill');

program.command('validate').requiredOption('--tasks <dir>').option('--cache <dir>', 'repo cache', defaultCache)
  .action(async (o: { tasks: string; cache: string }) => {
    let bad = 0;
    for (const t of loadTasks(o.tasks)) {
      const r = await validateTask(t, o.cache);
      console.log(`${r.valid ? 'ok  ' : 'FAIL'} ${t.id}${r.reason ? `: ${r.reason}` : ''}`);
      if (!r.valid) bad++;
    }
    if (bad) process.exitCode = 1;
  });

program.command('run').requiredOption('--tasks <dir>').option('--out <dir>', 'output folder', 'backtest-out')
  .option('--cache <dir>', 'repo cache', defaultCache).option('--limit <n>', 'run only the first n tasks', (v) => Number.parseInt(v, 10))
  .option('--model <m>').option('--overlay <path>', 'private overlay passed to install.sh').option('--yes-cost', 'allow more than 10 tasks (spending is not capped)')
  .action(async (o: { tasks: string; out: string; cache: string; limit?: number; model?: string; overlay?: string; yesCost?: boolean }) => {
    if (!process.env.ANTHROPIC_API_KEY) throw new Error('ANTHROPIC_API_KEY is not set. The backtest runs claude in a clean HOME and authenticates only through that variable. Supply it for this one command from the Keychain, for example: ANTHROPIC_API_KEY=$(security find-generic-password -s claude-code-api-key -w) surrogent-backtest run ... (see the README, "Security limits").');
    await runBacktest(loadTasks(o.tasks), { cacheDir: o.cache, outDir: o.out, model: o.model, overlay: o.overlay, limit: o.limit, yesCost: o.yesCost });
  });

program.command('report').requiredOption('--out <dir>').action((o: { out: string }) => {
  const report = buildReport(loadJudgedRuns(o.out), loadInvalidTasks(o.out));
  const bad = Object.values(report.malformedFiles).reduce((a, b) => a + b, 0);
  if (bad > 0) console.warn(`warning: ${bad} malformed round file(s); each counted as its layer having run and missed`);
  writeFileSync(join(resolve(o.out), 'report.json'), JSON.stringify(report, null, 2) + '\n');
  const md = renderMarkdown(report);
  writeFileSync(join(resolve(o.out), 'report.md'), md);
  console.log(md);
});

program.command('harvest').requiredOption('--repo <owner/name>').requiredOption('--limit <n>', 'merged PRs to look at', (v) => Number.parseInt(v, 10))
  .requiredOption('--out <dir>').action(async (o: { repo: string; limit: number; out: string }) => {
    mkdirSync(resolve(o.out), { recursive: true });
    const files = await harvest(o);
    for (const f of files) console.log(f);
    console.log(`${files.length} draft task(s) written; fill in test_command before validating`);
  });

program.parseAsync().catch((e: Error) => { console.error(e.message); process.exit(1); });
