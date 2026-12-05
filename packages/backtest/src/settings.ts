import { readFileSync, realpathSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const file = join(dirname(fileURLToPath(import.meta.url)), '../settings/backtest-settings.json');

// Claude Code writes absolute paths in permission rules with a leading "//".
export function fillSettings(cacheDir: string): object {
  const abs = realpathSync(resolve(cacheDir)).replace(/^\/+/, '');
  return JSON.parse(readFileSync(file, 'utf8').replaceAll('<cacheDir>', abs.replaceAll('\\', '\\\\').replaceAll('"', '\\"')));
}
