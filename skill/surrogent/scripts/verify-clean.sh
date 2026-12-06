#!/usr/bin/env bash
# Usage: verify-clean.sh <repo-dir> <branch> <command...>
# Clones the committed state of <branch> from <repo-dir> into a temp folder, runs the
# command there and prints {"ok":…,"exitCode":…,"logTail":"…"} (see run-checks.sh).
# Uncommitted files in <repo-dir> are not in the clone, so nothing passes only
# because of local leftovers. The temp folder is always removed.
# The clone and the command run through run-checks.sh, so the command gets its
# outward-step tripwire, its credential-free environment with a temp HOME (accident
# prevention only) and its sandbox (see run-checks.sh). The clone runs through
# safe-git.sh, so no hook runs, and inside the sandbox.
# A needs-owner marker run-checks.sh writes is keyed by <repo-dir> (SURROGENT_MARKER_REPO),
# not by the temp clone, unless SURROGENT_RUN_DIR or SURROGENT_MARKER_REPO is already set;
# record-round.sh looks it up from the run's worktree.
# Exits 0 when the command passed, 1 when it (or the clone) failed, 2 on bad usage.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
if [ $# -lt 3 ] || [ ! -d "$1" ]; then
  echo "usage: verify-clean.sh <repo-dir> <branch> <command...>" >&2
  exit 2
fi
repo=$(cd "$1" && pwd -P); branch=$2; shift 2
export SURROGENT_MARKER_REPO="${SURROGENT_MARKER_REPO:-$repo}"

tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

if ! clone=$("$here/run-checks.sh" "$tmp" "$here/safe-git.sh" clone --quiet --branch "$branch" --single-branch "$repo" clone); then
  printf '%s\n' "$clone"
  exit 1
fi
"$here/run-checks.sh" "$tmp/clone" "$@"
