#!/usr/bin/env bash
# Usage: record-round.sh <run-dir> <round>
# Appends rounds/<round>/round-score.json to history.json as {"round": n, ...score}
# (replacing an earlier entry for the same round), runs `surrogent-brain next`,
# saves the decision to rounds/<round>/next.json and to the history entry, and
# prints it. Exit codes follow `next`: 0 finish, 1 continue or stop, 2 error.
# Brain: $SURROGENT_BRAIN, else ~/.surrogent/bin/surrogent-brain.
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

set +e
"$brain" next --history "$history" > "$run/rounds/$n/next.json"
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
