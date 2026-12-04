#!/usr/bin/env bash
# Usage: record-round.sh <run-dir> <round>
# Appends rounds/<round>/round-score.json to history.json as {"round": n, ...score}
# (replacing an earlier entry for the same round), runs `surrogent-brain next`,
# saves the decision to rounds/<round>/next.json and to the history entry, and
# prints it. Exit codes follow `next`: 0 finish, 1 continue or stop, 2 error.
# Brain: $SURROGENT_BRAIN, else ~/.surrogent/bin/surrogent-brain.
#
# Needs-owner markers: run-checks.sh writes one (outside its sandbox) when checks changed
# the git hooks or git dirs, or when checks.sh is the no-checks script. If any of these
# exists, `next` stops the run with needs-owner whatever the grader wrote:
#   <run-dir>/needs-owner
#   <state>/needs-owner-<key> for the worktree <run-dir>/worktree, keyed by its real
#   path and by its git toplevel (see run-checks.sh); <state> is $SURROGENT_STATE_DIR,
#   default ~/.surrogent/state.
# Only the owner deletes a marker.
set -euo pipefail

if [ $# -ne 2 ] || [ ! -d "$1" ]; then
  echo "usage: record-round.sh <run-dir> <round>" >&2
  exit 2
fi
case "$2" in ''|*[!0-9]*) echo "record-round.sh: round must be a number: $2" >&2; exit 2 ;; esac
run=$1; n=$2
brain=${SURROGENT_BRAIN:-$HOME/.surrogent/bin/surrogent-brain}
score="$run/rounds/$n/round-score.json"
history="$run/history.json"
[ -f "$score" ] || { echo "record-round.sh: missing $score" >&2; exit 2; }

node -e '
  const fs = require("fs");
  const [history, score, n] = process.argv.slice(1);
  const h = fs.existsSync(history) ? JSON.parse(fs.readFileSync(history, "utf8")) : [];
  if (!Array.isArray(h)) throw new Error(history + " is not an array");
  const entry = { round: Number(n), ...JSON.parse(fs.readFileSync(score, "utf8")) };
  const kept = h.filter(e => e.round !== entry.round);
  kept.push(entry);
  kept.sort((a, b) => a.round - b.round);
  fs.writeFileSync(history, JSON.stringify(kept, null, 2) + "\n");
' "$history" "$score" "$n" || exit 2

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
markers=("$run/needs-owner")
state=${SURROGENT_STATE_DIR:-$HOME/.surrogent/state}
key() { printf '%s' "$1" | tr -c 'A-Za-z0-9._' '-'; }
if [ -d "$run/worktree" ]; then
  wt=$(cd "$run/worktree" && pwd -P)
  markers+=("$state/needs-owner-$(key "$wt")")
  top=$("$here/safe-git.sh" -C "$wt" rev-parse --show-toplevel 2>/dev/null) && [ -d "$top" ] \
    && markers+=("$state/needs-owner-$(key "$(cd "$top" && pwd -P)")")
fi
args=()
for m in "${markers[@]}"; do
  [ -e "$m" ] && echo "record-round.sh: needs-owner marker present: $m" >&2
  args+=(--needs-owner-marker "$m")
done

set +e
"$brain" next --history "$history" "${args[@]}" > "$run/rounds/$n/next.json"
code=$?
set -e
[ "$code" -le 1 ] || exit 2

node -e '
  const fs = require("fs");
  const [history, next] = process.argv.slice(1);
  const h = JSON.parse(fs.readFileSync(history, "utf8"));
  h[h.length - 1].decision = JSON.parse(fs.readFileSync(next, "utf8"));
  fs.writeFileSync(history, JSON.stringify(h, null, 2) + "\n");
' "$history" "$run/rounds/$n/next.json" || exit 2
cat "$run/rounds/$n/next.json"
exit "$code"
