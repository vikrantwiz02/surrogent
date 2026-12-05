#!/usr/bin/env bash
# ok and bad always return 0, so "A && ok || bad" is a safe if-then-else here;
# single-quoted bodies are meant to expand in the child shell.
# shellcheck disable=SC2015,SC2016,SC2030,SC2031
# Tests saving and resuming a run: run-state.sh (state.json, the run lock, picking a run,
# the resume point) and the unattended launcher surrogent-run, against a fake claude and a
# fake clock. Never runs the real claude, never touches the real ~/.surrogent or ~/Library:
# HOME is a throwaway folder.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
public=$(cd "$here/.." && pwd -P)
scripts="$public/skill/surrogent/scripts"
rs="$scripts/run-state.sh"
launcher="$scripts/surrogent-run"
real_home=$HOME

tmp=$(mktemp -d)
bgpids=()
cleanup() {
  set +e
  for p in ${bgpids[@]+"${bgpids[@]}"}; do kill "$p" 2>/dev/null; done
  rm -rf "$tmp"
}
trap cleanup EXIT
tmp=$(cd "$tmp" && pwd -P)
case "$tmp" in "$real_home"|"$real_home/.claude"*|"$real_home/.surrogent"*|"$real_home/Library"*)
  echo "refusing: temp dir $tmp overlaps the real home" >&2; exit 2 ;;
esac
pass=0; failn=0
ok() { echo "ok - $1"; pass=$((pass+1)); }
bad() { echo "FAIL - $1"; failn=$((failn+1)); }

# field <json> <expr>: evaluates a JS expression on the parsed JSON (as j). Expressions are
# literals written in this file.
field() { node -e 'const j=JSON.parse(process.argv[1]); process.stdout.write(String(new Function("j", "return (" + process.argv[2] + ")")(j)))' "$1" "$2"; }
iso() { node -e 'process.stdout.write(new Date(process.argv[1]).toISOString())' "$1"; }
epoch() { node -e 'process.stdout.write(String(Date.parse(process.argv[1]) / 1000))' "$1"; }

# Nothing from the tester's environment that the launcher reads.
unset SURROGENT_RUN_DIR SURROGENT_LOCK_PID SURROGENT_UNATTENDED SURROGENT_CHECKS_APPROVED SURROGENT_NOW SURROGENT_LAUNCH_FILE \
  SURROGENT_SLEEP_CMD CLAUDE_CODE_RETRY_WATCHDOG CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS
export HOME="$tmp/home"; mkdir -p "$HOME"
export TMPDIR="$tmp/scratch"; mkdir -p "$TMPDIR"

# ======================= run-state.sh: set and get =======================
r="$tmp/rs1"; mkdir -p "$r"
set +e; out=$("$rs" get "$r" status 2>&1); code=$?; set -e
[ "$code" -eq 1 ] && [ -z "$out" ] && ok "run-state: get with no state.json exits 1 and prints nothing" || bad "get without state (exit $code): $out"

"$rs" set "$r" step=plan round=0 status=running top=/some/repo
j=$(cat "$r/state.json")
[ "$(field "$j" j.step)" = plan ] && [ "$(field "$j" 'typeof j.round')" = number ] && [ "$(field "$j" j.status)" = running ] \
  && [ "$(field "$j" '!isNaN(Date.parse(j.updatedAt))')" = true ] \
  && ok "run-state: set writes step, a numeric round, status and updatedAt" || bad "set: $j"
[ "$("$rs" get "$r" step)" = plan ] && [ "$("$rs" get "$r" top)" = /some/repo ] && ok "run-state: get reads a field" || bad "get field"
set +e; out=$("$rs" get "$r" sessionId 2>&1); code=$?; set -e
[ "$code" -eq 1 ] && [ -z "$out" ] && ok "run-state: get of a missing field exits 1 and prints nothing" || bad "get missing field (exit $code): $out"

"$rs" set "$r" sessionId=abc-123
[ "$("$rs" get "$r" step)" = plan ] && [ "$("$rs" get "$r" sessionId)" = abc-123 ] && ok "run-state: set merges into the existing state" || bad "merge: $(cat "$r/state.json")"
"$rs" set "$r" sessionId=
set +e; "$rs" get "$r" sessionId >/dev/null 2>&1; code=$?; set -e
[ "$code" -eq 1 ] && ok "run-state: an empty value removes the field" || bad "remove field (exit $code): $(cat "$r/state.json")"

created=$(field "$(cat "$r/state.json")" j.createdAt)
[ "$(field "$(cat "$r/state.json")" '!isNaN(Date.parse(j.createdAt))')" = true ] && ok "run-state: the first set records createdAt" || bad "createdAt: $(cat "$r/state.json")"
"$rs" set "$r" step=checklist
[ "$(field "$(cat "$r/state.json")" j.createdAt)" = "$created" ] && ok "run-state: later sets keep createdAt" || bad "createdAt kept: $(cat "$r/state.json")"
"$rs" set "$r" step=plan

