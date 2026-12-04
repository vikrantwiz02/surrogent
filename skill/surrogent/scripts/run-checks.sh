#!/usr/bin/env bash
# Usage: run-checks.sh <dir> <command...>
# Runs the command in <dir> and prints one line of JSON:
#   {"ok":true|false,"exitCode":n,"logTail":"last 80 lines of stdout and stderr"}
# Exits 0 when the command passed, 1 when it failed, 2 on bad usage.
set -uo pipefail

if [ $# -lt 2 ] || [ ! -d "$1" ]; then
  echo "usage: run-checks.sh <dir> <command...>" >&2
  exit 2
fi
dir=$1; shift

log=$(mktemp)
trap 'rm -f "$log" "$log.tail"' EXIT
trap 'exit 130' INT TERM

(cd "$dir" && "$@") >"$log" 2>&1 </dev/null
code=$?

tail -n 80 "$log" > "$log.tail" 2>/dev/null; mv "$log.tail" "$log"
if command -v node >/dev/null 2>&1; then
  node -e '
    const fs = require("fs");
    const code = Number(process.argv[1]);
    const tail = fs.readFileSync(process.argv[2], "utf8");
    process.stdout.write(JSON.stringify({ ok: code === 0, exitCode: code, logTail: tail }) + "\n");
  ' "$code" "$log"
elif command -v jq >/dev/null 2>&1; then
  jq -cRs --argjson c "$code" '{ok: ($c == 0), exitCode: $c, logTail: .}' < "$log"
else
  echo "run-checks.sh: needs node or jq to write JSON" >&2
  exit 2
fi
[ "$code" -eq 0 ] && exit 0
exit 1
