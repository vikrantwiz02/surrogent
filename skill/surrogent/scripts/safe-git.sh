#!/usr/bin/env bash
# Usage: safe-git.sh [git options] <subcommand> [args...]
# Runs git with the target repository's hooks and fsmonitor turned off:
#   git [git options] -c core.hooksPath=/dev/null -c core.fsmonitor=false <subcommand> [args...]
# and adds --no-verify right after "commit".
#
# Hooks and core.fsmonitor are code from the project (a husky hook runs lint-staged and
# npm scripts from the work tree; core.fsmonitor is a command), and the project's code
# runs only inside run-checks.sh's sandbox. The skill runs every git command in the
# target repository through this wrapper; the project's hook commands run as part of
# checks.sh instead.
#
# The two -c options go last, just before the subcommand, so they win over any -c given
# earlier on the same command line. Git passes them on to the git processes it starts
# (submodules included). The exit code is git's.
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

off=(-c core.hooksPath=/dev/null -c core.fsmonitor=false)
if [ $# -eq 0 ]; then
  exec git ${opts[@]+"${opts[@]}"} "${off[@]}"
fi
sub=$1; shift
if [ "$sub" = commit ]; then
  exec git ${opts[@]+"${opts[@]}"} "${off[@]}" commit --no-verify "$@"
fi
exec git ${opts[@]+"${opts[@]}"} "${off[@]}" "$sub" "$@"
