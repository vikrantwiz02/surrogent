#!/usr/bin/env bash
# Usage:
#   run-state.sh set <run-dir> <key>=<value>...   save fields in <run-dir>/state.json
#   run-state.sh get <run-dir> <key>               print one field
#   run-state.sh lock <run-dir> --pid <pid>        take the run's lock, <run-dir>/.lock
#   run-state.sh unlock <run-dir> --pid <pid>      release it (only its owner can)
#   run-state.sh pick <runs-dir> [--top <dir>] [--repo <owner/name>]
#                                                  unfinished runs of a repository, newest first
#   run-state.sh resume <run-dir>                  get a run ready to go on; print its next step
#   run-state.sh new <slug>                        make the run folder and print its path
#
# new prints SURROGENT_RUN_DIR when it is set (it must be absolute), else
# ~/.surrogent/runs/<YYYYMMDD-HHMMSS>-<slug>, after creating it with rounds/ and proposals/. The
# folder is decided here, not by the orchestrator, so a harness or launcher that names the run
# folder always gets it used. A slug outside a-z, 0-9 and - (1 to 40 characters) exits 2.
#
# state.json is {"step", "round", "status", "createdAt", "updatedAt"} plus, when known, "sessionId",
# "resetAt", "head", "top", "repo" and "outcome":
#   status    running | waiting-limit | needs-owner | done | failed
#   step      the SKILL.md stage just completed: plan, checklist, worktree, round-<n>-worker,
#             verify, final-check, round-<n>-graded (the round is recorded: record-round.sh
#             writes this), summary
#   round     the round number (0 before round 1)
#   head      the worktree commit of the last recorded round (base.txt before round 1)
#   top       the repository the run works on; repo: its owner/name, if any
#   sessionId the claude session (the launcher saves it); resetAt: when a usage limit resets
#   outcome   a short line saying how the run ended
# set merges into the file: an empty value removes the field, updatedAt is set each time,
# createdAt by the set that creates the file (never by hand), and an unknown key or a bad
# value exits 2 with the file unchanged. The new file is written to a temp file in the run
# folder and moved over state.json, so a reader never sees half of it.
# The set that creates state.json also writes the run folder's real path into the file named
# by SURROGENT_LAUNCH_FILE, when that variable is set and the file exists and is empty: the
# unattended launcher (surrogent-run) learns this way which run the session it started is
# working on. The file is never created here and never overwritten.
# get prints the value and exits 0, or prints nothing and exits 1 when the field (or the
# file) is not there; a malformed state.json exits 2.
#
# The lock is a folder made with mkdir (atomic), holding the file "owner": pid, host, start
# time (epoch seconds) and the process's own start time (so a reused pid is not mistaken for
# the owner). lock exits 0 when it took the lock or already held it, 3 with "run is already
# being worked on" when another live process holds it or is taking a stale one over. A stale lock (its pid is not running
# on this host, or it is another host's and older than 6 hours) is taken over with a note on
# stderr and in <run-dir>/lock.log: one taker at a time (<run-dir>/.lock.takeover) renames
# the stale lock to a private name and removes it only if it still holds the owner that was
# judged stale (otherwise it is moved back), so two processes never both take it over.
# unlock removes the lock only for its owner: the same pid, host and process start time
# (exit 1 for anyone else; exit 0 when there is no lock).
#
# pick lists <runs-dir>/*/state.json with status running or waiting-limit whose "top" is the
# given folder (compared by real path) or whose "repo" is the given owner/name, newest
# updatedAt first, one run folder per line.
#
# resume prints the next step: start (no step saved yet), checklist, worktree, "round <n>",
# summary or lessons. When the next step is a round, that round is thrown away first, if it
# was started: in <run-dir>/worktree only, safe-git.sh reset --hard <head> and clean -fd, and
# rounds/<n> is moved to rounds/<n>.discarded-<timestamp>; the state then points at the last
# recorded round. Before any reset, with GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE and
# GIT_COMMON_DIR unset, the worktree must be a real folder there, its own git toplevel, and a
# linked worktree of its own: its git dir is <common git dir>/worktrees/<name>, not the common
# git dir itself, and that folder's "gitdir" file points back to <run-dir>/worktree/.git; and
# its current branch must be the one in <run-dir>/branch.txt. Otherwise (a worker could point
# worktree/.git at the owner's repository) nothing is reset, the status is set to needs-owner
# and it exits 2. Recorded rounds are never redone. Take the lock before running it.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
die() { echo "run-state.sh: $*" >&2; exit 2; }
usage() { sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

do_new() {
  [ $# -eq 1 ] || usage
  local slug=$1 run
  [[ "$slug" =~ ^[a-z0-9-]{1,40}$ ]] || die "bad slug (a-z, 0-9 and -, at most 40 characters): $slug"
  if [ -n "${SURROGENT_RUN_DIR:-}" ]; then
    case "$SURROGENT_RUN_DIR" in /*) run=$SURROGENT_RUN_DIR ;; *) die "SURROGENT_RUN_DIR is not an absolute path: $SURROGENT_RUN_DIR" ;; esac
  else
    run="$HOME/.surrogent/runs/$(date +%Y%m%d-%H%M%S)-$slug"
  fi
  mkdir -p "$run/rounds" "$run/proposals" || die "cannot create $run"
  (cd "$run" && pwd -P)
}

if [ "${1:-}" = new ]; then shift; do_new "$@"; exit 0; fi

[ $# -ge 2 ] || usage
cmd=$1; run=$2; shift 2
[ -d "$run" ] || die "no such folder: $run"
state="$run/state.json"

# js <script> <args...>: runs JavaScript with the state file path as the first argument.
js() { local code=$1; shift; node -e "$code" "$state" "$@"; }

do_set() {
  [ $# -ge 1 ] || usage
  local tmpf="$run/.state.json.tmp.$$" fresh='' lf=${SURROGENT_LAUNCH_FILE:-}
  [ -e "$state" ] || fresh=1
  trap 'rm -f "$tmpf"' EXIT
  # shellcheck disable=SC2016  # JavaScript, not shell
  js '
    const fs = require("fs");
    const [file, out, ...pairs] = process.argv.slice(1);
    const fail = (m) => { console.error("run-state.sh: " + m); process.exit(2); };
    let s = {};
    if (fs.existsSync(file)) {
      try { s = JSON.parse(fs.readFileSync(file, "utf8")); } catch (e) { fail(`malformed ${file}: ${e.message}`); }
      if (typeof s !== "object" || s === null || Array.isArray(s)) fail(`malformed ${file}: not an object`);
    }
    const ok = {
      step: (v) => /^(plan|checklist|worktree|round-[1-9][0-9]*-(worker|graded)|verify|final-check|summary)$/.test(v),
      round: (v) => /^[0-9]+$/.test(v),
      status: (v) => ["running", "waiting-limit", "needs-owner", "done", "failed"].includes(v),
      sessionId: (v) => /^[A-Za-z0-9._-]+$/.test(v),
      resetAt: (v) => !Number.isNaN(Date.parse(v)),
      head: (v) => /^[0-9a-f]{40}([0-9a-f]{24})?$/.test(v),
      top: (v) => v.startsWith("/") && !/[\n\r]/.test(v),
      repo: (v) => /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(v),
      outcome: (v) => !/[\n\r]/.test(v),
    };
    for (const p of pairs) {
      const i = p.indexOf("=");
      if (i < 1) fail(`want <key>=<value>, got: ${p}`);
      const k = p.slice(0, i), v = p.slice(i + 1);
      if (!Object.hasOwn(ok, k)) fail(`unknown key: ${k} (known: ${Object.keys(ok).join(", ")})`);
      if (v === "") { delete s[k]; continue; }
      if (!ok[k](v)) fail(`bad value for ${k}: ${v}`);
      s[k] = k === "round" ? Number(v) : v;
    }
    s.updatedAt = new Date().toISOString();
    if (!fs.existsSync(file)) s.createdAt = s.updatedAt;
    fs.writeFileSync(out, JSON.stringify(s, null, 2) + "\n");
  ' "$tmpf" "$@"
  mv -f "$tmpf" "$state"
  trap - EXIT
  # Once, into an existing empty file that is not a symlink.
  if [ -n "$fresh" ] && [ -n "$lf" ] && [ -f "$lf" ] && [ ! -L "$lf" ] && [ ! -s "$lf" ]; then
    printf '%s\n' "$(cd "$run" && pwd -P)" >> "$lf"
  fi
}

do_get() {
  [ $# -eq 1 ] || usage
  [ -f "$state" ] || exit 1
  # shellcheck disable=SC2016  # JavaScript, not shell
  js '
    const [file, key] = process.argv.slice(1);
    let s;
    try { s = JSON.parse(require("fs").readFileSync(file, "utf8")); }
    catch (e) { console.error(`run-state.sh: malformed ${file}: ${e.message}`); process.exit(2); }
    const v = s === null || typeof s !== "object" ? undefined : s[key];
    if (v === undefined || v === null || v === "") process.exit(1);
    process.stdout.write(String(v) + "\n");
  ' "$1"
}

# --- lock ---
pid_arg() {
  [ $# -eq 2 ] && [ "$1" = --pid ] || usage
  case "$2" in ''|*[!0-9]*) die "--pid needs a process id: $2" ;; esac
  printf '%s' "$2"
}
pstart_of() { LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
owner_field() { sed -n "s/^$1=//p" "$lockdir/owner" 2>/dev/null | head -n 1; }
lockdir="$run/.lock"

do_lock() {
  local pid host me o_pid o_host o_started o_pstart stale tries=0 now seen priv
  pid=$(pid_arg "$@")
  host=$(hostname)
  me=$(pstart_of "$pid")
  [ -n "$me" ] || die "process $pid is not running"
  while [ "$tries" -lt 50 ]; do
    tries=$((tries + 1))
    if mkdir "$lockdir" 2>/dev/null; then
      printf 'pid=%s\nhost=%s\nstarted=%s\npstart=%s\n' "$pid" "$host" "$(date +%s)" "$me" > "$lockdir/owner.tmp"
      mv -f "$lockdir/owner.tmp" "$lockdir/owner"
      return 0
    fi
    if [ ! -f "$lockdir/owner" ]; then
      # Another taker is writing it, or one died between mkdir and writing: wait, then
      # treat an owner-less lock older than a minute as stale.
      if [ -n "$(find "$lockdir" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
        o_pid='?'; o_host='?'; o_started='?'; seen=
      else
        sleep 0.1; continue
      fi
    else
      seen=$(cat "$lockdir/owner" 2>/dev/null) || continue
      o_pid=$(owner_field pid); o_host=$(owner_field host); o_started=$(owner_field started); o_pstart=$(owner_field pstart)
      if [ "$o_pid" = "$pid" ] && [ "$o_host" = "$host" ] && [ "$o_pstart" = "$me" ]; then return 0; fi
      stale=0
      if [ "$o_host" = "$host" ]; then
        case "$o_pid" in ''|*[!0-9]*) stale=1 ;; *) [ "$(pstart_of "$o_pid")" = "$o_pstart" ] || stale=1 ;; esac
      else
        now=$(date +%s)
        case "$o_started" in ''|*[!0-9]*) stale=1 ;; *) [ $((now - o_started)) -le 21600 ] || stale=1 ;; esac
      fi
      if [ "$stale" -eq 0 ]; then
        echo "run-state.sh: run is already being worked on: $run (pid $o_pid on $o_host since $(date -r "$o_started" 2>/dev/null || echo "$o_started"))" >&2
        exit 3
      fi
    fi
    # One taker at a time (the .lock.takeover folder; one older than a minute is left over
    # from a crash). Under it, the lock is renamed to a private name and removed only if it
    # still holds the owner judged stale; if not, it is moved back.
    if ! mkdir "$run/.lock.takeover" 2>/dev/null; then
      [ -z "$(find "$run/.lock.takeover" -maxdepth 0 -mmin +1 2>/dev/null)" ] || rm -rf "$run/.lock.takeover"
      sleep 0.1; continue
    fi
    priv="$run/.lock.stale.$$"
    if [ "$(cat "$lockdir/owner" 2>/dev/null)" != "$seen" ] || ! mv "$lockdir" "$priv" 2>/dev/null; then
      rmdir "$run/.lock.takeover"; continue
    fi
    if [ "$(cat "$priv/owner" 2>/dev/null)" != "$seen" ] || { [ -z "$seen" ] && [ -z "$(find "$priv" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
      [ -e "$lockdir" ] || mv "$priv" "$lockdir" 2>/dev/null || true
      rm -rf "$priv"; rmdir "$run/.lock.takeover"; continue
    fi
    rm -rf "$priv"; rmdir "$run/.lock.takeover"
    local note
    note="taking over a stale lock on $run (pid $o_pid on $o_host, started $o_started) for pid $pid on $host"
    echo "run-state.sh: $note" >&2
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$note" >> "$run/lock.log"
  done
  echo "run-state.sh: run is already being worked on: $run (another process is taking over its lock)" >&2
  exit 3
}

do_unlock() {
  local pid host
  pid=$(pid_arg "$@")
  host=$(hostname)
  [ -d "$lockdir" ] || return 0
  if [ "$(owner_field pid)" = "$pid" ] && [ "$(owner_field host)" = "$host" ] && [ "$(owner_field pstart)" = "$(pstart_of "$pid")" ]; then
    rm -rf "$lockdir"
    return 0
  fi
  echo "run-state.sh: the lock on $run is held by pid $(owner_field pid) on $(owner_field host), not by $pid" >&2
  exit 1
}

# --- pick ---
do_pick() {
  local top='' repo=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --top) [ $# -ge 2 ] || usage; top=$2; shift 2 ;;
      --repo) [ $# -ge 2 ] || usage; repo=$2; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$top$repo" ] || die "pick needs --top or --repo"
  # shellcheck disable=SC2016  # JavaScript, not shell
  node -e '
    const fs = require("fs"), path = require("path");
    const [dir, top, repo] = process.argv.slice(1);
    const real = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
    const want = top ? real(top) : "";
    const out = [];
    for (const name of fs.readdirSync(dir)) {
      const f = path.join(dir, name, "state.json");
      let s;
      try { s = JSON.parse(fs.readFileSync(f, "utf8")); } catch { continue; }
      if (!s || !["running", "waiting-limit"].includes(s.status)) continue;
      const match = (want && typeof s.top === "string" && real(s.top) === want) || (repo && s.repo === repo);
      if (match) out.push([Date.parse(s.updatedAt) || 0, path.join(dir, name)]);
    }
    out.sort((a, b) => b[0] - a[0]);
    for (const [, p] of out) console.log(p);
  ' "$run" "$top" "$repo"
}

# --- resume ---
get_or() { do_get "$1" 2>/dev/null || true; }
# refuse <reason>: the worktree cannot be trusted; nothing is reset and the run needs its owner.
refuse() {
  do_set status=needs-owner "outcome=resume refused: $1" >/dev/null 2>&1 || true
  die "$1; not resetting anything (status set to needs-owner)"
}
real_of() { (cd "$1" 2>/dev/null && pwd -P); }
discard_round() {
  local k=$1 head wt real_wt real_run sg gtop gdir gcommon back back_dir want branch stamp dest
  # Git must find the worktree's repository from the worktree itself.
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
  head=$(get_or head)
  [ -n "$head" ] || die "state.json has no head commit to reset round $k to"
  wt="$run/worktree"; sg="$here/safe-git.sh"
  [ -d "$wt" ] && [ ! -L "$wt" ] || refuse "$wt is not the run's own worktree folder"
  real_wt=$(real_of "$wt"); real_run=$(real_of "$run")
  [ "$real_wt" = "$real_run/worktree" ] || refuse "$wt resolves to $real_wt, outside the run"
  gtop=$("$sg" -C "$real_wt" rev-parse --show-toplevel 2>/dev/null) || refuse "$wt is not a git worktree"
  [ "$(real_of "$gtop")" = "$real_wt" ] || refuse "git's toplevel for $wt is $gtop, not the worktree"
  gdir=$("$sg" -C "$real_wt" rev-parse --path-format=absolute --git-dir 2>/dev/null) || refuse "no git dir for $wt"
  gcommon=$("$sg" -C "$real_wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || refuse "no common git dir for $wt"
  gdir=$(real_of "$gdir"); gcommon=$(real_of "$gcommon")
  [ -n "$gdir" ] && [ -n "$gcommon" ] && [ "$gdir" != "$gcommon" ] || refuse "$wt uses the git dir $gcommon directly, so it is not a linked worktree"
  [ "$(dirname "$gdir")" = "$gcommon/worktrees" ] || refuse "$wt's git dir $gdir is not in $gcommon/worktrees"
  back=$(head -n 1 "$gdir/gitdir" 2>/dev/null) || back=
  back_dir=$(real_of "$(dirname "${back:-/nonexistent/x}")")
  [ -n "$back" ] && [ "$back_dir/$(basename "$back")" = "$real_wt/.git" ] || refuse "$gdir/gitdir points to ${back:-nothing}, not $real_wt/.git"
  want=$(head -n 1 "$run/branch.txt" 2>/dev/null) || want=
  branch=$("$sg" -C "$real_wt" branch --show-current 2>/dev/null) || branch=
  [ -n "$want" ] && [ "$branch" = "$want" ] || refuse "$wt is on branch ${branch:-none}, not ${want:-the one in branch.txt (missing)}"
  "$sg" -C "$real_wt" cat-file -e "$head^{commit}" 2>/dev/null || die "head $head is not a commit in $wt"
  "$sg" -C "$real_wt" reset -q --hard "$head" >&2
  "$sg" -C "$real_wt" clean -fdq >&2
  if [ -e "$run/rounds/$k" ]; then
    stamp=$(date +%Y%m%d-%H%M%S); dest="$run/rounds/$k.discarded-$stamp"
    [ ! -e "$dest" ] || dest="$dest-$$"
    mv "$run/rounds/$k" "$dest"
    echo "run-state.sh: round $k was not recorded; moved its folder to $dest and reset the worktree to $head" >&2
  fi
  if [ "$k" -eq 1 ]; then do_set step=worktree round=0; else do_set "step=round-$((k - 1))-graded" "round=$((k - 1))"; fi
}

do_resume() {
  [ $# -eq 0 ] || usage
  local step n action
  step=$(get_or step)
  case "$step" in
    '') echo start; return ;;
    plan) echo checklist; return ;;
    checklist) echo worktree; return ;;
    summary) echo lessons; return ;;
    worktree) n=1 ;;
    round-*-worker) n=${step#round-}; n=${n%-worker} ;;
    verify|final-check)
      n=$(get_or round)
      case "$n" in ''|0|*[!0-9]*) die "step $step needs a round number in state.json" ;; esac ;;
    round-*-graded)
      n=${step#round-}; n=${n%-graded}
      [ -f "$run/rounds/$n/next.json" ] || die "round $n is recorded but $run/rounds/$n/next.json is missing"
      # shellcheck disable=SC2016  # JavaScript, not shell
      action=$(node -e 'const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.stdout.write(String(j.action))' "$run/rounds/$n/next.json") \
        || die "cannot read $run/rounds/$n/next.json"
      case "$action" in
        continue) n=$((n + 1)) ;;
        finish|stop) echo summary; return ;;
        *) die "unknown action in $run/rounds/$n/next.json: $action" ;;
      esac ;;
    *) die "unknown step in state.json: $step" ;;
  esac
  discard_round "$n"
  echo "round $n"
}

case "$cmd" in
  set) do_set "$@" ;;
  get) do_get "$@" ;;
  lock) do_lock "$@" ;;
  unlock) do_unlock "$@" ;;
  pick) do_pick "$@" ;;
  resume) do_resume "$@" ;;
  *) usage ;;
esac
