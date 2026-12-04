import { mkdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { execa } from 'execa';
import { stringify } from 'yaml';

/** Runs `gh <args>` and returns stdout. Injectable so tests make no network calls. */
export type GhRunner = (args: string[]) => Promise<string>;

// Harvest is read-only: pr list/view, issue list/view, and api without any method or field flags
// (a plain `gh api` is a GET).
export function assertReadOnlyGh(args: string[]): void {
  const [cmd, sub] = args;
  const ok = (cmd === 'pr' || cmd === 'issue') && (sub === 'list' || sub === 'view');
  if (cmd === 'api') {
    const bad = args.slice(1).some((a) => /^(-X|--method|-f|-F|--field|--raw-field|--input)$/.test(a) || /^--(method|field|raw-field|input)=/.test(a));
    if (!bad) return;
  } else if (ok) return;
  throw new Error(`refusing a gh call that is not read-only: gh ${args.join(' ')}`);
}

export const ghRunner: GhRunner = async (args) => {
  assertReadOnlyGh(args);
  return (await execa('gh', args)).stdout;
};

const TEST_PATH = /(^|\/)(tests?|__tests__|spec)\/|\.(test|spec)\.[A-Za-z]+$|(^|\/)test_[^/]*\.py$|_test\.(go|py)$/;

interface Pr {
  number: number;
  mergeCommit?: { oid?: string } | null;
  closingIssuesReferences?: Array<{ number: number }>;
  files?: Array<{ path: string }>;
}

export interface HarvestOptions { repo: string; limit: number; out: string }

/** Writes a draft task YAML for each merged PR that links an issue and changes test files. */
export async function harvest(opts: HarvestOptions, gh: GhRunner = ghRunner): Promise<string[]> {
  if (!/^[\w.-]+\/[\w.-]+$/.test(opts.repo)) throw new Error(`repo must be owner/name: ${opts.repo}`);
  const prs = JSON.parse(await gh(['pr', 'list', '--repo', opts.repo, '--state', 'merged', '--limit', String(opts.limit),
    '--json', 'number,mergeCommit,closingIssuesReferences,files'])) as Pr[];
  mkdirSync(resolve(opts.out), { recursive: true });
  const written: string[] = [];
  for (const pr of prs) {
    const issueNo = pr.closingIssuesReferences?.[0]?.number;
    const fix = pr.mergeCommit?.oid;
    const tests = (pr.files ?? []).map((f) => f.path).filter((p) => TEST_PATH.test(p));
    if (issueNo === undefined || !fix || !/^[0-9a-f]{40}$/.test(fix) || tests.length === 0) continue;
    const commit = JSON.parse(await gh(['api', `repos/${opts.repo}/commits/${fix}`])) as { parents?: Array<{ sha?: string }> };
    const base = commit.parents?.[0]?.sha;
    if (!base || !/^[0-9a-f]{40}$/.test(base)) continue;
    const issue = JSON.parse(await gh(['issue', 'view', String(issueNo), '--repo', opts.repo, '--json', 'title,body'])) as { title?: string; body?: string };
    const id = `${opts.repo.replace('/', '-')}-${pr.number}`;
    const doc = { id, repo: `https://github.com/${opts.repo}`, base, fix,
      issue: `${issue.title ?? ''}\n\n${issue.body ?? ''}`.trim(), test_files: tests, test_command: '', kind: 'bugfix' };
    const file = join(resolve(opts.out), `${id}.yml`);
    writeFileSync(file, `# DRAFT: fill in test_command (and setup_command), check kind, then run \`surrogent-backtest validate\`.\n${stringify(doc)}`);
    written.push(file);
  }
  return written;
}
