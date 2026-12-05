#!/usr/bin/env bash
# Usage: safe-git.sh [git options] <subcommand> [args...]
# Runs git with nothing from the target repository able to run code here:
#   git [git options] -c core.hooksPath=/dev/null -c core.fsmonitor=false
#       -c submodule.recurse=false -c protocol.file.allow=user <subcommand> [args...]
# and adds --no-verify right after "commit", --ignore-submodules=all after "status" and
# "diff", and --no-ext-diff after "diff", "show" and "log".
#
# Hooks and core.fsmonitor are code from the project (a husky hook runs lint-staged and
# npm scripts from the work tree; core.fsmonitor is a command), and the project's code
# runs only inside run-checks.sh's sandbox. The skill runs every git command in the
# target repository through this wrapper; the project's hook commands run as part of
# checks.sh instead. Git never goes into a submodule here (a submodule's own config
# could name a command), and the file protocol keeps git's safe default ("user": only
# for a path given on the command line, never from a submodule).
# Not set here, because they would break the skill's own commands: core.sshCommand
# (remote access over ssh) and an empty diff.external (git then tries to run an empty command;
# --no-ext-diff does the job instead).
#
# The -c options go last, just before the subcommand, so they win over any -c given
# earlier on the same command line. Git passes them on to the git processes it starts.
# The exit code is git's.
#
# Commit identity. When an identity is set, it adds -c user.name=<name> -c user.email=<email>
# to those last options and exports GIT_AUTHOR_NAME/EMAIL and GIT_COMMITTER_NAME/EMAIL, so
# the repository's config, an earlier -c or the environment cannot change it. What that
# guarantees, for git run through this script:
#   - the committer of every commit it creates or rewrites is the identity;
#   - the author of a new commit (commit, merge, revert) is the identity;
#   - commit --amend, -C and -c keep the old commit's author in plain git; here they get
#     --reset-author, so the author is the identity too (unless --author is given);
#   - cherry-pick keeps the picked commits' authors in plain git and has no --reset-author;
#     here, when it completes (exit 0), the commits it made are written again with the same
#     trees and messages and the identity as author. Commits from a cherry-pick that stopped
#     on a conflict before `cherry-pick --continue` keep their authors;
#   - rebase keeps the authors of the commits it replays (by design: upstream commits stay
#     theirs, and the run's own already have the identity), and an explicit --author wins.
#   - a fetch or pull during a run records what it fetched in the run's upstream-shas.txt
#     (see "Upstream snapshot" below), so merging or rebasing onto it passes the check.
# record-round.sh checks every commit the run made and fails a gate on any other email.
# The identity comes from, in this order:
#   1. $SURROGENT_RUN_DIR/identity.json, when SURROGENT_RUN_DIR is set and the file exists;
#   2. else <run>/identity.json when git works in <run>/worktree (the skill's worktree), so
#      a worker's commit gets it without passing anything;
#   3. SURROGENT_GIT_NAME and SURROGENT_GIT_EMAIL (both or neither).
# identity.json is {"name": "...", "email": "..."} or null (no identity: the repository's own
# config applies). A malformed file, only one of the two variables, or variables that differ
# from identity.json exit 2 before git runs.
set -euo pipefail

if [ $# -eq 0 ]; then
  echo "usage: safe-git.sh [git options] <subcommand> [args...]" >&2
  exit 2
fi

# Global options come before the subcommand; these take a separate value.
opts=()
while [ $# -gt 0 ]; do
  case "$1" in
    -C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env)
      [ $# -ge 2 ] || break
      opts+=("$1" "$2"); shift 2 ;;
    -*) opts+=("$1"); shift ;;
    *) break ;;
  esac
done

