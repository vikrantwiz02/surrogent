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
# every commit it makes has that author and committer, whatever the repository's config, an
# earlier -c or the environment say (only an explicit --author can still change the author;
# record-round.sh catches that). The identity comes from, in this order:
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
case "$sub" in
  commit) extra=(--no-verify) ;;
  status) extra=(--ignore-submodules=all) ;;
  diff) extra=(--no-ext-diff --ignore-submodules=all) ;;
  show|log) extra=(--no-ext-diff) ;;
  *) extra=() ;;
esac
exec git ${opts[@]+"${opts[@]}"} "${off[@]}" "$sub" ${extra[@]+"${extra[@]}"} "$@"
