#!/usr/bin/env bash
# Fails if the repository it runs in tracks anything that must stay private:
#   1. a file whose name ends in .local.md
#   2. a secret pattern (API keys, tokens, private keys)
#   3. a term from the private terms list (case-insensitive, whole word)
# Terms file: $SURROGENT_LEAK_TERMS, else ../Surrogent-personal/leak-terms.txt
# relative to the repo root. If absent or empty, only the terms check is skipped,
# unless SURROGENT_REQUIRE_TERMS=1, which makes that an error (exit 1).
#
# Self-match: the secret regexes below are written as bracket expressions
# (for example "ghp_[A-Za-z0-9]{36}"), so this file's own text never matches
# them. No exclusion of this script is needed, and none is made.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
cd "$root"

fail=0
report() { echo "LEAK: $1 [$2]"; fail=1; }

# Tracked regular files (NUL-safe).
files=()
while IFS= read -r -d '' f; do [ -f "$f" ] && files+=("$f"); done < <(git ls-files -z)

# scan <grep flags> <pattern>: prints "file:line" for each match.
# grep exit 1 means no match; any other non-zero status is an error: scan
# returns 2 and callers abort (a plain "exit" here would only end a subshell).
scan() {
  [ "${#files[@]}" -gt 0 ] || return 0
  local out rc=0
  out=$(grep -In "$1" -e "$2" -- "${files[@]}") || rc=$?
  if [ "$rc" -gt 1 ]; then
    echo "ERROR: grep failed (exit $rc) while scanning for: $2" >&2
    return 2
  fi
  [ -n "$out" ] && printf '%s\n' "$out" | cut -d: -f1,2
  return 0
}

# 1. forbidden file names
while IFS= read -r f; do
  case "$f" in *.local.md) report "$f" "file name ends with .local.md" ;; esac
done < <(git ls-files)

# 2. secret patterns: "name|regex"
secret_rules=(
  'Anthropic API key|sk-ant-[A-Za-z0-9_-]{20,}'
  'GitHub personal token|ghp_[A-Za-z0-9]{36}'
  'GitHub fine-grained token|github_pat_[A-Za-z0-9_]{40,}'
  'GitHub OAuth token|gho_[A-Za-z0-9]{36}'
  'GitHub server token|ghs_[A-Za-z0-9]{36}'
  'AWS access key id|AKIA[0-9A-Z]{16}'
  'Private key block|-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'Slack token|xox[abps]-[A-Za-z0-9-]+'
)
for rule in "${secret_rules[@]}"; do
  name=${rule%%|*}; re=${rule#*|}
  hits=$(scan -E "$re") || exit 2
  while IFS= read -r hit; do
    [ -n "$hit" ] && report "$hit" "secret pattern: $name"
  done <<< "$hits"
done

# 3. private terms
terms=${SURROGENT_LEAK_TERMS:-"$root/../Surrogent-personal/leak-terms.txt"}
have_terms=0
if [ -f "$terms" ] && grep -qvE '^[[:space:]]*(#|$)' "$terms"; then have_terms=1; fi
if [ "$have_terms" -eq 1 ]; then
  while IFS= read -r term || [ -n "$term" ]; do
    term=${term%$'\r'}
    case "$term" in ''|'#'*) continue ;; esac
    hits=$(scan -iwF "$term") || exit 2
    while IFS= read -r hit; do
      [ -n "$hit" ] && report "$hit" "term: $term"
    done <<< "$hits"
  done < "$terms"
elif [ "${SURROGENT_REQUIRE_TERMS:-}" = "1" ]; then
  echo "ERROR: SURROGENT_REQUIRE_TERMS=1 but the terms file is missing or empty ($terms)." >&2
  exit 1
else
  echo "NOTICE: terms file missing or empty ($terms); skipping the terms check."
fi

if [ "$fail" -ne 0 ]; then
  echo "leak-check failed."
  exit 1
fi
echo "leak-check passed."