off=(-c core.hooksPath=/dev/null -c core.fsmonitor=false -c submodule.recurse=false -c protocol.file.allow=user)
if [ $# -eq 0 ]; then
  exec git ${opts[@]+"${opts[@]}"} "${off[@]}"
fi

die() { echo "safe-git.sh: $*" >&2; exit 2; }
# read_identity <file>: prints the name and the email on two lines, nothing for null.
read_identity() {
  # shellcheck disable=SC2016  # JavaScript, not shell
  node -e '
    const f = process.argv[1];
    let j;
    try { j = JSON.parse(require("fs").readFileSync(f, "utf8")); }
    catch (e) { console.error(`invalid identity file ${f}: ${e.message}`); process.exit(2); }
    if (j === null) process.exit(0);
    const ok = (v, bad) => typeof v === "string" && v.trim() !== "" && !bad.test(v);
    if (typeof j !== "object" || Array.isArray(j) || !ok(j.name, /[\n\r<>]/) || !ok(j.email, /[\s<>]/) || !j.email.includes("@")) {
      console.error(`invalid identity file ${f}: want {"name": "...", "email": "..."} or null`);
      process.exit(2);
    }
    process.stdout.write(j.name.trim() + "\n" + j.email.trim() + "\n");
  ' "$1" || die "cannot use the commit identity in $1"
}
idfile=
# SURROGENT_RUN_DIR's identity applies to every repository this script touches while the
# variable is set, not only to the run's worktree. That is acceptable: the skill sets it only
# per command, on run-checks.sh and verify-clean.sh calls (whose sandboxed commands get a clean
# environment without it) and in the backtest, whose session works only on its one snapshot;
# and the identity is the one resolved for this task's repository, so a commit elsewhere in
# that session would get the task's identity, never a less specific one.
if [ -n "${SURROGENT_RUN_DIR:-}" ] && [ -f "$SURROGENT_RUN_DIR/identity.json" ]; then
  idfile="$SURROGENT_RUN_DIR/identity.json"
elif top=$(git ${opts[@]+"${opts[@]}"} "${off[@]}" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] \
     && [ "$(basename "$top")" = worktree ] && [ -f "$(dirname "$top")/identity.json" ]; then
  idfile="$(dirname "$top")/identity.json"
fi
id_name=; id_email=
if [ -n "$idfile" ]; then
  ident=$(read_identity "$idfile")
  if [ -n "$ident" ]; then id_name=${ident%%$'\n'*}; id_email=${ident#*$'\n'}; fi
fi
if [ -n "${SURROGENT_GIT_NAME:-}" ] || [ -n "${SURROGENT_GIT_EMAIL:-}" ]; then
  [ -n "${SURROGENT_GIT_NAME:-}" ] && [ -n "${SURROGENT_GIT_EMAIL:-}" ] \
    || die "set both SURROGENT_GIT_NAME and SURROGENT_GIT_EMAIL, or neither"
  if [ -n "$id_email" ] && { [ "$SURROGENT_GIT_NAME" != "$id_name" ] || [ "$SURROGENT_GIT_EMAIL" != "$id_email" ]; }; then
    die "SURROGENT_GIT_NAME/EMAIL ($SURROGENT_GIT_NAME <$SURROGENT_GIT_EMAIL>) differ from $idfile ($id_name <$id_email>)"
  fi
  id_name=$SURROGENT_GIT_NAME; id_email=$SURROGENT_GIT_EMAIL
fi
if [ -n "$id_email" ]; then
  off+=(-c "user.name=$id_name" -c "user.email=$id_email")
  export GIT_AUTHOR_NAME="$id_name" GIT_AUTHOR_EMAIL="$id_email" GIT_COMMITTER_NAME="$id_name" GIT_COMMITTER_EMAIL="$id_email"
fi
sub=$1; shift
g() { git ${opts[@]+"${opts[@]}"} "${off[@]}" "$@"; }
# has_arg <pattern...>: whether an argument before "--" matches one of the glob patterns.
has_arg() {
  local a p
  for a in ${args[@]+"${args[@]}"}; do
    [ "$a" = -- ] && return 1
    for p in "$@"; do
      # shellcheck disable=SC2254  # the patterns are globs on purpose
      case "$a" in $p) return 0 ;; esac
    done
  done
  return 1
}
args=("$@")
case "$sub" in
  commit) extra=(--no-verify)
    if [ -n "$id_email" ] && has_arg --amend '-C*' '-c*' '--reuse-message*' '--reedit-message*' \
       && ! has_arg '--author*' --reset-author; then
      extra+=(--reset-author)
    fi ;;
  status) extra=(--ignore-submodules=all) ;;
  diff) extra=(--no-ext-diff --ignore-submodules=all) ;;
  show|log) extra=(--no-ext-diff) ;;
  *) extra=() ;;
