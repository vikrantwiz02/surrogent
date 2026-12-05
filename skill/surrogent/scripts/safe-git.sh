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
sub=$1; shift
case "$sub" in
  commit) extra=(--no-verify) ;;
  status) extra=(--ignore-submodules=all) ;;
  diff) extra=(--no-ext-diff --ignore-submodules=all) ;;
  show|log) extra=(--no-ext-diff) ;;
  *) extra=() ;;
esac
exec git ${opts[@]+"${opts[@]}"} "${off[@]}" "$sub" ${extra[@]+"${extra[@]}"} "$@"
