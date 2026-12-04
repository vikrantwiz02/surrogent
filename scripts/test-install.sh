#!/usr/bin/env bash
# ok and bad always return 0, so "A && ok || bad" is a safe if-then-else here.
# shellcheck disable=SC2015
# Tests install.sh with a throwaway HOME, with and without an overlay.
# Never touches the real ~/.claude or ~/.surrogent.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
public=$(cd "$here/.." && pwd -P)
installer="$public/install.sh"
real_home=$HOME

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)
case "$tmp" in "$real_home"|"$real_home/.claude"*|"$real_home/.surrogent"*)
  echo "refusing: temp dir $tmp overlaps the real home" >&2; exit 2 ;;
esac

pass=0; failn=0
ok() { echo "ok - $1"; pass=$((pass+1)); }
bad() { echo "FAIL - $1"; failn=$((failn+1)); }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

# A PATH with node and pnpm but no claude, so the claude check is really skipped.
toolbin="$tmp/toolbin"; mkdir -p "$toolbin"
for t in node pnpm; do
  real=$(command -v "$t") || { echo "test needs $t on PATH" >&2; exit 2; }
  printf '#!/bin/sh\nexec %q "$@"\n' "$real" > "$toolbin/$t"; chmod +x "$toolbin/$t"
done
basepath="/usr/bin:/bin:/usr/sbin:/sbin"
toolpath="$toolbin:$basepath"

newhome() { local h; h=$(mktemp -d "$tmp/home.XXXXXX"); [ "$h" != "$real_home" ] || exit 2; printf '%s' "$h"; }

# Keep the pnpm store location (PNPM_HOME) so the build does not download again.
keep=(TMPDIR="${TMPDIR:-/tmp}")
[ -n "${PNPM_HOME:-}" ] && keep+=(PNPM_HOME="$PNPM_HOME")

# run_install <home> [args...]: runs the installer; sets $code and $out.
run_install() {
  local h=$1; shift
  set +e
  out=$(env -i "${keep[@]}" HOME="$h" PATH="$toolpath" SURROGENT_SKIP_CLAUDE_CHECK=1 \
    bash "$installer" "$@" 2>&1)
  code=$?
  set -e
}

link_to() { [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]; }

# snapshot <home>: type, link target and content hash of everything Surrogent owns.
snapshot() {
  local h=$1
  (cd "$h" && find .surrogent .claude -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r p; do
    if [ -L "$p" ]; then echo "L $p -> $(readlink "$p")"
    elif [ -d "$p" ]; then echo "D $p"
    else echo "F $p $(cksum < "$p")"; fi
  done)
}

brain_ok() { env -i HOME="$1" PATH="$toolpath" "$1/.surrogent/bin/surrogent-brain" "${@:2}" >/dev/null 2>&1; }
brain_out() { env -i HOME="$1" PATH="$toolpath" "$1/.surrogent/bin/surrogent-brain" "${@:2}" 2>&1; }

# Overlay fixture: config.yaml, lessons/, profiles/.
overlay="$tmp/overlay"
mkdir -p "$overlay/lessons" "$overlay/profiles/_personal"
echo "- prefer short commits" > "$overlay/profiles/_personal/rules.md"
cat > "$overlay/config.yaml" <<'EOF'
attribution: none
profileDirs:
  - ~/.surrogent/public/profiles
  - ~/.surrogent/personal/profiles
roles:
  planner: { model: m1, effort: high }
  worker: { model: m1, effort: high }
  grader: { model: m1, effort: high }
  reviewer2: { model: m2, effort: high }
  lessons: { model: m3, effort: medium }
limits:
  maxRounds: 5
  plateauRounds: 2
EOF

# --- 1. prerequisites: missing tools are named, nothing is installed ---
h=$(newhome)
set +e; out=$(env -i HOME="$h" PATH="$basepath" bash "$installer" 2>&1); code=$?; set -e
if [ "$code" -ne 0 ] && echo "$out" | grep -qi "node" && echo "$out" | grep -qi "pnpm" && echo "$out" | grep -qi "claude"; then
  ok "missing node, pnpm and claude are each reported"