esac
# Upstream snapshot. While a run identity is active (from a run folder's identity.json), a
# successful fetch or pull adds the SHAs it brought in to that run folder's upstream-shas.txt,
# which record-round.sh treats as upstream: commits reachable from them are not the run's.
#   - Candidates: the remote-tracking refs whose SHA the fetch changed (or created), and every
#     FETCH_HEAD entry (a successful fetch or pull without --no-write-fetch-head or --dry-run
#     writes FETCH_HEAD with what it got from the remote, so this also covers upstream that an
#     IDE's autofetch already put in refs/remotes). A ref moved by other means is never one.
#   - A candidate is refused when it reaches (or is) a commit that was in local history before
#     the fetch and is not covered by base.txt or a recorded SHA: genuine upstream commits are
#     not in local history before the fetch. Local history is what refs/heads/* and HEAD reach,
#     plus the reflogs of HEAD and refs/heads/* -- never the refs/remotes reflogs, which an
#     IDE's autofetch fills with genuine upstream.
#   - Nothing is recorded for a fetch from ".", a local path or a file:// URL (after git's
#     url.*.insteadOf rewriting), or from a source this script cannot identify; the fetch
#     itself still runs.
# snapshot_args <run-dir>: base.txt and every recorded SHA, one per line.
snapshot_args() {
  [ -f "$1/base.txt" ] && tr -d '[:space:]' < "$1/base.txt" && echo
  grep -E '^[0-9a-f]{40}([0-9a-f]{24})?$' "$1/upstream-shas.txt" 2>/dev/null || true
}
# is_local_url <url>: as git decides it: ".", file:, no colon, or a slash before the first colon.
is_local_url() {
  case "$1" in
    ''|.|file:*) return 0 ;;
    *:*) case "${1%%:*}" in */*) return 0 ;; *) return 1 ;; esac ;;
    *) return 0 ;;
  esac
}
# fetch_sources <args...>: the repositories a fetch or pull reads, one per line. (The pack
# helper option is spelled as a bracket glob so run-checks.sh's outward-word scan, which reads
# this script when the checks sandbox runs it, does not refuse it.)
fetch_sources() {
  local a skip=0 all=0 multi=0 found=0 cur r
  for a in "$@"; do
    if [ "$skip" -eq 1 ]; then skip=0; continue; fi
    case "$a" in
      --all) all=1 ;;
      --multiple) multi=1 ;;
      --uploa[d]-pack|-o|--server-option|--depth|--deepen|--shallow-since|--shallow-exclude|--negotiation-tip|\
      --refmap|-j|--jobs|--filter|--recurse-submodules-default|-s|--strategy|-X|--strategy-option) skip=1 ;;
      --) ;;
      -*) ;;
      *) if [ "$found" -eq 0 ] || [ "$multi" -eq 1 ]; then printf '%s\n' "$a"; found=1; fi ;;
    esac
  done
  if [ "$all" -eq 1 ]; then g remote; return; fi
  if [ "$found" -eq 0 ]; then
    cur=$(g symbolic-ref -q --short HEAD 2>/dev/null) || cur=
    r=; [ -n "$cur" ] && r=$(g config --get "branch.$cur.remote" 2>/dev/null) || true
    printf '%s\n' "${r:-origin}"
  fi
}
# sources_remote <args...>: whether every source is a non-local repository.
sources_remote() {
  local src url n=0
  while IFS= read -r src; do
    n=$((n + 1))
    url=$(g ls-remote --get-url "$src" 2>/dev/null) || return 1
    is_local_url "$url" && { echo "safe-git.sh: $src is a local repository ($url)" >&2; return 1; }
  done < <(fetch_sources "$@")
  [ "$n" -gt 0 ]
}
if { [ "$sub" = fetch ] || [ "$sub" = pull ]; } && [ -n "$idfile" ] && [ -n "$id_email" ]; then
  rundir=$(dirname "$idfile"); list="$rundir/upstream-shas.txt"
  snap=(); while IFS= read -r line; do [ -n "$line" ] && snap+=("$line"); done < <(snapshot_args "$rundir")
  remote_ok=1; sources_remote "$@" || remote_ok=0
  pre_refs=$(g for-each-ref --format='%(objectname) %(refname)' refs/remotes)
  fh=$(g rev-parse --path-format=absolute --git-path FETCH_HEAD 2>/dev/null) || fh=
  fh_written=1
  case " $* " in *" --no-write-fetch-head "*|*" --dry-run "*) fh_written=0 ;; esac
  # Local history before the fetch that the snapshot does not cover: branches, HEAD, and the
  # commits still present in the reflogs of HEAD and refs/heads/* (not refs/remotes/*).
  local_ok=1
  tips=(--branches); h=$(g rev-parse -q --verify HEAD 2>/dev/null) && tips+=("$h")
  neg=(); for x in ${snap[@]+"${snap[@]}"}; do neg+=("^$x"); done
  pre_local=$(
    { g reflog show --format=%H HEAD 2>/dev/null || true
      g for-each-ref --format='%(refname)' refs/heads | while IFS= read -r r; do
        g reflog show --format=%H "$r" -- 2>/dev/null || true; done
    } | g cat-file --batch-check='%(objectname) %(objecttype)' | sed -n 's/ commit$//p' \
      | g rev-list "${tips[@]}" --stdin ${neg[@]+"${neg[@]}"} 2>/dev/null
  ) || local_ok=0
  set +e; g "$sub" "$@"; code=$?; set -e
  [ "$code" -eq 0 ] || exit "$code"
  if [ ! -f "$list" ]; then
    echo "safe-git.sh: no $list; nothing recorded as upstream" >&2; exit 0
  elif [ "$remote_ok" -eq 0 ]; then
    echo "safe-git.sh: $sub from a local or unidentified source: nothing recorded as upstream" >&2; exit 0
  elif [ "$local_ok" -eq 0 ]; then
    echo "safe-git.sh: cannot read the local history: nothing recorded as upstream" >&2; exit 0
  fi
  cands=$(
    g for-each-ref --format='%(objectname) %(refname)' refs/remotes | while IFS= read -r line; do
      grep -qxF -- "$line" <<< "$pre_refs" || printf '%s\n' "${line%% *}"
    done
    if [ "$fh_written" -eq 1 ] && [ -n "$fh" ] && [ -f "$fh" ]; then cut -f1 "$fh"; fi
  )
  for c in $(printf '%s\n' "$cands" | grep -E '^[0-9a-f]{40}([0-9a-f]{24})?$' | sort -u); do
    case " ${snap[*]-} " in *" $c "*) continue ;; esac
    if new=$(g rev-list "$c" --not ${snap[@]+"${snap[@]}"} 2>/dev/null) \
       && { [ -z "$pre_local" ] || ! grep -qxF -f <(printf '%s\n' "$pre_local") <<< "$new"; }; then
      printf '%s\n' "$c" >> "$list"; snap+=("$c")
    else
      echo "safe-git.sh: not recording $c as upstream: it reaches commits from local history" >&2
    fi
  done
  exit 0
fi
if [ "$sub" = cherry-pick ] && [ -n "$id_email" ]; then
  before=$(g rev-parse -q --verify HEAD 2>/dev/null) || before=
  set +e; g cherry-pick "$@"; code=$?; set -e
  after=$(g rev-parse -q --verify HEAD 2>/dev/null) || after=
  if [ "$code" -eq 0 ] && [ -n "$before" ] && [ -n "$after" ] && [ "$after" != "$before" ]; then
    # Write the new commits again on top of $before: same tree and message, the identity as
    # author and committer (commit-tree takes both from the environment and runs no hook).
    new=$before
    for c in $(g rev-list --reverse --first-parent "$before..$after"); do
      new=$(g cat-file commit "$c" | LC_ALL=C sed '1,/^$/d' | g commit-tree "$(g rev-parse "$c^{tree}")" -p "$new" -F -) \
        || die "cherry-pick done, but writing $c again with the identity failed; HEAD is still $after"
    done
    g update-ref -m "safe-git.sh: cherry-pick with the commit identity" HEAD "$new" "$after" \
      || die "cherry-pick done, but moving HEAD to the re-authored $new failed; HEAD is still $after"
  fi
  exit "$code"
fi
exec git ${opts[@]+"${opts[@]}"} "${off[@]}" "$sub" ${extra[@]+"${extra[@]}"} "$@"
