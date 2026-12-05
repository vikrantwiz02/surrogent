#!/usr/bin/env bash
# ok and bad always return 0, so "A && ok || bad" is a safe if-then-else here.
# shellcheck disable=SC2015
# Tests scripts/leak-check.sh against a throwaway git repo with planted files.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
check="$here/leak-check.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0; failn=0

ok() { echo "ok - $1"; pass=$((pass+1)); }
bad() { echo "FAIL - $1"; failn=$((failn+1)); }

newrepo() {
  rm -rf "$tmp/repo"; mkdir "$tmp/repo"; cd "$tmp/repo"
  git init -q; git config user.email t@example.com; git config user.name t
  echo "# clean file" > clean.md
}
run() { set +e; out=$("$check" 2>&1); code=$?; set -e; }

printf 'zorblax\n# comment\n' > "$tmp/terms.txt"
export SURROGENT_LEAK_TERMS="$tmp/terms.txt"

newrepo; git add -A; run
[ "$code" -eq 0 ] && ok "clean repo passes" || bad "clean repo passes: $out"

newrepo; echo x > notes.local.md; git add -A; run
if [ "$code" -eq 1 ] && echo "$out" | grep -q "notes.local.md"; then ok ".local.md fails"; else bad ".local.md fails: $out"; fi

newrepo; printf 'token=%s%s\n' "ghp_" "$(printf 'a%.0s' $(seq 36))" > cfg.txt; git add -A; run
if [ "$code" -eq 1 ] && echo "$out" | grep -q "cfg.txt:1" && echo "$out" | grep -q "GitHub personal token"; then ok "ghp_ token fails"; else bad "ghp_ token fails: $out"; fi

newrepo; echo "this mentions Zorblax here" > doc.md; git add -A; run
if [ "$code" -eq 1 ] && echo "$out" | grep -q "doc.md:1" && echo "$out" | grep -q "term: zorblax"; then ok "term fails (case-insensitive)"; else bad "term fails: $out"; fi

newrepo; echo "zorblaxes are fine as part of a longer word" > doc.md; git add -A; run
[ "$code" -eq 0 ] && ok "term inside a longer word passes" || bad "whole-word match: $out"

newrepo; echo "zorblax" > untracked.md; git add clean.md; run
[ "$code" -eq 0 ] && ok "untracked files ignored" || bad "untracked files ignored: $out"

newrepo; echo "zorblax" > doc.md; git add -A
SURROGENT_LEAK_TERMS="$tmp/missing.txt" run
if [ "$code" -eq 0 ] && echo "$out" | grep -q "NOTICE"; then ok "missing terms file skips terms check"; else bad "missing terms file: $out"; fi

# Errors must not be reported as a pass: a grep that fails with status 2.
newrepo; echo "hello" > doc.md; git add -A
mkdir "$tmp/shim"; printf '#!/bin/sh\nexit 2\n' > "$tmp/shim/grep"; chmod +x "$tmp/shim/grep"
set +e; out=$(PATH="$tmp/shim:$PATH" "$check" 2>&1); code=$?; set -e
if [ "$code" -eq 2 ] && echo "$out" | grep -q "ERROR: grep failed" && ! echo "$out" | grep -q "passed"; then ok "grep error fails loudly"; else bad "grep error fails loudly: code=$code $out"; fi

# Require mode: missing or empty terms file is an error; present file works.
newrepo; git add -A
SURROGENT_REQUIRE_TERMS=1 SURROGENT_LEAK_TERMS="$tmp/missing.txt" run
if [ "$code" -eq 1 ] && echo "$out" | grep -q "SURROGENT_REQUIRE_TERMS"; then ok "require mode: missing terms fails"; else bad "require missing: $out"; fi
: > "$tmp/empty.txt"
SURROGENT_REQUIRE_TERMS=1 SURROGENT_LEAK_TERMS="$tmp/empty.txt" run
if [ "$code" -eq 1 ] && echo "$out" | grep -q "SURROGENT_REQUIRE_TERMS"; then ok "require mode: empty terms fails"; else bad "require empty: $out"; fi
SURROGENT_REQUIRE_TERMS=1 run
[ "$code" -eq 0 ] && ok "require mode: terms present passes" || bad "require present: $out"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