else bad "missing tools reported (exit $code): $out"; fi
check "nothing installed when prerequisites are missing" test ! -e "$h/.surrogent" -a ! -e "$h/.claude"

h=$(newhome)
set +e; out=$(env -i HOME="$h" PATH="$toolpath" bash "$installer" 2>&1); code=$?; set -e
if [ "$code" -ne 0 ] && echo "$out" | grep -qi "claude" && ! echo "$out" | grep -qi "missing.*node"; then
  ok "claude is required without SURROGENT_SKIP_CLAUDE_CHECK"
else bad "claude check (exit $code): $out"; fi

oldnode="$tmp/oldnode"; mkdir -p "$oldnode"
printf '#!/bin/sh\necho v18.19.0\n' > "$oldnode/node"; chmod +x "$oldnode/node"
cp "$toolbin/pnpm" "$oldnode/pnpm"
h=$(newhome)
set +e; out=$(env -i HOME="$h" PATH="$oldnode:$basepath" SURROGENT_SKIP_CLAUDE_CHECK=1 bash "$installer" 2>&1); code=$?; set -e
if [ "$code" -ne 0 ] && echo "$out" | grep -q "20"; then ok "node older than 20 is rejected"
else bad "old node (exit $code): $out"; fi

set +e; out=$(bash "$installer" --bogus 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "unknown argument exits 2" || bad "unknown argument (exit $code): $out"

# --- 2. install without an overlay ---
h=$(newhome)
run_install "$h"
if [ "$code" -eq 0 ]; then ok "install without overlay succeeds"; else bad "install without overlay (exit $code): $out"; fi
check "public link" link_to "$h/.surrogent/public" "$public"
check "skill link" link_to "$h/.claude/skills/surrogent" "$public/skill/surrogent"
check "config link to public config" link_to "$h/.surrogent/config.yaml" "$public/config/config.yaml"
check "lessons is a real directory" test -d "$h/.surrogent/lessons" -a ! -L "$h/.surrogent/lessons"
check "no personal link" test ! -e "$h/.surrogent/personal"
check "wrapper is executable" test -x "$h/.surrogent/bin/surrogent-brain"
check "wrapper sets SURROGENT_HOME" grep -q "SURROGENT_HOME=$public" "$h/.surrogent/bin/surrogent-brain"
check "surrogent-brain config exits 0" brain_ok "$h" config
check "config is the public default (attribution ask)" grep -q '"attribution": "ask"' <<< "$(brain_out "$h" config)"
check "surrogent-brain rules exits 0" brain_ok "$h" rules --folder /tmp/x
check "skill file reachable through the link" test -f "$h/.claude/skills/surrogent/SKILL.md"

before=$(snapshot "$h")
run_install "$h"
[ "$code" -eq 0 ] && ok "second install succeeds" || bad "second install (exit $code): $out"
after=$(snapshot "$h")
[ "$before" = "$after" ] && ok "second install changes nothing" || bad "second install changed: $(diff <(echo "$before") <(echo "$after") || true)"
! grep -q "ANTHROPIC_API_KEY is set" <<< "$out" && ok "no API key notice without ANTHROPIC_API_KEY" || bad "unexpected notice: $out"

# The one-time notice when ANTHROPIC_API_KEY is in the environment (a fake value).
fakekey=fake-install-test-value-3c1d9
run_with_key() {
  set +e
  out=$(env -i "${keep[@]}" HOME="$h" PATH="$toolpath" SURROGENT_SKIP_CLAUDE_CHECK=1 ANTHROPIC_API_KEY="$fakekey" \
    bash "$installer" 2>&1)
  code=$?
  set -e
}
run_with_key
[ "$code" -eq 0 ] && grep -q "ANTHROPIC_API_KEY is set" <<< "$out" && grep -q "apiKeyHelper" <<< "$out" \
  && grep -q "security find-generic-password" <<< "$out" && ok "API key notice explains Keychain and apiKeyHelper" \
  || bad "API key notice (exit $code): $out"
! grep -qF "$fakekey" <<< "$out" && ok "API key notice never prints the key" || bad "notice printed the key"
run_with_key
[ "$code" -eq 0 ] && ! grep -q "ANTHROPIC_API_KEY is set" <<< "$out" && ok "API key notice is shown only once" \
  || bad "notice repeated (exit $code): $out"

# --- 3. install with an overlay ---
h=$(newhome)
run_install "$h" --overlay "$overlay"
[ "$code" -eq 0 ] && ok "install with overlay succeeds" || bad "install with overlay (exit $code): $out"
check "public link (overlay)" link_to "$h/.surrogent/public" "$public"
check "personal link" link_to "$h/.surrogent/personal" "$overlay"
check "config link to overlay config" link_to "$h/.surrogent/config.yaml" "$overlay/config.yaml"
check "lessons link to overlay lessons" link_to "$h/.surrogent/lessons" "$overlay/lessons"
check "skill link (overlay)" link_to "$h/.claude/skills/surrogent" "$public/skill/surrogent"
cfg=$(brain_out "$h" config)
check "overlay config is used (attribution none)" grep -q '"attribution": "none"' <<< "$cfg"
check "overlay profile dir resolves" grep -q "$h/.surrogent/personal/profiles" <<< "$cfg"
check "rules include overlay personal rules" grep -q "prefer short commits" <<< "$(brain_out "$h" rules --folder /tmp/x)"

before=$(snapshot "$h")
run_install "$h" --overlay "$overlay"
after=$(snapshot "$h")
[ "$code" -eq 0 ] && [ "$before" = "$after" ] && ok "second overlay install changes nothing" \
  || bad "second overlay install (exit $code): $(diff <(echo "$before") <(echo "$after") || true)"

# Re-running the public installer alone keeps the linked overlay.
run_install "$h"
after=$(snapshot "$h")
[ "$code" -eq 0 ] && [ "$before" = "$after" ] && ok "public install alone keeps the existing overlay" \
  || bad "public install alone after overlay (exit $code): $(diff <(echo "$before") <(echo "$after") || true)"

# --- 4. an existing real skill folder is moved aside, not deleted ---
h=$(newhome)
mkdir -p "$h/.claude/skills/surrogent"; echo mine > "$h/.claude/skills/surrogent/keep.txt"
run_install "$h"
[ "$code" -eq 0 ] && ok "install over a real skill folder succeeds" || bad "install over real folder (exit $code): $out"
check "skill link replaces the folder" link_to "$h/.claude/skills/surrogent" "$public/skill/surrogent"
bak=$(find "$h/.claude/skills" -maxdepth 1 -name 'surrogent.bak-*' -print | head -n 1)
if [ -n "$bak" ] && [ -f "$bak/keep.txt" ] && [ "$(cat "$bak/keep.txt")" = mine ] \
  && [[ "$(basename "$bak")" =~ ^surrogent\.bak-[0-9]{8}-[0-9]{6}$ ]]; then
  ok "old folder kept as surrogent.bak-<timestamp>"
else bad "backup missing or misnamed: ${bak:-none}"; fi

# --- 5. an existing symlink is replaced, with no backup ---
h=$(newhome)
mkdir -p "$h/.claude/skills"; ln -s "$tmp/elsewhere" "$h/.claude/skills/surrogent"
run_install "$h"
check "stale skill symlink replaced" link_to "$h/.claude/skills/surrogent" "$public/skill/surrogent"
check "no backup made for a symlink" test -z "$(find "$h/.claude/skills" -maxdepth 1 -name 'surrogent.bak-*' -print)"

# --- 6. a bad overlay is rejected ---
h=$(newhome)
mkdir -p "$tmp/emptyoverlay"
run_install "$h" --overlay "$tmp/emptyoverlay"
[ "$code" -ne 0 ] && echo "$out" | grep -q "config.yaml" && ok "overlay without config.yaml is rejected" \
  || bad "bad overlay (exit $code): $out"
run_install "$h" --overlay "$tmp/does-not-exist"
[ "$code" -ne 0 ] && ok "missing overlay folder is rejected" || bad "missing overlay (exit $code): $out"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
