import { spawnSync } from 'node:child_process';
import { execa } from 'execa';
import { closeSync, mkdirSync, openSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, beforeAll, describe, expect, it } from 'vitest';

const pkg = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const cli = join(pkg, 'dist', 'cli.js');

const cfgYaml = (dirs: string[], maxRounds = 5) => `attribution: ask
profileDirs:
${dirs.map(d => `  - ${d}`).join('\n')}
roles:
  planner: { model: m1, effort: e1 }
  worker: { model: m2, effort: e2 }
  grader: { model: m3, effort: e3 }
  reviewer2: { model: m4, effort: e4 }
  lessons: { model: m5, effort: e5 }
limits:
  maxRounds: ${maxRounds}
  plateauRounds: 2
`;

function write(file: string, text: string) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, text);
}

interface Env { root: string; home: string; pub: string; pers: string; cfg: string; env: Record<string, string> }

// Every temp folder a test makes, removed after each test.
const tmps: string[] = [];
afterEach(() => { while (tmps.length) rmSync(tmps.pop()!, { recursive: true, force: true }); });

function setup(): Env {
  const root = mkdtempSync(join(tmpdir(), 'sg-root-')); tmps.push(root);
  const home = mkdtempSync(join(tmpdir(), 'sg-home-')); tmps.push(home);
  const pub = join(root, 'public', 'profiles');
  const pers = join(root, 'personal', 'profiles');
  write(join(pub, '_safety', 'rules.md'), 'SAFETY-PUBLIC');
  write(join(pers, '_safety', 'rules.md'), 'SAFETY-PERSONAL-IGNORED');
  write(join(pers, '_personal', 'rules.md'), 'PERSONAL-RULES');
  write(join(pub, 'gsoc', 'match.yaml'), 'layer: program\nrepos: ["example-org/*"]\n');
  write(join(pub, 'gsoc', 'rules.md'), 'GSOC-RULES');
  write(join(root, 'docs', 'review-playbook.md'), 'UNIVERSAL-RULES');
  const cfg = join(root, 'config', 'config.yaml');
  write(cfg, cfgYaml([pub, pers]));
  return { root, home, pub, pers, cfg, env: { HOME: home, SURROGENT_HOME: root } };
}

const run = (e: Env, args: string[], opts: { input?: string; env?: Record<string, string> } = {}) =>
  execa('node', [cli, ...args], {
    reject: false,
    input: opts.input ?? '',
    env: { ...e.env, ...opts.env },
    extendEnv: false,
    cwd: e.home,
  });

// extendEnv is false, so make sure node is still found.
const withPath = (e: Env): Env => ({ ...e, env: { ...e.env, PATH: process.env.PATH ?? '' } });

const item = (id: string, gate: boolean, weight = 3) =>
  ({ id, text: `t-${id}`, weight, gate, layer: 'task', source: 'test' });

beforeAll(async () => {
  await execa('pnpm', ['-C', pkg, 'build']);
}, 120_000);