# The launch file: the first set of a new run writes the run's real path into an empty
# SURROGENT_LAUNCH_FILE, once; it never creates the file or overwrites a non-empty one.
lf="$tmp/launch-file"; : > "$lf"
r2="$tmp/rs-launch"; mkdir -p "$r2"
SURROGENT_LAUNCH_FILE="$lf" "$rs" set "$r2" status=running step=plan
[ "$(cat "$lf")" = "$(cd "$r2" && pwd -P)" ] && ok "run-state: a new run writes its real path into an empty SURROGENT_LAUNCH_FILE" || bad "launch file: $(cat "$lf")"
r3="$tmp/rs-launch-2"; mkdir -p "$r3"
SURROGENT_LAUNCH_FILE="$lf" "$rs" set "$r3" status=running step=plan
[ "$(cat "$lf")" = "$(cd "$r2" && pwd -P)" ] && ok "run-state: a launch file that already names a run is never overwritten" || bad "overwrite: $(cat "$lf")"
: > "$lf"
SURROGENT_LAUNCH_FILE="$lf" "$rs" set "$r3" step=checklist
[ ! -s "$lf" ] && ok "run-state: only the set that creates state.json writes the launch file" || bad "later set wrote: $(cat "$lf")"
r4="$tmp/rs-launch-3"; mkdir -p "$r4"
SURROGENT_LAUNCH_FILE="$tmp/no-such-launch-file" "$rs" set "$r4" status=running step=plan
[ ! -e "$tmp/no-such-launch-file" ] && ok "run-state: a missing launch file is not created" || bad "launch file created"
set +e; out=$("$rs" set "$r4" createdAt=2020-01-01T00:00:00Z 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "run-state: createdAt cannot be set by hand" || bad "createdAt settable (exit $code): $out"

for badarg in status=sleeping step=coffee round=two nosuchkey=1 head=xyz noequals; do
  before=$(cat "$r/state.json")
  set +e; "$rs" set "$r" "$badarg" >/dev/null 2>&1; code=$?; set -e
  if [ "$code" -eq 2 ] && [ "$(cat "$r/state.json")" = "$before" ]; then ok "run-state: refuses $badarg (exit 2, state unchanged)"
  else bad "refuse $badarg (exit $code): $(cat "$r/state.json")"; fi
done
for s in running waiting-limit needs-owner 'done' failed; do "$rs" set "$r" status="$s"; done
for s in round-12-worker round-3-graded verify final-check summary checklist worktree; do "$rs" set "$r" step="$s"; done
[ "$("$rs" get "$r" status)" = failed ] && [ "$("$rs" get "$r" step)" = worktree ] && ok "run-state: every status and step name is accepted" || bad "statuses/steps"

# Atomic: the file is replaced by a rename (new inode), no temp file is left, and a reader
# running alongside many writes always sees complete JSON.
ino() { node -e 'process.stdout.write(String(require("fs").statSync(process.argv[1]).ino))' "$1"; }
ino1=$(ino "$r/state.json")
"$rs" set "$r" step=plan
ino2=$(ino "$r/state.json")
[ "$ino1" != "$ino2" ] && ok "run-state: set replaces state.json by rename (temp file plus mv)" || bad "same inode $ino1"
( for i in $(seq 1 60); do "$rs" set "$r" round="$i" step="round-$i-worker"; done ) &
writer=$!
torn=0; reads=0
while kill -0 "$writer" 2>/dev/null; do
  node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$r/state.json" 2>/dev/null || torn=$((torn+1))
  reads=$((reads+1))
done
wait "$writer"
leftover=$(find "$r" -name '*.tmp*' | wc -l | tr -d ' ')
[ "$torn" -eq 0 ] && [ "$reads" -gt 0 ] && [ "$leftover" -eq 0 ] && [ "$("$rs" get "$r" round)" = 60 ] \
  && ok "run-state: $reads reads during 60 writes all parsed; no temp file left" || bad "atomic: torn=$torn reads=$reads leftover=$leftover"

echo '{not json' > "$r/state.json"
set +e; "$rs" set "$r" step=plan >/dev/null 2>&1; code=$?; set -e
[ "$code" -eq 2 ] && [ "$(cat "$r/state.json")" = '{not json' ] && ok "run-state: a malformed state.json is refused, not overwritten" || bad "malformed (exit $code)"

# ======================= run-state.sh: the lock =======================
host=$(hostname)
r="$tmp/rs-lock"; mkdir -p "$r"
sleep 300 & live=$!; bgpids+=("$live"); disown "$live" 2>/dev/null || true
"$rs" lock "$r" --pid "$live"
[ -d "$r/.lock" ] && grep -q "pid=$live" "$r/.lock/owner" && grep -q "host=$host" "$r/.lock/owner" && grep -q '^started=[0-9]' "$r/.lock/owner" \
  && ok "lock: mkdir-based .lock holds the pid, the host and a start time" || bad "lock contents: $(cat "$r/.lock/owner" 2>&1)"
"$rs" lock "$r" --pid "$live" && ok "lock: taking it again with the same pid succeeds" || bad "re-lock same pid"
set +e; out=$("$rs" lock "$r" --pid $$ 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && grep -q "run is already being worked on" <<< "$out" && ok "lock: a live lock refuses a second taker with 'run is already being worked on'" \
  || bad "live lock (exit $code): $out"
set +e; "$rs" unlock "$r" --pid $$ >/dev/null 2>&1; set -e
[ -d "$r/.lock" ] && ok "unlock: another pid cannot release the lock" || bad "foreign unlock removed the lock"
"$rs" unlock "$r" --pid "$live"
[ ! -e "$r/.lock" ] && ok "unlock: the owner releases it" || bad "unlock"

# Stale: a dead pid on this host.
( exit 0 ) & dead=$!; wait "$dead" || true
mkdir -p "$r/.lock"; printf 'pid=%s\nhost=%s\nstarted=%s\npstart=x\n' "$dead" "$host" "$(date +%s)" > "$r/.lock/owner"
set +e; out=$("$rs" lock "$r" --pid "$live" 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && grep -q "pid=$live" "$r/.lock/owner" && grep -qi "stale" <<< "$out" && grep -qi "stale" "$r/lock.log" \
  && ok "lock: a dead pid's lock is taken over with a note (stderr and lock.log)" || bad "stale dead pid (exit $code): $out"
"$rs" unlock "$r" --pid "$live"
# Another host: kept while younger than 6 h, taken over when older.
mkdir -p "$r/.lock"; printf 'pid=1\nhost=elsewhere.example\nstarted=%s\npstart=x\n' "$(( $(date +%s) - 3600 ))" > "$r/.lock/owner"
set +e; out=$("$rs" lock "$r" --pid "$live" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && ok "lock: another host's lock younger than 6 h is respected" || bad "other host young (exit $code): $out"
printf 'pid=1\nhost=elsewhere.example\nstarted=%s\npstart=x\n' "$(( $(date +%s) - 7*3600 ))" > "$r/.lock/owner"
set +e; out=$("$rs" lock "$r" --pid "$live" 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && grep -q "pid=$live" "$r/.lock/owner" && ok "lock: another host's lock older than 6 h is taken over" || bad "other host old (exit $code): $out"
"$rs" unlock "$r" --pid "$live"
# A reused pid (alive, but a different process start time) counts as stale.
mkdir -p "$r/.lock"; printf 'pid=%s\nhost=%s\nstarted=%s\npstart=Thu Jan  1 00:00:00 1970\n' "$live" "$host" "$(date +%s)" > "$r/.lock/owner"
set +e; out=$("$rs" lock "$r" --pid $$ 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && grep -q "pid=$$" "$r/.lock/owner" && ok "lock: a live pid with another process start time (reused pid) is stale" || bad "reused pid (exit $code): $out"
"$rs" unlock "$r" --pid $$
# unlock checks the process start time too: the same pid number in a lock from another process
# (a reused pid) cannot release it.
mkdir -p "$r/.lock"; printf 'pid=%s\nhost=%s\nstarted=%s\npstart=Thu Jan  1 00:00:00 1970\n' "$live" "$host" "$(date +%s)" > "$r/.lock/owner"
set +e; "$rs" unlock "$r" --pid "$live" >/dev/null 2>&1; code=$?; set -e
[ "$code" -eq 1 ] && [ -d "$r/.lock" ] && ok "unlock: a lock with the same pid but another process start time is not released" || bad "unlock reused pid (exit $code)"
rm -rf "$r/.lock"
# Takeover race: many processes take over one stale lock at once; exactly one gets it.
( exit 0 ) & dead=$!; wait "$dead" || true
race_ok=1
for round in 1 2 3; do
  mkdir -p "$r/.lock"; printf 'pid=%s\nhost=%s\nstarted=%s\npstart=x\n' "$dead" "$host" "$(date +%s)" > "$r/.lock/owner"
  takers=(); waiters=()
  for i in 1 2 3 4 5 6 7 8; do sleep 300 & p=$!; bgpids+=("$p"); takers+=("$p"); done
  for p in "${takers[@]}"; do ( set +e; "$rs" lock "$r" --pid "$p" >/dev/null 2>&1; echo $? > "$tmp/take-$p" ) & waiters+=($!); done
  for w in "${waiters[@]}"; do wait "$w" || true; done
  wins=0; winner=
  for p in "${takers[@]}"; do [ "$(cat "$tmp/take-$p")" != 0 ] || { wins=$((wins + 1)); winner=$p; }; done
  [ "$wins" -eq 1 ] && grep -qx "pid=$winner" "$r/.lock/owner" || { race_ok=0; echo "round $round: $wins winners; owner $(cat "$r/.lock/owner" 2>&1)"; }
  [ -z "$winner" ] || "$rs" unlock "$r" --pid "$winner" || true
  rm -rf "$r/.lock" "$r"/.lock.*; for p in "${takers[@]}"; do kill "$p" 2>/dev/null || true; rm -f "$tmp/take-$p"; done
done
[ "$race_ok" -eq 1 ] && ok "lock: 8 processes taking over one stale lock at once: exactly one gets it (3 rounds)" || bad "takeover race"
[ -z "$(find "$r" -maxdepth 1 -name '.lock.*')" ] && ok "lock: no private takeover folder is left behind" || bad "takeover leftovers: $(ls -a "$r")"
# While another process is taking over a stale lock (its .lock.takeover is fresh), a taker
# gives up with exit 3, "run is already being worked on", not 2.
mkdir -p "$r/.lock" "$r/.lock.takeover"; printf 'pid=%s\nhost=%s\nstarted=%s\npstart=x\n' "$dead" "$host" "$(date +%s)" > "$r/.lock/owner"
set +e; out=$("$rs" lock "$r" --pid "$live" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && grep -q "run is already being worked on" <<< "$out" && ok "lock: a takeover already in progress gives exit 3 with 'run is already being worked on'" || bad "busy takeover (exit $code): $out"
rm -rf "$r/.lock" "$r/.lock.takeover"

# ======================= run-state.sh: new =======================
nh="$tmp/new-home"; mkdir -p "$nh"
set +e; out=$(HOME="$nh" SURROGENT_RUN_DIR= "$rs" new fix-the-bug); code=$?; set -e
[ "$code" -eq 0 ] && case "$out" in "$nh/.surrogent/runs/"[0-9]*-fix-the-bug) true ;; *) false ;; esac \
  && [ -d "$out/rounds" ] && [ -d "$out/proposals" ] \
  && ok "new: without SURROGENT_RUN_DIR, makes ~/.surrogent/runs/<timestamp>-<slug> with rounds and proposals" || bad "new default (exit $code): $out"
given="$tmp/given-run"
set +e; out=$(HOME="$nh" SURROGENT_RUN_DIR="$given" "$rs" new fix-the-bug); code=$?; set -e
[ "$code" -eq 0 ] && [ "$out" = "$given" ] && [ -d "$given/rounds" ] && [ -d "$given/proposals" ] \
  && ok "new: SURROGENT_RUN_DIR wins over the default and is created" || bad "new given (exit $code): $out"
set +e; out=$(HOME="$nh" SURROGENT_RUN_DIR= "$rs" new 'Bad Slug!' 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "new: a slug outside a-z, 0-9 and - exits 2" || bad "new bad slug (exit $code): $out"
set +e; out=$(cd "$tmp" && HOME="$nh" SURROGENT_RUN_DIR=rel/run "$rs" new ok-slug 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "new: a relative SURROGENT_RUN_DIR exits 2" || bad "new relative (exit $code): $out"

# ======================= run-state.sh: pick =======================
runs="$tmp/pick-runs"; mkdir -p "$runs"
mk() { mkdir -p "$runs/$1"; "$rs" set "$runs/$1" status="$2" top="$3" step=plan; sleep 1; }
mk a-old running /repo/one
mk b-done 'done' /repo/one
mk c-other waiting-limit /repo/two
mk d-new waiting-limit /repo/one
out=$("$rs" pick "$runs" --top /repo/one)
[ "$out" = "$(printf '%s\n%s' "$runs/d-new" "$runs/a-old")" ] && ok "pick: unfinished runs of this repo, newest first; done and other repos left out" || bad "pick: $out"
out=$("$rs" pick "$runs" --top /repo/none)
[ -z "$out" ] && ok "pick: no unfinished run for a repo prints nothing" || bad "pick none: $out"

# ======================= run-state.sh: resume point =======================
g() { git -C "$1" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "${@:2}"; }
top="$tmp/proj"; git init -q "$top"; echo a > "$top/a.txt"; g "$top" add a.txt; g "$top" commit -qm base
mkrun() { # mkrun <dir>: a run folder with a real worktree, base and round 1 committed and recorded
  local run=$1
  mkdir -p "$run/rounds/1" "$run/rounds/2"; echo null > "$run/identity.json"
  g "$top" rev-parse HEAD > "$run/base.txt"
  g "$top" worktree add -q -b "surrogent/$(basename "$run")" "$run/worktree" "$(cat "$run/base.txt")"
  echo "surrogent/$(basename "$run")" > "$run/branch.txt"
  echo r1 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 1"
  echo '{"action":"continue","reason":"first-round"}' > "$run/rounds/1/next.json"
  "$rs" set "$run" status=running top="$top" step=round-1-graded round=1 head="$(g "$run/worktree" rev-parse HEAD)"
}
obranch=$(g "$top" symbolic-ref -q HEAD)
# owner_snap / owner_same: the owner's branch ref, index and checkout, before and after. The
# index is hashed before git status runs (status may refresh it).
owner_snap() { oref=$(g "$top" rev-parse "$obranch"); oidx=$(shasum < "$top/.git/index"); }
owner_same() { [ "$(shasum < "$top/.git/index")" = "$oidx" ] && [ "$(g "$top" rev-parse "$obranch")" = "$oref" ] \
  && [ "$(g "$top" symbolic-ref -q HEAD)" = "$obranch" ] && [ "$(cat "$top/a.txt")" = a ] && [ -z "$(g "$top" status --porcelain)" ]; }
run="$tmp/resume-a"; mkrun "$run"
owner_snap
r1=$(g "$run/worktree" rev-parse HEAD)
echo r2 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 2"
echo half > "$run/worktree/a.txt"; echo junk > "$run/worktree/untracked.txt"; echo partial > "$run/rounds/2/worker-notes.md"
"$rs" set "$run" step=round-2-worker round=2
set +e; out=$("$rs" resume "$run" 2>"$tmp/resume.err"); code=$?; set -e
[ "$code" -eq 0 ] && [ "$out" = "round 2" ] && [ "$(g "$run/worktree" rev-parse HEAD)" = "$r1" ] \
  && [ -z "$(g "$run/worktree" status --porcelain)" ] && [ ! -e "$run/worktree/untracked.txt" ] && [ "$(cat "$run/worktree/a.txt")" = r1 ] \
  && ok "resume: at round-2-worker the worktree is reset to round 1's commit and cleaned; round 2 is redone" \
  || bad "resume mid-round (exit $code): $out; $(cat "$tmp/resume.err"); head $(g "$run/worktree" rev-parse HEAD) vs $r1; $(g "$run/worktree" status --porcelain)"
[ ! -e "$run/rounds/2" ] && ls -d "$run"/rounds/2.discarded-* >/dev/null 2>&1 && [ "$("$rs" get "$run" step)" = round-1-graded ] \
  && ok "resume: the unrecorded round's folder is moved aside and the state points at the last recorded round" \
  || bad "discarded folder/state: $(ls "$run/rounds"); step $("$rs" get "$run" step)"
owner_same && ok "resume: the owner's checkout, branch ref and index are untouched" || bad "owner checkout changed"

# A recorded round is never redone: round-2-graded goes on with round 3 (continue) or the summary (finish).
run="$tmp/resume-b"; mkrun "$run"
echo r2 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 2"; r2=$(g "$run/worktree" rev-parse HEAD)
echo '{"action":"continue","reason":"below-ten"}' > "$run/rounds/2/next.json"
"$rs" set "$run" step=round-2-graded round=2 head="$r2"
out=$("$rs" resume "$run")
[ "$out" = "round 3" ] && [ "$(g "$run/worktree" rev-parse HEAD)" = "$r2" ] && [ -d "$run/rounds/2" ] \
  && ok "resume: at round-2-graded (continue) it goes on with round 3, keeping round 2" || bad "graded continue: $out"
echo '{"action":"finish","reason":"ten"}' > "$run/rounds/2/next.json"
out=$("$rs" resume "$run")
[ "$out" = "summary" ] && [ "$(g "$run/worktree" rev-parse HEAD)" = "$r2" ] && ok "resume: at round-2-graded (finish) it goes on with the summary" || bad "graded finish: $out"
# A round started after the last recorded one (worker interrupted before its step was saved).
echo '{"action":"continue","reason":"below-ten"}' > "$run/rounds/2/next.json"
mkdir -p "$run/rounds/3"; echo r3 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 3 partial"
out=$("$rs" resume "$run" 2>/dev/null)
[ "$out" = "round 3" ] && [ "$(g "$run/worktree" rev-parse HEAD)" = "$r2" ] && [ ! -e "$run/rounds/3" ] \
  && ok "resume: a round started but not saved at all is also thrown away" || bad "unsaved round: $out"
for pair in "plan:checklist" "checklist:worktree" "summary:lessons"; do
  "$rs" set "$run" step="${pair%%:*}"
  out=$("$rs" resume "$run")
  [ "$out" = "${pair#*:}" ] && ok "resume: after ${pair%%:*} comes ${pair#*:}" || bad "after ${pair%%:*}: $out"
done
# The reset never runs outside <run>/worktree: a worktree that is a symlink elsewhere is refused.
run="$tmp/resume-c"; mkdir -p "$run"; ln -s "$top" "$run/worktree"
"$rs" set "$run" step=round-1-worker round=1 head="$(g "$top" rev-parse HEAD)"
echo dirty > "$top/a.txt"
set +e; out=$("$rs" resume "$run" 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [ "$(cat "$top/a.txt")" = dirty ] && ok "resume: refuses to reset a worktree that is not the run's own folder" || bad "symlinked worktree (exit $code): $out"
g "$top" checkout -q -- a.txt
# A worker that points the worktree's .git file at the owner's .git: refused, nothing reset.
run="$tmp/resume-d"; mkrun "$run"
echo r2 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 2"
"$rs" set "$run" step=round-2-worker round=2
printf 'gitdir: %s\n' "$top/.git" > "$run/worktree/.git"
owner_snap
set +e; out=$("$rs" resume "$run" 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && owner_same && [ "$("$rs" get "$run" status)" = needs-owner ] && [ -d "$run/rounds/2" ] \
  && ok "resume: a worktree .git file redirected to the owner's repository is refused (needs-owner); the owner's ref and index are unchanged" \
  || bad "gitfile redirect (exit $code): $out; status $("$rs" get "$run" status 2>&1)"
# A worktree on another branch than branch.txt: refused.
run="$tmp/resume-e"; mkrun "$run"
g "$run/worktree" checkout -q -b elsewhere
echo r2 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 2 elsewhere"; r2e=$(g "$run/worktree" rev-parse HEAD)
"$rs" set "$run" step=round-2-worker round=2
set +e; out=$("$rs" resume "$run" 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [ "$(g "$run/worktree" rev-parse HEAD)" = "$r2e" ] && [ "$("$rs" get "$run" status)" = needs-owner ] \
  && ok "resume: a worktree on another branch than branch.txt is refused (needs-owner), nothing reset" || bad "branch mismatch (exit $code): $out"
# GIT_DIR and friends in the environment do not redirect the reset.
run="$tmp/resume-f"; mkrun "$run"; r1f=$(g "$run/worktree" rev-parse HEAD)
echo r2 > "$run/worktree/a.txt"; g "$run/worktree" commit -qam "round 2"
"$rs" set "$run" step=round-2-worker round=2
owner_snap
set +e; out=$(GIT_DIR="$top/.git" GIT_WORK_TREE="$top" GIT_INDEX_FILE="$top/.git/index" GIT_COMMON_DIR="$top/.git" "$rs" resume "$run" 2>/dev/null); code=$?; set -e
[ "$code" -eq 0 ] && [ "$out" = "round 2" ] && [ "$(g "$run/worktree" rev-parse HEAD)" = "$r1f" ] && owner_same \
  && ok "resume: GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE and GIT_COMMON_DIR in the environment are ignored" || bad "git env (exit $code): $out"

# ======================= surrogent-run: the launcher =======================
stub="$tmp/stub"; mkdir -p "$stub/bin"
cat > "$stub/bin/claude" <<'EOF'
#!/usr/bin/env bash
# Fake claude: records its argv, cwd and the environment the launcher sets, then sources
# the scenario file for this call number (which prints stream-json and exits).
d=$STUB_DIR
n=$(( $(cat "$d/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$d/count"
{ echo "--- call $n"; echo "cwd=$PWD"
  for v in SURROGENT_UNATTENDED SURROGENT_CHECKS_APPROVED CLAUDE_CODE_RETRY_WATCHDOG CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS SURROGENT_LOCK_PID SURROGENT_LAUNCH_FILE; do
    echo "$v=${!v-}"; done
  if [ -n "${SURROGENT_LAUNCH_FILE:-}" ]; then
    echo "launch-dir-mode=$(stat -f %Lp "$(dirname "$SURROGENT_LAUNCH_FILE")")"
    echo "launch-file-before=$(cat "$SURROGENT_LAUNCH_FILE" 2>/dev/null)"; fi
  for a in "$@"; do echo "arg=$a"; done; } >> "$d/argv.log"
# The scenario runs in a subshell so that its exit still lets the stub log the launch file.
st=0; if [ -f "$d/$n.sh" ]; then ( . "$d/$n.sh" ) || st=$?; elif [ -f "$d/default.sh" ]; then ( . "$d/default.sh" ) || st=$?; fi
[ -z "${SURROGENT_LAUNCH_FILE:-}" ] || echo "launch-file-after=$(cat "$SURROGENT_LAUNCH_FILE" 2>/dev/null)" >> "$d/argv.log"
exit "$st"
EOF
chmod +x "$stub/bin/claude"
# Fake sleep: logs the seconds, keeps a copy of waiting.json, and moves the fake clock on.
cat > "$stub/bin/fake-sleep" <<'EOF'
#!/usr/bin/env bash
echo "$1" >> "$STUB_DIR/sleeps.log"
k=$(wc -l < "$STUB_DIR/sleeps.log" | tr -d ' ')
cp "$HOME/.surrogent/waiting.json" "$STUB_DIR/waiting-at-sleep-$k.json" 2>/dev/null || true
for f in "$HOME"/.surrogent/runs/*/state.json; do
  [ -f "$f" ] && cp "$f" "$STUB_DIR/state-at-sleep-$k-$(basename "$(dirname "$f")").json"
done
echo $(( $(cat "$STUB_DIR/clock") + $1 )) > "$STUB_DIR/clock"
if [ -f "$STUB_DIR/sleep-$k.sh" ]; then . "$STUB_DIR/sleep-$k.sh"; fi
EOF
chmod +x "$stub/bin/fake-sleep"

sur="$HOME/.surrogent"
mkdir -p "$sur"; echo '{"permissions":{}}' > "$sur/unattended-settings.json"
proj="$tmp/project"; git init -q "$proj"
proj=$(cd "$proj" && pwd -P)

# scenario: a fresh stub folder, a clock at <epoch> and a time zone.
scenario() {
  rm -rf "$stub/s"; mkdir -p "$stub/s"; export STUB_DIR="$stub/s"
  echo "$1" > "$STUB_DIR/clock"; export SURROGENT_NOW="$STUB_DIR/clock"
  export SURROGENT_SLEEP_CMD="$stub/bin/fake-sleep" TZ="$2"
  rm -rf "$sur/runs" "$sur/waiting.json"
}
# Helpers for scenario files: stream-json events.
cat > "$stub/events.sh" <<'EOF'
ev_init() { printf '{"type":"system","subtype":"init","session_id":"%s","cwd":"%s"}\n' "$1" "$PWD"; }
ev_tool() { node -e 'console.log(JSON.stringify({type:"user",message:{content:[{type:"tool_result",content:process.argv[1]}]}}))' "$1"; }
ev_retry() { printf '{"type":"system","subtype":"api_retry","attempt":1,"max_retries":10,"retry_delay_ms":1000,"error_status":429,"error":"rate_limit","session_id":"%s"}\n' "$1"; }
ev_result() { node -e 'console.log(JSON.stringify({type:"result",subtype:process.argv[3]==="1"?"error_during_execution":"success",is_error:process.argv[3]==="1",result:process.argv[2],session_id:process.argv[1]}))' "$1" "$2" "$3"; }
# new_run <name>: the skill's step 1: makes the run folder, locks it and saves its first state
# (run-state.sh, inheriting claude's environment, writes the run into the launch file).
new_run() { RUN="$HOME/.surrogent/runs/$1"; mkdir -p "$RUN/rounds"
  "$SCRIPTS/run-state.sh" lock "$RUN" --pid "$SURROGENT_LOCK_PID" || exit 9
  "$SCRIPTS/run-state.sh" set "$RUN" status=running step=plan round=0 top="$(git rev-parse --show-toplevel)"; }
set_state() { "$SCRIPTS/run-state.sh" set "$RUN" "$@"; }
EOF
export SCRIPTS="$scripts"
sc() { # sc <n|default> <body>: the scenario file for call n (default: any call without one)
  { echo ". '$stub/events.sh'"; printf '%s\n' "$2"; } > "$STUB_DIR/$1.sh"; }
launch_in() { # launch_in <dir> <args...>: runs the launcher in <dir>; sets code, out
  local d=$1; shift
  set +e; out=$(cd "$d" && PATH="$stub/bin:$PATH" "$launcher" "$@" 2>&1); code=$?; set -e; }
launch() { launch_in "$proj" "$@"; }
calls() { cat "$STUB_DIR/count" 2>/dev/null || echo 0; }
callargs() { awk -v n="$1" '/^--- call /{c=$3} c==n && /^arg=/{sub(/^arg=/,""); print}' "$STUB_DIR/argv.log"; }
callenv() { awk -v n="$1" -v k="$2" '/^--- call /{c=$3} c==n && index($0, k"=")==1{sub(/^[^=]*=/,""); print}' "$STUB_DIR/argv.log"; }
sleeps() { tr '\n' ' ' < "$STUB_DIR/sleeps.log" 2>/dev/null | sed 's/ $//'; }
flags_ok() { local a; a=$(callargs "$1")
  grep -qxF -- "--settings" <<< "$a" && grep -qxF -- "$sur/unattended-settings.json" <<< "$a" && grep -qxF -- "--add-dir" <<< "$a" \
  && grep -qxF -- "$sur/runs" <<< "$a" && grep -qxF -- "--strict-mcp-config" <<< "$a" && grep -qxF -- "stream-json" <<< "$a" \
  && grep -qxF -- "--verbose" <<< "$a" && grep -qxF -- "-p" <<< "$a"; }

# --- session limit: waiting-limit with the right resetAt, sleep, resume with --resume <id>, done ---
scenario "$(epoch 2026-12-05T04:30:00Z)" Asia/Kolkata    # Sat 5 Dec 2026, 10:00 in Kolkata
sc 1 'ev_init sess-1; new_run 20261205-100000-fix-it
ev_result sess-1 "You'"'"'ve hit your session limit · resets 3:45pm (Asia/Kolkata)" 1; exit 1'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-100000-fix-it"; ev_init sess-1; set_state status=done step=summary outcome=finish
ev_result sess-1 "done" 0; exit 0'
launch "fix the failing test"
run="$sur/runs/20261205-100000-fix-it"
w1="$STUB_DIR/waiting-at-sleep-1.json"
[ "$code" -eq 0 ] && [ "$(calls)" = 2 ] && [ "$("$rs" get "$run" status)" = 'done' ] \
  && ok "launcher: a session-limit stop ends done after one resume" || bad "session limit (exit $code, calls $(calls)): $out"
[ "$(sleeps)" = "$(( 5*3600 + 45*60 + 120 ))" ] && ok "launcher: it sleeps until the reset plus 2 minutes (20820 s)" || bad "sleeps: $(sleeps)"
[ -f "$w1" ] && [ "$(field "$(cat "$w1")" 'j.length')" = 1 ] && [ "$(field "$(cat "$w1")" 'j[0].run')" = "$run" ] \
  && [ "$(field "$(cat "$w1")" 'j[0].resetAt')" = "2026-12-05T10:15:00.000Z" ] && [ "$(field "$(cat "$w1")" 'j[0].sessionId')" = sess-1 ] \
  && ok "launcher: while it sleeps, waiting.json holds the run, its session and resetAt 15:45 Kolkata" || bad "waiting.json during sleep: $(cat "$w1" 2>&1)"
st="$STUB_DIR/state-at-sleep-1-20261205-100000-fix-it.json"
[ -f "$st" ] && [ "$(field "$(cat "$st")" j.status)" = waiting-limit ] && [ "$(field "$(cat "$st")" j.resetAt)" = "2026-12-05T10:15:00.000Z" ] \
  && ok "launcher: state.json said waiting-limit with resetAt during the wait" || bad "state at limit: $(cat "$st" 2>&1)"
a2=$(callargs 2)
grep -qxF -- "--resume" <<< "$a2" && [ "$(grep -A1 -xF -- "--resume" <<< "$a2" | tail -1)" = sess-1 ] \
  && grep -qxF "Continue the surrogent run $run from its saved state." <<< "$a2" \
  && ok "launcher: the resume is claude -p --resume <session> \"Continue the surrogent run <run> from its saved state.\"" || bad "resume args: $a2"
flags_ok 1 && flags_ok 2 && ok "launcher: both calls carry the unattended flags (settings, add-dir, strict MCP, stream-json, verbose)" || bad "flags: $(callargs 1) / $a2"
grep -qF "fix the failing test" <<< "$(callargs 1)" && ! grep -qxF -- "--resume" <<< "$(callargs 1)" \
  && ok "launcher: the first call passes the task and starts a new session" || bad "task in prompt: $(callargs 1)"
[ "$(callenv 1 SURROGENT_UNATTENDED)" = 1 ] && [ "$(callenv 2 SURROGENT_UNATTENDED)" = 1 ] && [ "$(callenv 1 SURROGENT_CHECKS_APPROVED)" = 1 ] \
  && [ "$(callenv 1 CLAUDE_CODE_RETRY_WATCHDOG)" = 1 ] && [ "$(callenv 1 CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS)" = 21600000 ] \
  && ok "launcher: SURROGENT_UNATTENDED, SURROGENT_CHECKS_APPROVED and the retry watchdog with a 6 h cap are set" || bad "env: $(cat "$STUB_DIR/argv.log")"
[ "$(awk '/^cwd=/{print; exit}' "$STUB_DIR/argv.log")" = "cwd=$proj" ] && ok "launcher: claude runs in the repository" || bad "cwd: $(grep cwd= "$STUB_DIR/argv.log")"
lf1=$(callenv 1 SURROGENT_LAUNCH_FILE)
[ -n "$lf1" ] && [ "$(callenv 1 launch-dir-mode)" = 700 ] && [ -z "$(callenv 1 launch-file-before)" ] && [ -z "$(callenv 2 SURROGENT_LAUNCH_FILE)" ] \
  && ok "launcher: a new run's first call gets an empty SURROGENT_LAUNCH_FILE in a mode-700 folder; the resume does not" || bad "launch file env: $(cat "$STUB_DIR/argv.log")"
[ "$(callenv 1 launch-file-after)" = "$run" ] && ok "launcher: run-state.sh, run from inside claude, inherited the variable and wrote the run into the launch file" || bad "launch file after: $(callenv 1 launch-file-after)"
[ ! -e "$lf1" ] && [ ! -e "$(dirname "$lf1")" ] && ok "launcher: the launch file and its folder are removed when the launcher ends" || bad "launch file left: $lf1"
[ "$("$rs" get "$run" sessionId)" = sess-1 ] && ok "launcher: the session id is saved in state.json" || bad "sessionId: $(cat "$run/state.json")"
[ "$(field "$(cat "$sur/waiting.json")" 'j.length')" = 0 ] && [ ! -e "$run/.lock" ] \
  && ok "launcher: when done, the run leaves waiting.json and its lock is released" || bad "after done: $(cat "$sur/waiting.json"); lock $(ls -a "$run")"
grep -q "done" <<< "$out" && ok "launcher: it prints the outcome" || bad "outcome: $out"
[ -z "$(find "$TMPDIR" -maxdepth 1 -name 'surrogent-run.*' 2>/dev/null)" ] && ok "launcher: its temp folder is removed when it exits" \
  || bad "launcher temp left: $(find "$TMPDIR" -maxdepth 1 -name 'surrogent-run.*')"

# --- weekly limit with a weekday: the next such weekday at that time, in the local time zone ---
scenario "$(epoch 2026-12-05T15:00:00Z)" America/New_York  # Sat 5 Dec 2026, 10:00 in New York
sc 1 'ev_init sess-w; new_run 20261205-weekly
ev_result sess-w "You'"'"'ve hit your weekly limit · resets Mon 12:00am" 1; exit 1'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-weekly"; set_state status=done step=summary; ev_result sess-w ok 0'
launch "weekly task"
w1="$STUB_DIR/waiting-at-sleep-1.json"
[ "$code" -eq 0 ] && [ "$(field "$(cat "$w1")" 'j[0].resetAt')" = "2026-12-07T05:00:00.000Z" ] \
  && [ "$(sleeps)" = "$(( $(epoch 2026-12-07T05:00:00Z) + 120 - $(epoch 2026-12-05T15:00:00Z) ))" ] \
  && ok "launcher: 'resets Mon 12:00am' on a Saturday is Monday 00:00 New York time (05:00Z), slept until then plus 2 minutes" \
  || bad "weekly (exit $code): $(cat "$w1" 2>&1); sleeps $(sleeps); $out"

# The reset-time parser on its own (the launcher's --parse-reset, for tests).
pr() { (export SURROGENT_NOW="$1" TZ="$2"; "$launcher" --parse-reset "$3" 2>/dev/null | awk '{print $2}'); }
sat_kol=$(epoch 2026-12-05T04:30:00Z)
for c in \
  "$sat_kol|Asia/Kolkata|You've hit your session limit · resets 4pm|2026-12-05T10:30:00.000Z|no minutes" \
  "$sat_kol|Asia/Kolkata|You've hit your session limit · resets 8:15am|2026-12-06T02:45:00.000Z|over an hour past today: tomorrow" \
  "$(epoch 2026-12-05T10:16:00Z)|Asia/Kolkata|You've hit your session limit · resets 3:45pm|2026-12-05T10:16:00.000Z|3:45pm read at 3:46pm: now, not tomorrow" \
  "$sat_kol|Asia/Kolkata|You've hit your weekly limit · resets Dec 5, 9:30am|2026-12-05T04:30:00.000Z|a month and day just past (30 minutes): now" \
  "$sat_kol|Asia/Kolkata|You've hit your session limit · resets in 2h 5m|2026-12-05T06:35:00.000Z|relative: in 2h 5m" \
  "$sat_kol|Asia/Kolkata|You've hit your fast limit · resets in 45m|2026-12-05T05:15:00.000Z|relative: in 45m" \
  "$sat_kol|Asia/Kolkata|You’ve hit your Opus limit · resets 11:30pm · progress saved|2026-12-05T18:00:00.000Z|curly apostrophe, a suffix after the time" \
  "$sat_kol|Asia/Kolkata|You've hit your Sonnet limit · resets 3:45pm (America/New_York)|2026-12-05T20:45:00.000Z|a parseable time zone is used" \
  "$sat_kol|Asia/Kolkata|You've hit your session limit · resets 3:45pm (Mars/Olympus)|2026-12-05T10:15:00.000Z|an unparseable time zone is ignored" \
  "$sat_kol|Asia/Kolkata|You've hit your weekly limit · resets Sat 8am|2026-12-12T02:30:00.000Z|today's weekday over an hour past: next week" \
  "$sat_kol|Asia/Kolkata|You've hit your weekly limit · resets Saturday 11am|2026-12-05T05:30:00.000Z|today's weekday still ahead: today" \
  "$sat_kol|Asia/Kolkata|You've hit your 5-hour limit · resets Dec 8, 12am (Asia/Kolkata)|2026-12-07T18:30:00.000Z|month and day (this build's form beyond 24 h)" \
  "$sat_kol|Asia/Kolkata|You've hit your weekly limit · resets Dec 10, 2026, 9:30am|2026-12-10T04:00:00.000Z|month, day and year" \
  "$(epoch 2026-03-07T15:00:00Z)|America/New_York|You've hit your weekly limit · resets Mon 12:00am|2026-03-09T04:00:00.000Z|across the start of daylight saving time" \
  ; do
  IFS='|' read -r now tz text want what <<< "$c"
  got=$(pr "$now" "$tz" "$text")
  [ "$got" = "$want" ] && ok "parse-reset: $what" || bad "parse-reset $what: '$text' -> '$got', want $want"
done
for text in "You've hit your session limit" "You've hit your session limit · resets soon" "You've hit your monthly spend limit." \
  "You've hit your weekly limit · resets Dec 8, 2031, 12am" "You've hit your weekly limit · resets Jan 2, 9:30am" \
  "You've hit your weekly limit · resets Jan 2, 2027, 9:30am" "You've hit your weekly limit · resets Dec 4, 2026, 9am"; do
  set +e; (export SURROGENT_NOW="$sat_kol" TZ=Asia/Kolkata; "$launcher" --parse-reset "$text" >/dev/null 2>&1); code=$?; set -e
  [ "$code" -eq 1 ] && ok "parse-reset: no reset time in '$text' (exit 1)" || bad "parse-reset unreadable '$text' (exit $code)"
done

# --- unreadable limit message: 30-minute retries ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-u; new_run 20261205-unread; ev_result sess-u "You'"'"'ve hit your session limit" 1; exit 1'
sc 2 'ev_init sess-u; ev_result sess-u "You'"'"'ve hit your session limit · resets soon" 1; exit 1'
sc 3 'RUN="$HOME/.surrogent/runs/20261205-unread"; set_state status=done step=summary; ev_result sess-u ok 0'
launch "unreadable"
run="$sur/runs/20261205-unread"
[ "$code" -eq 0 ] && [ "$(calls)" = 3 ] && [ "$(sleeps)" = "1800 1800" ] && [ "$("$rs" get "$run" status)" = 'done' ] \
  && grep -qxF -- "sess-u" <<< "$(callargs 3)" \
  && ok "launcher: an unreadable reset time retries every 30 minutes, resuming the session" || bad "unreadable (exit $code, calls $(calls), sleeps $(sleeps)): $out"
[ "$(field "$(cat "$STUB_DIR/waiting-at-sleep-1.json")" 'j[0].resetAt')" = null ] \
  && [ "$(field "$(cat "$STUB_DIR/state-at-sleep-1-20261205-unread.json")" j.status)" = waiting-limit ] \
  && ok "launcher: with no reset time the run still waits as waiting-limit, resetAt null" || bad "unreadable waiting: $(cat "$STUB_DIR/waiting-at-sleep-1.json")"

# --- a rate_limit api_retry event and a non-zero exit, without the limit text ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-r; new_run 20261205-retry; ev_retry sess-r; ev_retry sess-r; ev_result sess-r "API Error: Request rejected (429)" 1; exit 1'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-retry"; set_state status=done step=summary; ev_result sess-r ok 0'
launch "rate limited"
[ "$code" -eq 0 ] && [ "$(sleeps)" = 1800 ] && ok "launcher: rate_limit api_retry events before a failed end count as a usage-limit stop" || bad "api_retry (exit $code, sleeps $(sleeps)): $out"

# --- generic failure: 3 resumes with backoff, then failed ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-g; new_run 20261205-generic; ev_result sess-g "API Error: 500 Internal server error" 1; exit 1'
for n in 2 3 4; do sc "$n" 'ev_init sess-g; echo "boom" >&2; exit 1'; done
launch "generic"
run="$sur/runs/20261205-generic"
[ "$code" -eq 1 ] && [ "$(calls)" = 4 ] && [ "$(sleeps)" = "60 120 240" ] && [ "$("$rs" get "$run" status)" = failed ] \
  && grep -qxF -- "--resume" <<< "$(callargs 4)" \
  && ok "launcher: a generic failure is resumed 3 times with backoff (60, 120, 240 s), then the run is failed" || bad "generic (exit $code, calls $(calls), sleeps $(sleeps)): $out; $(cat "$run/state.json")"
[ ! -e "$run/.lock" ] && ok "launcher: the lock is released after failing" || bad "lock left after failure"

# --- two launchers on one run; a stale lock is taken over ---
scenario "$sat_kol" Asia/Kolkata
run="$sur/runs/20261205-busy"; mkdir -p "$run"
"$rs" set "$run" status=running step=round-1-graded round=1 top="$proj" sessionId=sess-b
"$rs" lock "$run" --pid "$live"
launch --resume 20261205-busy
[ "$code" -eq 4 ] && grep -q "run is already being worked on" <<< "$out" && [ "$(calls)" = 0 ] \
  && ok "launcher: a second launcher on a run that is being worked on exits, saying so, without starting claude" || bad "busy (exit $code, calls $(calls)): $out"
"$rs" unlock "$run" --pid "$live"
( exit 0 ) & dead=$!; wait "$dead" || true
mkdir -p "$run/.lock"; printf 'pid=%s\nhost=%s\nstarted=%s\npstart=x\n' "$dead" "$host" "$(date +%s)" > "$run/.lock/owner"
sc 1 'RUN="$HOME/.surrogent/runs/20261205-busy"; set_state status=done step=summary; ev_result sess-b ok 0'
launch --resume "$run"
[ "$code" -eq 0 ] && [ "$(calls)" = 1 ] && grep -qi "stale" <<< "$out" && grep -qxF -- "sess-b" <<< "$(callargs 1)" \
  && [ "$(callenv 1 SURROGENT_LOCK_PID)" != "" ] && [ ! -e "$run/.lock" ] \
  && ok "launcher: a stale lock (dead pid) is taken over with a note, and the run resumes its session" || bad "stale takeover (exit $code, calls $(calls)): $out"

# --- simulated reboot: killed while sleeping, the run stays in waiting.json; --resume-all ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-a; new_run 20261205-reboot-a; ev_result sess-a "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
echo 'kill -9 "$PPID"' > "$STUB_DIR/sleep-1.sh"      # the machine goes down during the wait
launch "reboot a"
runa="$sur/runs/20261205-reboot-a"
[ "$code" -ne 0 ] && [ "$("$rs" get "$runa" status)" = waiting-limit ] && [ "$(field "$(cat "$sur/waiting.json")" 'j.map(e=>e.run).join()')" = "$runa" ] \
  && ok "reboot: a launcher killed while sleeping leaves the run waiting-limit and in waiting.json" || bad "killed launcher (exit $code): $out; $(cat "$sur/waiting.json" 2>&1)"
# A second waiting run, due only later.
runb="$sur/runs/20261205-reboot-b"; mkdir -p "$runb"
"$rs" set "$runb" status=waiting-limit step=round-1-graded round=1 top="$proj" sessionId=sess-bb resetAt=2026-12-05T06:30:00.000Z
node -e 'const fs=require("fs");const [f,run]=process.argv.slice(1);const w=JSON.parse(fs.readFileSync(f,"utf8"));
  w.push({run,sessionId:"sess-bb",resetAt:"2026-12-05T06:30:00.000Z",resumeAt:Date.parse("2026-12-05T06:32:00Z")/1000});fs.writeFileSync(f,JSON.stringify(w))' "$sur/waiting.json" "$runb"
rm -f "$STUB_DIR/count" "$STUB_DIR/argv.log" "$STUB_DIR/sleeps.log" "$STUB_DIR"/sleep-*.sh "$STUB_DIR"/*-at-sleep-*.json "$STUB_DIR"/[0-9]*.sh
epoch 2026-12-05T05:45:00Z > "$STUB_DIR/clock"          # 11:15 Kolkata, after a's reset (11:00) plus 2 minutes
sc 1 'RUN="$HOME/.surrogent/runs/20261205-reboot-a"; set_state status=done step=summary; ev_result sess-a ok 0'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-reboot-b"; set_state status=done step=summary; ev_result sess-bb ok 0'
launch --resume-all
[ "$code" -eq 0 ] && [ "$(calls)" = 2 ] && grep -qxF -- "sess-a" <<< "$(callargs 1)" && grep -qxF -- "sess-bb" <<< "$(callargs 2)" \
  && ok "resume-all: the due run is resumed first (its stale lock taken over), the other one after" || bad "resume-all (exit $code, calls $(calls)): $out"
[ "$(sleeps)" = "$(( $(epoch 2026-12-05T06:32:00Z) - $(epoch 2026-12-05T05:45:00Z) ))" ] \
  && [ "$(field "$(cat "$STUB_DIR/waiting-at-sleep-1.json")" 'j.map(e=>e.run).join()')" = "$runb" ] \
  && ok "resume-all: the run not yet due is skipped until its reset plus 2 minutes" || bad "resume-all sleep: $(sleeps); $(cat "$STUB_DIR/waiting-at-sleep-1.json" 2>&1)"
[ "$(field "$(cat "$sur/waiting.json")" 'j.length')" = 0 ] && [ "$("$rs" get "$runa" status)" = 'done' ] && [ "$("$rs" get "$runb" status)" = 'done' ] \
  && ok "resume-all: both runs end done and waiting.json is empty" || bad "resume-all end: $(cat "$sur/waiting.json")"
launch --resume-all
[ "$code" -eq 0 ] && [ "$(calls)" = 2 ] && ok "resume-all: with nothing waiting it exits at once" || bad "resume-all empty (exit $code): $out"

# --- the run folder must be one of this repository's runs in ~/.surrogent/runs ---
# A folder that looks like a run (it has a state.json for this repository) but lies elsewhere.
outside="$tmp/outside-run"; mkdir -p "$outside"; "$rs" set "$outside" status=running step=plan top="$proj"
cp "$outside/state.json" "$tmp/outside-before.json"
# untouched <folder> <copy of its state.json from before>: no change, no lock, no launcher logs.
untouched() { cmp -s "$1/state.json" "$2" && [ ! -e "$1/.lock" ] && [ ! -e "$1/launcher" ]; }
reject_case() { # reject_case <what> <path written into the launch file> <folder to check> <copy of its state before>
  scenario "$sat_kol" Asia/Kolkata
  mkdir -p "$sur/runs"
  [ -z "${setup:-}" ] || eval "$setup"
  sc 1 "ev_init sess-x; printf '%s\\n' '$2' > \"\$SURROGENT_LAUNCH_FILE\"; ev_result sess-x ok 0"
  launch "planted"
  if [ "$code" -eq 2 ] && grep -q "rejected" <<< "$out" && [ "$(calls)" = 1 ] && untouched "$3" "$4"; then
    ok "launcher: rejects $1, and leaves that folder alone"
  else bad "reject $1 (exit $code, calls $(calls)): $out"; fi
}
setup=
reject_case "a launch-file path outside the runs folder" "$outside" "$outside" "$tmp/outside-before.json"
mkdir -p "$sur/outside-sibling"; "$rs" set "$sur/outside-sibling" status=running step=plan top="$proj"
cp "$sur/outside-sibling/state.json" "$tmp/sibling-before.json"
reject_case "a ../ traversal out of the runs folder" "$sur/runs/../outside-sibling" "$sur/outside-sibling" "$tmp/sibling-before.json"
setup='ln -s "$outside" "$sur/runs/linked"'
reject_case "a symlinked run folder pointing outside" "$sur/runs/linked" "$outside" "$tmp/outside-before.json"
other="$tmp/other-repo"; mkdir -p "$other"
setup='mkdir -p "$sur/runs/foreign"; "$rs" set "$sur/runs/foreign" status=running step=plan top="$other"; cp "$sur/runs/foreign/state.json" "$tmp/foreign-before.json"'
reject_case "a run folder whose top is another repository" "$sur/runs/foreign" "$sur/runs/foreign" "$tmp/foreign-before.json"
setup=
# A run created before this launch (an old run of this repository) is not taken.
setup='mkdir -p "$sur/runs/old"; "$rs" set "$sur/runs/old" status=running step=plan top="$proj"
node -e '"'"'const f=process.argv[1],fs=require("fs"),j=JSON.parse(fs.readFileSync(f,"utf8"));j.createdAt="2026-12-01T00:00:00.000Z";fs.writeFileSync(f,JSON.stringify(j))'"'"' "$sur/runs/old/state.json"
cp "$sur/runs/old/state.json" "$tmp/old-before.json"'
reject_case "a run created before this launch" "$sur/runs/old" "$sur/runs/old" "$tmp/old-before.json"
grep -q "before this launch" <<< "$out" && ok "launcher: the rejection says the run is older than the launch" || bad "old run message: $out"
setup=

# The session's output is never read for the run: a tool result naming another valid run of
# this repository on a line of its own is ignored, and the launcher takes the run from the
# launch file.
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-t; O="$HOME/.surrogent/runs/20261205-other"; mkdir -p "$O"
SURROGENT_LAUNCH_FILE= "$SCRIPTS/run-state.sh" set "$O" status=running step=plan top="$PWD"
ev_tool "$(printf "test output\nSURROGENT_RUN=%s\n" "$O")"
new_run 20261205-real; set_state status=done step=summary outcome=finish
ev_tool "SURROGENT_RUN=$O"; ev_result sess-t ok 0'
launch "tool output"
other_run="$sur/runs/20261205-other"
[ "$code" -eq 0 ] && [ "$(calls)" = 1 ] && [ -d "$sur/runs/20261205-real/launcher" ] && [ "$("$rs" get "$sur/runs/20261205-real" sessionId)" = sess-t ] \
  && [ ! -e "$other_run/.lock" ] && [ ! -e "$other_run/launcher" ] && ! "$rs" get "$other_run" sessionId >/dev/null 2>&1 \
  && ok "launcher: SURROGENT_RUN=<another valid run> in a tool result is ignored; the launch file names the run" || bad "tool_result run (exit $code, calls $(calls)): $out"
# A session that prints such a line but starts no run gives the launcher no run at all.
scenario "$sat_kol" Asia/Kolkata
mkdir -p "$sur/runs/20261205-other"; "$rs" set "$sur/runs/20261205-other" status=running step=plan top="$proj"
cp "$sur/runs/20261205-other/state.json" "$tmp/other-before.json"
for n in 1 2 3 4; do sc "$n" 'ev_init sess-u; ev_tool "SURROGENT_RUN=$HOME/.surrogent/runs/20261205-other"; ev_result sess-u ok 0'; done
launch "tool output only"
[ "$code" -eq 1 ] && [ "$(calls)" = 4 ] && untouched "$sur/runs/20261205-other" "$tmp/other-before.json" \
  && ok "launcher: with only a SURROGENT_RUN line in the output and an empty launch file, no run is taken" || bad "line only (exit $code, calls $(calls)): $out"

# A launch file that is gone after the call is a clear failure, not a guess.
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-g; new_run 20261205-gone; rm -f "$SURROGENT_LAUNCH_FILE"; ev_result sess-g ok 0'
launch "gone"
[ "$code" -eq 2 ] && grep -q "launch file" <<< "$out" && [ "$(calls)" = 1 ] && [ ! -e "$sur/runs/20261205-gone/launcher" ] \
  && ok "launcher: a missing launch file stops it (exit 2) with the reason, taking no run" || bad "missing launch file (exit $code, calls $(calls)): $out"

# A run this launch did create, but that another live process has locked, is not taken.
scenario "$sat_kol" Asia/Kolkata
sleep 300 & other_pid=$!; bgpids+=("$other_pid")
sc 1 "ev_init sess-l; RUN=\"\$HOME/.surrogent/runs/20261205-locked\"; mkdir -p \"\$RUN\"
\"\$SCRIPTS/run-state.sh\" lock \"\$RUN\" --pid $other_pid; set_state status=running step=plan top=\"\$PWD\"; ev_result sess-l ok 0"
launch "locked"
[ "$code" -eq 4 ] && grep -q "run is already being worked on" <<< "$out" && grep -qx "pid=$other_pid" "$sur/runs/20261205-locked/.lock/owner" \
  && ok "launcher: a launch-file run locked by another live process is left to it (exit 4)" || bad "locked launch run (exit $code): $out"
kill "$other_pid" 2>/dev/null || true; wait "$other_pid" 2>/dev/null || true

# --resume and waiting.json entries get the same folder check.
scenario "$sat_kol" Asia/Kolkata
mkdir -p "$sur/runs"
launch --resume "$outside"
[ "$code" -eq 2 ] && grep -q "rejected" <<< "$out" && [ "$(calls)" = 0 ] && untouched "$outside" "$tmp/outside-before.json" \
  && ok "launcher: --resume of a folder outside the runs folder is rejected" || bad "--resume outside (exit $code): $out"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify([{run:process.argv[2],sessionId:"sess-o",resetAt:null,resumeAt:1,top:process.argv[3]}]))' \
  "$sur/waiting.json" "$outside" "$proj"
launch --resume-all
[ "$code" -eq 0 ] && [ "$(calls)" = 0 ] && grep -q "skipping waiting.json entry" <<< "$out" && untouched "$outside" "$tmp/outside-before.json" \
  && ok "resume-all: a planted waiting.json entry outside the runs folder is skipped and left alone" || bad "planted waiting (exit $code, calls $(calls)): $out"

# --- launched from a subfolder of the repository ---
scenario "$sat_kol" Asia/Kolkata
mkdir -p "$proj/sub"
sc 1 'ev_init sess-s; new_run 20261205-sub; ev_result sess-s "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-sub"; set_state status=done step=summary; ev_result sess-s ok 0'
launch_in "$proj/sub" "from a subfolder"
w1="$STUB_DIR/waiting-at-sleep-1.json"
[ "$code" -eq 0 ] && [ "$(field "$(cat "$w1")" 'j[0].run')" = "$sur/runs/20261205-sub" ] && [ "$(field "$(cat "$w1")" 'j[0].top')" = "$proj" ] \
  && [ "$(awk '/^cwd=/{print; exit}' "$STUB_DIR/argv.log")" = "cwd=$proj/sub" ] \
  && ok "launcher: started in a subfolder, the run (top = the repository) is taken and a limit there goes into waiting.json" || bad "subfolder (exit $code): $out; $(cat "$w1" 2>&1)"
mkdir -p "$tmp/not-a-repo"
scenario "$sat_kol" Asia/Kolkata
launch_in "$tmp/not-a-repo" "no repository"
[ "$code" -eq 2 ] && grep -q "git repository" <<< "$out" && [ "$(calls)" = 0 ] \
  && ok "launcher: outside a git repository it exits 2 at once, without starting claude" || bad "not a repo (exit $code): $out"

# --- TERM while sleeping or while claude runs: exit at once, child stopped, lock released ---
gone() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; return 1; }
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-k; new_run 20261205-term; ev_result sess-k "You'"'"'ve hit your weekly limit · resets Mon 12am" 1; exit 1'
cat > "$STUB_DIR/sleep-1.sh" <<'EOF'
echo $$ > "$STUB_DIR/sleep.pid"; kill -TERM "$PPID"; exec sleep 30 >/dev/null 2>&1
EOF
t0=$(date +%s); launch "term while sleeping"; t1=$(date +%s)
sp=$(cat "$STUB_DIR/sleep.pid" 2>/dev/null || echo 0); bgpids+=("$sp")
[ "$code" -eq 143 ] && [ $((t1 - t0)) -lt 10 ] && [ ! -e "$sur/runs/20261205-term/.lock" ] && gone "$sp" \
  && [ "$(field "$(cat "$sur/waiting.json")" 'j[0].run')" = "$sur/runs/20261205-term" ] \
  && ok "launcher: TERM during the wait exits within seconds (143), stops the sleep and releases the lock; the run stays in waiting.json" \
  || bad "TERM in sleep (exit $code, $((t1 - t0)) s, sleep pid $sp): $out"
scenario "$sat_kol" Asia/Kolkata
run="$sur/runs/20261205-termc"; mkdir -p "$run"; "$rs" set "$run" status=running step=plan top="$proj" sessionId=sess-c
cat > "$STUB_DIR/1.sh" <<'EOF'
echo $$ > "$STUB_DIR/claude.pid"; kill -TERM "$PPID"
sh -c 'echo $$ > "$STUB_DIR/claude-child.pid"; exec sleep 30' >/dev/null 2>&1
EOF
t0=$(date +%s); launch --resume 20261205-termc; t1=$(date +%s)
cp=$(cat "$STUB_DIR/claude.pid" 2>/dev/null || echo 0)
ccp=$(cat "$STUB_DIR/claude-child.pid" 2>/dev/null || echo 0); bgpids+=("$ccp")
[ "$code" -eq 143 ] && [ $((t1 - t0)) -lt 10 ] && [ ! -e "$run/.lock" ] && gone "$cp" \
  && ok "launcher: TERM during a claude call exits within seconds (143), stops claude and releases the lock" || bad "TERM in claude (exit $code, $((t1 - t0)) s): $out"
[ "$ccp" != 0 ] && gone "$ccp" && ok "launcher: TERM also stops claude's own child processes (its process group)" || bad "claude child left running: $ccp"

# --- unreadable reset times: needs-owner after 24 hours; permanent limits: needs-owner at once ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-cap; new_run 20261205-cap; ev_result sess-cap "You'"'"'ve hit your session limit" 1; exit 1'
sc default 'ev_init sess-cap; ev_result sess-cap "You'"'"'ve hit your session limit" 1; exit 1'
launch "unreadable for a day"
nsl=$(wc -l < "$STUB_DIR/sleeps.log" | tr -d ' ')
[ "$code" -eq 3 ] && [ "$(calls)" = 49 ] && [ "$nsl" = 48 ] && [ "$("$rs" get "$sur/runs/20261205-cap" status)" = needs-owner ] \
  && grep -q "24 hours" <<< "$("$rs" get "$sur/runs/20261205-cap" outcome)" && [ "$(field "$(cat "$sur/waiting.json")" 'j.length')" = 0 ] \
  && ok "launcher: a limit with no readable reset time for 24 hours (48 retries) ends needs-owner" || bad "unreadable cap (exit $code, calls $(calls), sleeps $nsl): $(tail -3 <<< "$out")"
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-m; new_run 20261205-spend; ev_result sess-m "You'"'"'ve hit your monthly spend limit." 1; exit 1'
launch "spend"
[ "$code" -eq 3 ] && [ "$(calls)" = 1 ] && [ -z "$(sleeps)" ] && [ "$("$rs" get "$sur/runs/20261205-spend" status)" = needs-owner ] \
  && ok "launcher: a monthly spend limit ends needs-owner at once, without waiting" || bad "spend limit (exit $code, calls $(calls), sleeps $(sleeps)): $out"
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-x; ev_result sess-x "You'"'"'re out of extra usage" 1; exit 1'
launch "credits"
[ "$code" -eq 3 ] && [ "$(calls)" = 1 ] && [ -z "$(sleeps)" ] && grep -q "out of extra usage" <<< "$out" \
  && ok "launcher: out of extra usage (before any run exists) stops at once with exit 3" || bad "out of credits (exit $code, calls $(calls)): $out"

# --- a reset time just past, repeated: at least 120 s between calls, never a tight loop ---
scenario "$(epoch 2026-12-05T09:40:00Z)" Asia/Kolkata     # 15:10 in Kolkata
sc 1 'ev_init sess-j; new_run 20261205-justpast; ev_result sess-j "You'"'"'ve hit your session limit · resets 3pm" 1; exit 1'
sc 2 'ev_init sess-j; ev_result sess-j "You'"'"'ve hit your session limit · resets 3pm" 1; exit 1'
sc 3 'ev_init sess-j; ev_result sess-j "You'"'"'ve hit your session limit · resets 3pm" 1; exit 1'
sc 4 'RUN="$HOME/.surrogent/runs/20261205-justpast"; set_state status=done step=summary; ev_result sess-j ok 0'
launch "just past"
[ "$code" -eq 0 ] && [ "$(calls)" = 4 ] && [ "$(sleeps)" = "120 120 120" ] \
  && ok "launcher: a reset just past (3pm read at 3:10pm), repeated, waits 120 s before each retry" || bad "just past (exit $code, calls $(calls), sleeps $(sleeps)): $out"

# --- a monthly spend limit with a readable reset time is waited out like any limit ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-ms; new_run 20261205-monthly; ev_result sess-ms "You'"'"'ve hit your monthly spend limit · your limit resets 3:45pm" 1; exit 1'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-monthly"; set_state status=done step=summary; ev_result sess-ms ok 0'
launch "monthly with reset"
[ "$code" -eq 0 ] && [ "$(calls)" = 2 ] && [ "$(sleeps)" = "$(( 5*3600 + 45*60 + 120 ))" ] \
  && ok "launcher: a monthly spend limit that says when it resets is waited out, not sent to the owner" || bad "monthly with reset (exit $code, calls $(calls), sleeps $(sleeps)): $out"

# --- SURROGENT_RUN_DIR: --add-dir is its parent and the resume names the run by full path ---
scenario "$sat_kol" Asia/Kolkata
alt="$tmp/alt-runs"; mkdir -p "$alt"
sc 1 'ev_init sess-d; RUN="$SURROGENT_RUN_DIR"; mkdir -p "$RUN"; "$SCRIPTS/run-state.sh" lock "$RUN" --pid "$SURROGENT_LOCK_PID"
set_state status=running step=plan top="$PWD"; ev_result sess-d "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
sc 2 'RUN="$SURROGENT_RUN_DIR"; set_state status=done step=summary; ev_result sess-d ok 0'
export SURROGENT_RUN_DIR="$alt/20261205-alt"; launch "alt runs"; unset SURROGENT_RUN_DIR
[ "$code" -eq 0 ] && [ "$(grep -A1 -xF -- "--add-dir" <<< "$(callargs 1)" | tail -1)" = "$alt" ] \
  && grep -qxF "Continue the surrogent run $alt/20261205-alt from its saved state." <<< "$(callargs 2)" \
  && ok "launcher: with SURROGENT_RUN_DIR, --add-dir is its parent and the resume prompt has the run's full path" || bad "run dir (exit $code): $(callargs 1) / $(callargs 2); $out"

# --- --resume with a relative path ---
scenario "$sat_kol" Asia/Kolkata
run="$sur/runs/20261205-rel"; mkdir -p "$run"; "$rs" set "$run" status=running step=plan top="$proj" sessionId=sess-rel
sc 1 'RUN="$HOME/.surrogent/runs/20261205-rel"; set_state status=done step=summary; ev_result sess-rel ok 0'
launch --resume "../home/.surrogent/runs/20261205-rel"
[ "$code" -eq 0 ] && [ "$(calls)" = 1 ] && grep -qxF -- "sess-rel" <<< "$(callargs 1)" \
  && ok "launcher: --resume with a relative path resolves it first" || bad "relative --resume (exit $code): $out"

# --- a limit before the run exists: waiting.json keeps the session ---
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-p; ev_result sess-p "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
sc 2 'ev_init sess-p; new_run 20261205-early; set_state status=done step=summary; ev_result sess-p ok 0'
launch "early limit"
w1="$STUB_DIR/waiting-at-sleep-1.json"
[ "$code" -eq 0 ] && [ "$(field "$(cat "$w1")" 'j.length+"|"+j[0].run+"|"+j[0].sessionId+"|"+j[0].top')" = "1||sess-p|$proj" ] \
  && [ "$(field "$(cat "$sur/waiting.json")" 'j.length')" = 0 ] && [ "$("$rs" get "$sur/runs/20261205-early" sessionId)" = sess-p ] \
  && [ -n "$(callenv 2 SURROGENT_LAUNCH_FILE)" ] \
  && ok "launcher: a limit before the run exists is kept in waiting.json by session; the entry goes once the run is known" || bad "early limit (exit $code): $out; $(cat "$w1" 2>&1)"
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-q; ev_result sess-q "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
echo 'kill -9 "$PPID"' > "$STUB_DIR/sleep-1.sh"
launch "early limit, then reboot"
[ "$code" -ne 0 ] && [ "$(field "$(cat "$sur/waiting.json")" 'j[0].sessionId')" = sess-q ] || bad "early reboot (exit $code): $out"
rm -f "$STUB_DIR/count" "$STUB_DIR/argv.log" "$STUB_DIR/sleeps.log" "$STUB_DIR"/sleep-*.sh "$STUB_DIR"/[0-9]*.sh
epoch 2026-12-05T05:45:00Z > "$STUB_DIR/clock"
sc 1 'ev_init sess-q; new_run 20261205-early2; set_state status=done step=summary; ev_result sess-q ok 0'
launch --resume-all
[ "$code" -eq 0 ] && [ "$(calls)" = 1 ] && grep -qxF -- "sess-q" <<< "$(callargs 1)" && [ -n "$(callenv 1 SURROGENT_LAUNCH_FILE)" ] \
  && [ "$(awk '/^cwd=/{print; exit}' "$STUB_DIR/argv.log")" = "cwd=$proj" ] && [ "$("$rs" get "$sur/runs/20261205-early2" status)" = 'done' ] \
  && [ "$(field "$(cat "$sur/waiting.json")" 'j.length')" = 0 ] \
  && ok "resume-all: a session waiting from before its run existed is resumed in its repository with a new launch file" || bad "resume-all session (exit $code, calls $(calls)): $out"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify([{run:"",sessionId:"sess-z",resetAt:null,resumeAt:1,top:process.argv[2]}]))' "$sur/waiting.json" "$tmp/not-a-repo"
launch --resume-all
[ "$(calls)" = 1 ] && grep -q "skipping waiting.json entry" <<< "$out" \
  && ok "resume-all: a session entry whose folder is not a repository's top is skipped" || bad "session entry outside (exit $code, calls $(calls)): $out"

# Two --resume-all launchers on one session entry: the session lock lets only one call claude.
scenario "$sat_kol" Asia/Kolkata
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify([{run:"",sessionId:"sess-two",resetAt:null,resumeAt:1,top:process.argv[2]}]))' "$sur/waiting.json" "$proj"
sc 1 'ev_init sess-two; i=0; while [ ! -f "$STUB_DIR/go" ] && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
new_run 20261205-two; set_state status=done step=summary; ev_result sess-two ok 0'
( cd "$proj" && PATH="$stub/bin:$PATH" "$launcher" --resume-all > "$tmp/ra-a.out" 2>&1; echo $? > "$tmp/ra-a.code" ) & ra_a=$!
i=0; while [ "$(calls)" = 0 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
launch --resume-all
calls_b=$(calls); out_b=$out
touch "$STUB_DIR/go"; wait "$ra_a" || true
[ "$calls_b" = 1 ] && [ "$(calls)" = 1 ] && grep -q "being worked on" <<< "$out_b" && [ "$(cat "$tmp/ra-a.code")" = 0 ] \
  && [ "$("$rs" get "$sur/runs/20261205-two" status)" = 'done' ] && [ "$(field "$(cat "$sur/waiting.json")" 'j.length')" = 0 ] \
  && [ ! -e "$sur/sessions/sess-two/.lock" ] \
  && ok "resume-all: two launchers on one session entry: the second finds the session lock held and does not call claude" \
  || bad "session lock (calls $calls_b then $(calls), a exit $(cat "$tmp/ra-a.code" 2>&1)): $out_b; $(cat "$tmp/ra-a.out")"
# The launcher that first hit the limit holds the session lock while it sleeps.
scenario "$sat_kol" Asia/Kolkata
sc 1 'ev_init sess-h; ev_result sess-h "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
echo 'cp "$HOME/.surrogent/sessions/sess-h/.lock/owner" "$STUB_DIR/sess-lock-at-sleep" 2>/dev/null || true' > "$STUB_DIR/sleep-1.sh"
sc 2 'ev_init sess-h; new_run 20261205-held; set_state status=done step=summary; ev_result sess-h ok 0'
launch "session lock while sleeping"
[ "$code" -eq 0 ] && grep -q '^pid=' "$STUB_DIR/sess-lock-at-sleep" 2>/dev/null && [ ! -e "$sur/sessions/sess-h/.lock" ] \
  && ok "launcher: it holds the session's lock while it waits, and releases it once the run is known" || bad "session lock held (exit $code): $out"

# --- --resume-all exits non-zero when a run ends failed ---
scenario "$sat_kol" Asia/Kolkata
run="$sur/runs/20261205-fails"; mkdir -p "$run"; "$rs" set "$run" status=waiting-limit step=plan top="$proj" sessionId=sess-f
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify([{run:process.argv[2],sessionId:"sess-f",resetAt:null,resumeAt:1,top:process.argv[3]}]))' "$sur/waiting.json" "$run" "$proj"
sc 1 'RUN="$HOME/.surrogent/runs/20261205-fails"; set_state status=failed outcome=broken; ev_result sess-f ok 0'
launch --resume-all
[ "$code" -eq 1 ] && [ "$(calls)" = 1 ] && ok "resume-all: a run that ends failed makes it exit non-zero" || bad "resume-all failed run (exit $code): $out"

# --- a stale waiting.json lock (dead pid) is taken over ---
scenario "$sat_kol" Asia/Kolkata
( exit 0 ) & dead=$!; wait "$dead" || true
mkdir -p "$sur/waiting.lock"; echo "$dead" > "$sur/waiting.lock/pid"
sc 1 'ev_init sess-wl; new_run 20261205-wlock; ev_result sess-wl "You'"'"'ve hit your session limit · resets 11am" 1; exit 1'
sc 2 'RUN="$HOME/.surrogent/runs/20261205-wlock"; set_state status=done step=summary; ev_result sess-wl ok 0'
launch "stale waiting lock"
[ "$code" -eq 0 ] && [ "$(field "$(cat "$STUB_DIR/waiting-at-sleep-1.json")" 'j.length')" = 1 ] && [ ! -e "$sur/waiting.lock" ] \
  && [ -z "$(find "$sur" -maxdepth 1 -name 'waiting.lock.*')" ] \
  && ok "launcher: a stale waiting.json lock (dead pid) is taken over and nothing is left behind" || bad "stale wlock (exit $code): $out"

# --- usage errors ---
launch
[ "$code" -eq 2 ] && ok "launcher: no task exits 2 with usage" || bad "no args (exit $code): $out"
mv "$sur/unattended-settings.json" "$sur/settings.off"
launch "a task"
[ "$code" -eq 2 ] && grep -q "unattended-settings.json" <<< "$out" && grep -q "README" <<< "$out" \
  && ok "launcher: a missing unattended settings file is reported with the README pointer" || bad "no settings (exit $code): $out"
mv "$sur/settings.off" "$sur/unattended-settings.json"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
