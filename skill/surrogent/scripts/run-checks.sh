#!/usr/bin/env bash
# Usage: run-checks.sh <dir> <command...>
# Runs the command in <dir> and prints one line of JSON:
#   {"ok":true|false,"exitCode":n,"logTail":"last 80 lines of stdout and stderr",
#    "changedTracked":["tracked files the command modified", ...]}
# changedTracked is empty when <dir> is not a git work tree.
#
# Checks must stay local. Before running anything, every argument that is a file
# (such as checks.sh) is scanned, skipping comment lines. If a line would act
# outward (publish, deploy, release, upload, push, docker push, coverage upload,
# gh, curl or wget writes, npm/pnpm publish, twine, cargo publish), nothing runs:
# the JSON has ok false, exitCode 126 and a "refused" message.
#
# Exits 0 when the command passed, 1 when it failed or was refused, 2 on bad usage.
set -uo pipefail

if [ $# -lt 2 ] || [ ! -d "$1" ]; then
  echo "usage: run-checks.sh <dir> <command...>" >&2
  exit 2
fi
dir=$1; shift

log=$(mktemp)
trap 'rm -f "$log" "$log.tail"' EXIT
trap 'exit 130' INT TERM

# emit <exit code> <changed files, one per line>: prints the JSON line from $log.
emit() {
  tail -n 80 "$log" > "$log.tail" 2>/dev/null; mv "$log.tail" "$log"
  if command -v node >/dev/null 2>&1; then
    node -e '
      const fs = require("fs");
      const code = Number(process.argv[1]);
      const tail = fs.readFileSync(process.argv[2], "utf8");
      const changed = process.argv[3].split("\n").filter(Boolean);
      process.stdout.write(JSON.stringify({ ok: code === 0, exitCode: code, logTail: tail, changedTracked: changed }) + "\n");
    ' "$1" "$log" "$2"
  elif command -v jq >/dev/null 2>&1; then
    jq -cRs --argjson c "$1" --arg ch "$2" \
      '{ok: ($c == 0), exitCode: $c, logTail: ., changedTracked: ($ch | split("\n") | map(select(length > 0)))}' < "$log"
  else
    echo "run-checks.sh: needs node or jq to write JSON" >&2
    exit 2
  fi
}

# outward <line>: prints why the line would act outward, or nothing.
outward() {
  local l w='(^|[^[:alnum:]_])' e='([^[:alnum:]_]|$)'
  l=$(printf '%s' "$1" | sed -E 's/--release([^[:alnum:]_-]|$)/\1/g')
  if printf '%s' "$l" | grep -Eiq "${w}(publish|deploy|release|upload|push)${e}"; then
    echo "publish, deploy, release, upload or push"
  elif printf '%s' "$l" | grep -Eiq "${w}(twine|codecov|coveralls)${e}"; then
    echo "package or coverage upload"
  elif printf '%s' "$l" | grep -Eiq "${w}gh${e}"; then
    echo "gh"
  elif printf '%s' "$l" | grep -Eiq "${w}(curl|wget)${e}" \
    && printf '%s' "$l" | grep -Eiq -- "(-X|--request|--data|--form|--upload-file|--json|--post-data|--post-file|--method)|(^|[[:space:]])-(d|F|T)([[:space:]]|$)"; then
    echo "curl or wget write"
  fi
}

# Scan every file argument (absolute, or relative to <dir>).
for arg in "$@"; do
  f=""
  if [ -f "$arg" ]; then f=$arg; elif [ -f "$dir/$arg" ]; then f="$dir/$arg"; fi
  [ -n "$f" ] || continue
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    trimmed=${line#"${line%%[![:space:]]*}"}
    case "$trimmed" in ''|'#'*) continue ;; esac
    why=$(outward "$trimmed")
    if [ -n "$why" ]; then
      msg="run-checks.sh: refused: $arg line $n acts outward ($why): $trimmed"
      echo "$msg" >&2
      printf '%s\nChecks may only build, lint, type-check and test locally. Remove that line.\n' "$msg" > "$log"
      emit 126 ""
      exit 1
    fi
  done < "$f"
done

is_git=0
git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 && is_git=1
tracked() { git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null; }
before=""
[ "$is_git" -eq 1 ] && before=$(tracked)

(cd "$dir" && "$@") >"$log" 2>&1 </dev/null
code=$?

changed=""
if [ "$is_git" -eq 1 ]; then
  after=$(tracked)
  if [ "$after" != "$before" ]; then
    # Paths whose status line is new or different after the command.
    changed=$(comm -13 <(printf '%s\n' "$before" | LC_ALL=C sort) <(printf '%s\n' "$after" | LC_ALL=C sort) \
      | sed -E 's/^.. //; s/^.* -> //' | sed '/^$/d')
  fi
fi

emit "$code" "$changed"
[ "$code" -eq 0 ] && exit 0
exit 1