describe('surrogent-brain cli', () => {
  it('profiles prints matched profiles', async () => {
    const e = withPath(setup());
    const r = await run(e, ['profiles', '--repo', 'example-org/example-repo']);
    expect(r.exitCode).toBe(0);
    expect(JSON.parse(r.stdout)).toEqual({
      profiles: [{ name: 'gsoc', layer: 'program', dir: join(e.pub, 'gsoc') }],
      identity: null,
    });
    const n = await run(e, ['profiles', '--use', 'gsoc']);
    expect(JSON.parse(n.stdout).profiles).toHaveLength(1);
    const none = await run(e, ['profiles', '--repo', 'other/thing']);
    expect(JSON.parse(none.stdout)).toEqual({ profiles: [], identity: null });
  });

  it('profiles and identity print the resolved identity: org over program over _personal', async () => {
    const e = withPath(setup());
    write(join(e.pers, '_personal', 'match.yaml'), 'identity: { name: "Dev One", email: "dev@users.example.com" }\n');
    write(join(e.pers, 'acme', 'match.yaml'), 'layer: org\nrepos: ["acme/*"]\nidentity: { name: "Dev One", email: "dev@acme.example.com" }\n');
    write(join(e.pers, 'acme', 'rules.md'), 'ACME');
    const acme = { name: 'Dev One', email: 'dev@acme.example.com' };
    const oss = { name: 'Dev One', email: 'dev@users.example.com' };
    const p = await run(e, ['profiles', '--repo', 'acme/x']);
    expect(p.exitCode).toBe(0);
    expect(JSON.parse(p.stdout).identity).toEqual(acme);
    const i = await run(e, ['identity', '--repo', 'acme/x']);
    expect(i.exitCode).toBe(0);
    expect(JSON.parse(i.stdout)).toEqual(acme);
    // gsoc sets none, so the _personal identity applies.
    expect(JSON.parse((await run(e, ['identity', '--repo', 'example-org/x'])).stdout)).toEqual(oss);
    expect(JSON.parse((await run(e, ['profiles', '--repo', 'other/x'])).stdout).identity).toEqual(oss);
  });

  it('identity prints null when no profile defines one', async () => {
    const e = withPath(setup());
    const r = await run(e, ['identity', '--repo', 'example-org/x']);
    expect(r.exitCode).toBe(0);
    expect(r.stdout.trim()).toBe('null');
  });

  it('profiles and identity exit 2 when two profiles at one layer disagree', async () => {
    const e = withPath(setup());
    for (const [n, mail] of [['alpha-org', 'a@example.com'], ['zeta-org', 'z@example.com']]) {
      write(join(e.pers, n, 'match.yaml'), `layer: org\nrepos: ["shared/*"]\nidentity: { name: "Dev One", email: "${mail}" }\n`);
      write(join(e.pers, n, 'rules.md'), 'R');
    }
    for (const cmd of ['profiles', 'identity']) {
      const r = await run(e, [cmd, '--repo', 'shared/x']);
      expect(r.exitCode).toBe(2);
      expect(r.stdout).toBe('');
      expect(r.stderr).toMatch(/identity.*alpha-org.*a@example\.com.*zeta-org.*z@example\.com/);
      expect(r.stderr.trim().split('\n')).toHaveLength(1);
    }
  });

  it('autonomy prints level, source, cap and capSource: ask with no setting', async () => {
    const e = withPath(setup());
    const r = await run(e, ['autonomy', '--repo', 'other/x']);
    expect(r.exitCode).toBe(0);
    expect(JSON.parse(r.stdout)).toEqual({ level: 'ask', source: 'config', cap: null, capSource: null });
  });

  it('autonomy: config default, profile level, most specific layer, lowest cap', async () => {
    const e = withPath(setup());
    write(e.cfg, `${cfgYaml([e.pub, e.pers])}autonomy:\n  default: review\n`);
    write(join(e.pub, 'gsoc', 'match.yaml'), 'layer: program\nrepos: ["example-org/*"]\nautonomy: full\nautonomy_cap: review\n');
    write(join(e.pers, 'acme', 'match.yaml'), 'layer: org\nrepos: ["acme/*", "example-org/*"]\nautonomy: trusted\n');
    write(join(e.pers, 'acme', 'rules.md'), 'ACME');
    write(join(e.pers, 'strict', 'match.yaml'), 'layer: program\nrepos: ["acme/strict"]\nautonomy_cap: ask\n');
    write(join(e.pers, 'strict', 'rules.md'), 'STRICT');
    const auto = async (args: string[]) => {
      const r = await run(e, ['autonomy', ...args]);
      expect(r.exitCode, r.stderr).toBe(0);
      return JSON.parse(r.stdout);
    };
    expect(await auto(['--repo', 'other/x'])).toEqual({ level: 'review', source: 'config', cap: null, capSource: null });
    expect(await auto(['--repo', 'acme/x'])).toEqual({ level: 'trusted', source: 'profile:acme', cap: null, capSource: null });
    // org beats program for the level; the program's cap still lowers it.
    expect(await auto(['--repo', 'example-org/x']))
      .toEqual({ level: 'review', source: 'profile:acme', cap: 'review', capSource: 'profile:gsoc' });
    // Two caps: the lowest applies.
    expect(await auto(['--repo', 'acme/strict', '--use', 'gsoc']))
      .toEqual({ level: 'ask', source: 'profile:acme', cap: 'ask', capSource: 'profile:strict' });
  });

  it('autonomy exits 2 naming the file for an unknown value in match.yaml or config', async () => {
    const e = withPath(setup());
    write(join(e.pub, 'gsoc', 'match.yaml'), 'layer: program\nrepos: ["example-org/*"]\nautonomy: yolo\n');
    const r = await run(e, ['autonomy', '--repo', 'example-org/x']);
    expect(r.exitCode).toBe(2);
    expect(r.stdout).toBe('');
    expect(r.stderr).toContain(join(e.pub, 'gsoc', 'match.yaml'));
    write(join(e.pub, 'gsoc', 'match.yaml'), 'layer: program\nrepos: ["example-org/*"]\nautonomy_cap: never\n');
    expect((await run(e, ['autonomy', '--repo', 'other/x'])).exitCode).toBe(2);
    write(join(e.pub, 'gsoc', 'match.yaml'), 'layer: program\nrepos: ["example-org/*"]\n');
    write(e.cfg, `${cfgYaml([e.pub, e.pers])}autonomy:\n  default: always\n`);
    const c = await run(e, ['autonomy', '--repo', 'other/x']);
    expect(c.exitCode).toBe(2);
    expect(c.stderr).toMatch(/autonomy\.default/);
  });

  it('rules builds layers and reads _safety from the first dir only', async () => {
    const e = withPath(setup());
    write(join(e.root, 'proj.md'), 'PROJECT-RULES');
    write(join(e.root, 'task.md'), 'TASK-RULES');
    const r = await run(e, ['rules', '--repo', 'example-org/x', '--project', join(e.root, 'proj.md'), '--task', join(e.root, 'task.md')]);
    expect(r.exitCode).toBe(0);
    for (const s of ['SAFETY-PUBLIC', 'UNIVERSAL-RULES', 'PERSONAL-RULES', 'GSOC-RULES', 'PROJECT-RULES', 'TASK-RULES']) {
      expect(r.stdout).toContain(s);
    }
    expect(r.stdout).not.toContain('SAFETY-PERSONAL-IGNORED');
  });

  it('rules exits 2 when the first dir has no _safety', async () => {
    const e = withPath(setup());
    const cfg = join(e.root, 'c2.yaml');
    write(cfg, cfgYaml([e.pers.replace('personal', 'empty'), e.pers]));
    const r = await run(e, ['rules', '--config', cfg]);
    expect(r.exitCode).toBe(2);
    expect(r.stderr).toContain('_safety');
    expect(r.stderr).not.toContain('    at ');
  });

  it('score prints a RoundScore and exits 0 when gates pass', async () => {
    const e = withPath(setup());
    write(join(e.root, 'cl.json'), JSON.stringify([item('a', true), item('b', false)]));
    write(join(e.root, 'ok.json'), JSON.stringify([{ id: 'a', pass: true, reason: 'r' }, { id: 'b', pass: true, reason: 'r' }]));
    const r = await run(e, ['score', '--checklist', join(e.root, 'cl.json'), '--results', join(e.root, 'ok.json')]);
    expect(r.exitCode).toBe(0);
    expect(JSON.parse(r.stdout)).toMatchObject({ score: 10, gatesPassed: true });
    write(join(e.root, 'bad.json'), JSON.stringify([{ id: 'a', pass: false, reason: 'r' }, { id: 'b', pass: true, reason: 'r' }]));
    const f = await run(e, ['score', '--checklist', join(e.root, 'cl.json'), '--results', join(e.root, 'bad.json')]);
    expect(f.exitCode).toBe(1);
    expect(JSON.parse(f.stdout).gatesPassed).toBe(false);
  });

  it('score exits 2 on malformed checklist JSON with the file name in stderr', async () => {
    const e = withPath(setup());
    const cl = join(e.root, 'broken-checklist.json');
    write(cl, '{not json');
    write(join(e.root, 'r.json'), '[]');
    const r = await run(e, ['score', '--checklist', cl, '--results', join(e.root, 'r.json')]);
    expect(r.exitCode).toBe(2);
    expect(r.stderr).toContain('broken-checklist.json');
    expect(r.stderr.trim().split('\n')).toHaveLength(1);
  });

  it('next prints a Decision: finish exits 0, otherwise 1', async () => {
    const e = withPath(setup());
    const ten = { score: 10, gatesPassed: true, failed: [], missing: [] };
    const six = { score: 6, gatesPassed: true, failed: [], missing: [] };
    write(join(e.root, 'h1.json'), JSON.stringify([ten]));
    const a = await run(e, ['next', '--history', join(e.root, 'h1.json')]);
    expect(a.exitCode).toBe(0);
    expect(JSON.parse(a.stdout)).toEqual({ action: 'finish', reason: 'ten' });
    write(join(e.root, 'h2.json'), JSON.stringify([six]));
    const b = await run(e, ['next', '--history', join(e.root, 'h2.json')]);
    expect(b.exitCode).toBe(1);
    expect(JSON.parse(b.stdout).action).toBe('continue');
    const lim = join(e.root, 'lim.yaml');
    write(lim, cfgYaml([e.pub], 1));
    const c = await run(e, ['next', '--history', join(e.root, 'h2.json'), '--config', lim]);
    expect(c.exitCode).toBe(1);
    expect(JSON.parse(c.stdout)).toEqual({ action: 'stop', reason: 'round-limit' });
  });

  it('next --needs-owner-marker: an existing marker stops for the owner whatever the history says', async () => {
    const e = withPath(setup());
    const ten = { score: 10, gatesPassed: true, failed: [], missing: [] };
    const lint = { score: 6, gatesPassed: false, missing: [], failed: [{ id: 'checks-pass', pass: false, reason: 'lint fails' }] };
    write(join(e.root, 'h1.json'), JSON.stringify([ten]));
    write(join(e.root, 'h2.json'), JSON.stringify([lint]));
    const marker = join(e.root, 'run', 'needs-owner');
    write(marker, 'checks changed git hooks — needs owner\nthe git dir moved\n');
    const absent = join(e.root, 'state', 'needs-owner-x');
    for (const h of ['h1.json', 'h2.json']) {
      const r = await run(e, ['next', '--history', join(e.root, h), '--needs-owner-marker', absent, '--needs-owner-marker', marker]);
      expect(r.exitCode).toBe(1);
      expect(JSON.parse(r.stdout)).toEqual({ action: 'stop', reason: 'needs-owner', detail: 'checks changed git hooks — needs owner' });
    }
    // Only markers that exist count.
    const c = await run(e, ['next', '--history', join(e.root, 'h1.json'), '--needs-owner-marker', absent]);
    expect(c.exitCode).toBe(0);
    expect(JSON.parse(c.stdout)).toEqual({ action: 'finish', reason: 'ten' });
  });

  it('check-text exits 1 on attribution', async () => {
    const e = withPath(setup());
    const r = await run(e, ['check-text'], { input: 'Fix bug\n\nCo-Authored-By: Claude <x@example.com>\n' });
    expect(r.exitCode).toBe(1);
    expect(JSON.parse(r.stdout)[0].kind).toBe('ai-attribution');
    write(join(e.root, 'clean.txt'), 'plain message');
    const ok = await run(e, ['check-text', '--file', join(e.root, 'clean.txt')]);
    expect(ok.exitCode).toBe(0);
    expect(JSON.parse(ok.stdout)).toEqual([]);
  });

  it('check-diff flags a secret on an added line', async () => {
    const e = withPath(setup());
    const secret = ['gh', 'p_'].join('') + 'a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8';
    const diff = `+++ b/f.txt\n@@ -0,0 +1 @@\n+token = ${secret}\n`;
    const r = await run(e, ['check-diff'], { input: diff });
    expect(r.exitCode).toBe(1);
    expect(JSON.parse(r.stdout)[0].kind).toBe('secret');
    const ok = await run(e, ['check-diff'], { input: '+++ b/f.txt\n+hello\n' });
    expect(ok.exitCode).toBe(0);
  });

  it('check-text and check-diff exit 2 when stdin cannot be read', async () => {
    const e = withPath(setup());
    const fd = openSync(e.root, 'r'); // a directory fd: reading it fails with EISDIR
    for (const cmd of ['check-text', 'check-diff']) {
      const r = spawnSync('node', [cli, cmd], { stdio: [fd, 'pipe', 'pipe'], encoding: 'utf8', env: e.env, cwd: e.home });
      expect(r.status).toBe(2);
      expect(r.stdout).toBe('');
      expect(r.stderr).toContain('Cannot read stdin');
      expect(r.stderr.trim().split('\n')).toHaveLength(1);
    }
    closeSync(fd);
  });

  it('escape prints an EscapeReport and exits 0', async () => {
    const e = withPath(setup());
    write(join(e.root, 's.json'), JSON.stringify([{ name: 'worker', defectiveSeen: 10, caught: 8 }, { name: 'grader', defectiveSeen: 2, caught: 1 }]));
    const r = await run(e, ['escape', '--stats', join(e.root, 's.json')]);
    expect(r.exitCode).toBe(0);
    const j = JSON.parse(r.stdout);
    expect(j.layers).toHaveLength(2);
    expect(j.escapeRate).toBeCloseTo(0.1);
  });

  it('config prints the loaded config', async () => {
    const e = withPath(setup());
    const r = await run(e, ['config']);
    expect(r.exitCode).toBe(0);
    const j = JSON.parse(r.stdout);
    expect(j.profileDirs).toEqual([e.pub, e.pers]);
    expect(j.roles.worker).toEqual({ model: 'm2', effort: 'e2' });
  });

  it('config resolution prefers --config over SURROGENT_CONFIG over ~/.surrogent over SURROGENT_HOME', async () => {
    const e = withPath(setup());
    const mk = (n: string, rounds: number) => { const f = join(e.root, n); write(f, cfgYaml([e.pub], rounds)); return f; };
    const flag = mk('flag.yaml', 11);
    const envf = mk('env.yaml', 22);
    const lim = async (args: string[], env: Record<string, string> = {}) =>
      JSON.parse((await run(e, ['config', ...args], { env })).stdout).limits.maxRounds;
    expect(await lim([], {})).toBe(5);
    write(join(e.home, '.surrogent', 'config.yaml'), cfgYaml([e.pub], 33));
    expect(await lim([])).toBe(33);
    expect(await lim([], { SURROGENT_CONFIG: envf })).toBe(22);
    expect(await lim(['--config', flag], { SURROGENT_CONFIG: envf })).toBe(11);
  });

  it('config exits 2 naming the file when YAML is bad', async () => {
    const e = withPath(setup());
    const f = join(e.root, 'bad-config.yaml');
    write(f, 'a: [unclosed');
    const r = await run(e, ['config', '--config', f]);
    expect(r.exitCode).toBe(2);
    expect(r.stderr).toContain('bad-config.yaml');
  });
});
