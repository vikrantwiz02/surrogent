#!/usr/bin/env bash
# Fails if the repository it runs in tracks anything that must stay private:
#   1. a file whose name ends in .local.md
#   2. a secret pattern (API keys, tokens, private keys)
#   3. a term from the private terms list (case-insensitive, whole word)
# Terms file: $SURROGENT_LEAK_TERMS, else ../Surrogent-personal/leak-terms.txt
# relative to the repo root. If absent, only the terms check is skipped.
#
# Self-match: the secret regexes below are written as bracket expressions
# (for example "ghp_[A-Za-z0-9]{36}"), so this file's own text never matches
# them. No exclusion of this script is needed, and none is made.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
cd "$root"

fail=0
report() { echo "LEAK: $1 [$2]"; fail=1; }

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
  while IFS= read -r hit; do
    [ -n "$hit" ] && report "${hit%%:*}:$(echo "$hit" | cut -d: -f2)" "secret pattern: $name"
  done < <(git ls-files -z | xargs -0 grep -InE -e "$re" 2>/dev/null | cut -d: -f1,2 || true)
done

# 3. private terms
terms=${SURROGENT_LEAK_TERMS:-"$root/../Surrogent-personal/leak-terms.txt"}
if [ -f "$terms" ]; then
  while IFS= read -r term || [ -n "$term" ]; do
    term=${term%$'\r'}
    case "$term" in ''|'#'*) continue ;; esac
    while IFS= read -r hit; do
      [ -n "$hit" ] && report "$hit" "term: $term"
    done < <(git ls-files -z | xargs -0 grep -InwiF -e "$term" 2>/dev/null | cut -d: -f1,2 || true)
  done < "$terms"
else
  echo "NOTICE: terms file not found ($terms); skipping the terms check."
fi

if [ "$fail" -ne 0 ]; then
  echo "leak-check failed."
  exit 1
fi
echo "leak-check passed."
