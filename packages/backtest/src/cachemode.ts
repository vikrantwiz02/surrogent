import { chmodSync, existsSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';

const sidecar = (cacheDir: string) => join(dirname(resolve(cacheDir)), `.${basename(resolve(cacheDir))}.mode`);

/**
 * A cache left at mode 000 by a crash or a kill: restore the recorded mode, else 0o700.
 * 000 is never a legitimate resting state.
 */
export function repairCache(cacheDir: string): void {
  const dir = resolve(cacheDir);
  if (!existsSync(dir)) return;
  const side = sidecar(dir);
  if (existsSync(side)) {
    // Sidecar: "<pid> <mode in octal>". A live pid means another run holds the guard.
    const parts = readFileSync(side, 'utf8').trim().split(/\s+/);
    const pid = parts.length > 1 ? Number.parseInt(parts[0], 10) : NaN;
    const m = Number.parseInt(parts[parts.length - 1], 8);
    if (Number.isInteger(pid) && alive(pid)) throw new Error(`cache ${dir} is in use by run ${pid}; wait for it to finish`);
    chmodSync(dir, Number.isInteger(m) && (m & 0o700) === 0o700 ? m : 0o700);
    rmSync(side, { force: true });
  } else if ((statSync(dir).mode & 0o777) === 0) {
    chmodSync(dir, 0o700);
  }
}

function alive(pid: number): boolean {
  try { process.kill(pid, 0); return true; } catch (e) { return (e as NodeJS.ErrnoException).code === 'EPERM'; }
}

type Reraise = (sig: NodeJS.Signals) => void;
const SIGNALS: NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];

/**
 * Makes the cache unreadable (mode 000) until release(). The original mode goes into a
 * sidecar file first, so a crash never makes 000 look like the original mode. On SIGINT,
 * SIGTERM or SIGHUP the mode is restored and the signal is raised again.
 */
export function guardCache(cacheDir: string, reraise: Reraise = (s) => process.kill(process.pid, s)): { release: () => void } {
  const dir = resolve(cacheDir);
  repairCache(dir);
  const oldMode = statSync(dir).mode & 0o7777;
  writeFileSync(sidecar(dir), `${process.pid} ${oldMode.toString(8)}\n`);
  let released = false;
  const handlers = new Map<NodeJS.Signals, () => void>();
  const release = () => {
    if (released) return;
    released = true;
    for (const [s, h] of handlers) process.removeListener(s, h);
    chmodSync(dir, oldMode);
    rmSync(sidecar(dir), { force: true });
  };
  for (const s of SIGNALS) {
    const h = () => { release(); reraise(s); };
    handlers.set(s, h);
    process.on(s, h);
  }
  chmodSync(dir, 0o000);
  return { release };
}
