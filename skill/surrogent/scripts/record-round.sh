#!/usr/bin/env bash
# Usage: record-round.sh <run-dir> <round>
# Appends rounds/<round>/round-score.json to history.json as {"round": n, ...score}
# (replacing an earlier entry for the same round), runs `surrogent-brain next`,
# saves the decision to rounds/<round>/next.json and to the history entry, saves the run's
# step in state.json (run-state.sh: step round-<round>-graded, round, status running, and head,
# the worktree's HEAD, when <run-dir>/worktree exists), and prints the decision.
# Exit codes follow `next`: 0 finish, 1 continue or stop, 2 error.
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
#
# Commit identity: <run-dir>/identity.json must exist (the output of `surrogent-brain identity`,
# null for none). When it holds an identity, every commit the run made in <run-dir>/worktree
# must have that author email and committer email. The run's commits are every commit
# reachable from HEAD and not from base.txt or from a SHA in <run-dir>/upstream-shas.txt
# (required with an identity): the remote-tracking refs' SHAs recorded at the run's start
# (SKILL.md step 5), plus those safe-git.sh records after each fetch or pull it runs during
# the run. Only fixed SHAs count, never live refs, so moving a ref (update-ref, a branch reset)
# hides nothing. Upstream commits a merge or a rebase brings in from what was fetched that way
# are not flagged; every commit the run made is, merge commits and side branches included. If one does not, the
# round fails a gate whatever the grader wrote: round-score.json and the history entry get
# gatesPassed false, a score of at most 6 and a failed item {"id": "commit-identity", "text",
# "reason"} naming each wrong commit (the brain's own score is kept in that item, so
# recording the round again after the commits are fixed restores it).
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
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

# --- commit identity ---
idfile="$run/identity.json"
[ -f "$idfile" ] || { echo "record-round.sh: missing $idfile (write the output of surrogent-brain identity there; null for none)" >&2; exit 2; }
want=$(node -e '
  const j = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  if (j === null) process.exit(0);
  if (typeof j !== "object" || typeof j.email !== "string" || !j.email.trim()) throw new Error("want {name, email} or null");
  process.stdout.write(j.email.trim());
' "$idfile") || { echo "record-round.sh: invalid $idfile" >&2; exit 2; }
commits=
if [ -n "$want" ]; then
  [ -d "$run/worktree" ] && [ -f "$run/base.txt" ] \
    || { echo "record-round.sh: identity set but no $run/worktree and $run/base.txt to check commits in" >&2; exit 2; }
  [ -f "$run/upstream-shas.txt" ] \
    || { echo "record-round.sh: identity set but no $run/upstream-shas.txt (SKILL.md step 5)" >&2; exit 2; }
  # base.txt and every recorded SHA that names a commit here (others are skipped: a SHA can
  # only leave out commits it reaches, so dropping one never hides anything).
  upstream=()
  while IFS= read -r sha; do
    case "$sha" in ''|*[!0-9a-f]*) ;; *) upstream+=("$sha") ;; esac
  done < <( { tr -d '[:space:]' < "$run/base.txt"; echo; grep -E '^[0-9a-f]{40}([0-9a-f]{24})?$' "$run/upstream-shas.txt" || true; } \
    | sed 's/$/^{commit}/' | "$here/safe-git.sh" -C "$run/worktree" cat-file --batch-check='%(objectname)')
  [ "${#upstream[@]}" -gt 0 ] || { echo "record-round.sh: base.txt names no commit in $run/worktree" >&2; exit 2; }
  commits=$("$here/safe-git.sh" -C "$run/worktree" log --format='%h %ae %ce' HEAD --not "${upstream[@]}") \
    || { echo "record-round.sh: cannot list the run's commits in $run/worktree" >&2; exit 2; }
fi
# shellcheck disable=SC2016  # JavaScript, not shell
node -e '
  const fs = require("fs");
  const [score, want, commits] = process.argv.slice(1);
  const s = JSON.parse(fs.readFileSync(score, "utf8"));
  const failed = s.failed ?? [];
  // A commit-identity item from an earlier recording of this round: restore the brain score.
  const prev = failed.find(f => f.id === "commit-identity");
  if (prev && prev.before) { s.score = prev.before.score; s.gatesPassed = prev.before.gatesPassed; }
  s.failed = failed.filter(f => f.id !== "commit-identity");
  const wrong = [];
  for (const line of commits.split("\n").filter(Boolean)) {
    const [sha, ae, ce] = line.split(" ");
    const bad = [ae !== want && `author ${ae}`, ce !== want && `committer ${ce}`].filter(Boolean);
    if (bad.length) wrong.push(`${sha} (${bad.join(", ")})`);
  }
  if (wrong.length) {
    s.failed.push({ id: "commit-identity", pass: false,
      text: `Every commit the run made has author and committer email ${want}.`,
      reason: `commits not made as ${want}: ${wrong.join("; ")}; rewrite them through safe-git.sh, which sets the identity (commit --amend --no-edit for the last one, merge commits included, or reset --soft to base.txt and commit again)`,
      before: { score: s.score, gatesPassed: s.gatesPassed } });
    s.gatesPassed = false;
    s.score = Math.min(s.score, 6);
  }
  fs.writeFileSync(score, JSON.stringify(s, null, 2) + "\n");
' "$score" "$want" "$commits" || exit 2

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

# The round is recorded: save the step, and the worktree commit a resume goes back to.
head=
if [ -d "$run/worktree" ]; then head=$("$here/safe-git.sh" -C "$run/worktree" rev-parse -q --verify HEAD 2>/dev/null) || head=; fi
"$here/run-state.sh" set "$run" "step=round-$n-graded" "round=$n" status=running ${head:+"head=$head"} || exit 2
cat "$run/rounds/$n/next.json"
exit "$code"
