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
# successful fetch or pull adds the SHAs it brought in (every remote-tracking ref, and
# FETCH_HEAD) to that run folder's upstream-shas.txt, which record-round.sh treats as upstream:
# commits reachable from them are not the run's. A SHA that reaches one of the run's own
# commits (reachable from HEAD before the command and not from base.txt or a recorded SHA, as
# after `fetch . HEAD:refs/remotes/x/y` or fetching the pushed branch back) is not added.
record_upstream() { # <run-dir> <HEAD before the command, or empty>
  local list="$1/upstream-shas.txt" pre=$2 snap=() line s mb out ok
  [ -f "$list" ] || { echo "safe-git.sh: no $list; the fetched SHAs are not recorded as upstream" >&2; return 0; }
  [ -f "$1/base.txt" ] && snap+=("$(tr -d '[:space:]' < "$1/base.txt")")
  while IFS= read -r line; do case "$line" in ''|*[!0-9a-f]*) ;; *) snap+=("$line") ;; esac; done < "$list"
  for s in $(g for-each-ref --format='%(objectname)' refs/remotes) $(g rev-parse -q --verify 'FETCH_HEAD^{commit}' 2>/dev/null || true); do
    case " ${snap[*]-} " in *" $s "*) continue ;; esac
    ok=1
    if [ -n "$pre" ]; then
      for mb in $(g merge-base --all "$s" "$pre" 2>/dev/null || true); do
        out=$(g rev-list -n 1 "$mb" --not ${snap[@]+"${snap[@]}"} 2>/dev/null) || { ok=0; break; }
        [ -z "$out" ] || { ok=0; break; }
      done
    fi
    if [ "$ok" -eq 1 ]; then printf '%s\n' "$s" >> "$list"; snap+=("$s")
    else echo "safe-git.sh: not recording $s as upstream: it reaches this run's own commits" >&2; fi
  done
}
if { [ "$sub" = fetch ] || [ "$sub" = pull ]; } && [ -n "$idfile" ] && [ -n "$id_email" ]; then
  pre_head=$(g rev-parse -q --verify HEAD 2>/dev/null) || pre_head=
  set +e; g "$sub" "$@"; code=$?; set -e
  [ "$code" -ne 0 ] || record_upstream "$(dirname "$idfile")" "$pre_head"
  exit "$code"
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
