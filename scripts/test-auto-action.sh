#!/usr/bin/env bash
# ok and bad always return 0, so "A && ok || bad" is a safe if-then-else here.
# shellcheck disable=SC2015
# Tests skill/surrogent/scripts/auto-action.sh, the only way SKILL.md step 8 acts without the
# owner's yes, against a stub gh and a stub git on PATH. The stub git sends every
# https://github.com/... argument to a local bare repository instead, so nothing reaches the
# network; it also logs the URL it was given. HOME is a throwaway folder.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
public=$(cd "$here/.." && pwd -P)
scripts="$public/skill/surrogent/scripts"
aa="$scripts/auto-action.sh"
cli="$public/packages/brain/dist/cli.js"
[ -f "$cli" ] || { echo "build the brain first: pnpm -r build" >&2; exit 2; }
unset GH_TOKEN GITHUB_TOKEN SURROGENT_MODE SURROGENT_UNATTENDED SURROGENT_RUN_DIR SURROGENT_CONFIG \
  SURROGENT_GIT_NAME SURROGENT_GIT_EMAIL

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)
pass=0; failn=0
ok() { echo "ok - $1"; pass=$((pass+1)); }
bad() { echo "FAIL - $1"; failn=$((failn+1)); }

export HOME="$tmp/home"; mkdir -p "$HOME"
real_git=$(command -v git)
bin="$tmp/bin"; mkdir -p "$bin"
export GH_STUB_LOG="$tmp/gh.log" GIT_STUB_LOG="$tmp/git-urls.log" GIT_STUB_BARE="$tmp/fork.git"
export GH_STUB_LOGIN=me-dev
: > "$GH_STUB_LOG"; : > "$GIT_STUB_LOG"
cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
# One line per call: the arguments joined with " | ".
( IFS='|'; printf '%s\n' "$*" ) >> "$GH_STUB_LOG"
case "$1 $2" in
  "api user") echo "$GH_STUB_LOGIN" ;;
  "repo view") echo "${GH_STUB_DEFAULT:-main}" ;;
  "pr create") echo "https://github.com/$GH_STUB_LOGIN/proj/pull/1" ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 1 ;;
esac
EOF
cat > "$bin/git" <<EOF
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case "\$a" in https://github.com/*) echo "\$a" >> "\$GIT_STUB_LOG"; a=\$GIT_STUB_BARE ;; esac
  args+=("\$a")
done
exec "$real_git" "\${args[@]}"
EOF
chmod +x "$bin/gh" "$bin/git"
export PATH="$bin:$PATH"

brain="$tmp/brain"
printf '#!/bin/sh\nexec node %q "$@"\n' "$cli" > "$brain"; chmod +x "$brain"
export SURROGENT_BRAIN="$brain"

# Profiles: a program "prog" capped at review (named with --use prog).
prof="$tmp/profiles"
mkdir -p "$prof/_safety" "$prof/prog"
echo S > "$prof/_safety/rules.md"
printf 'layer: program\nrepos: []\nautonomy_cap: review\n' > "$prof/prog/match.yaml"
echo R > "$prof/prog/rules.md"
cfg="$tmp/config.yaml"
# setcfg <level>: the config default the brain recomputes from.
setcfg() {
  cat > "$cfg" <<EOF
attribution: ask
autonomy:
  default: $1
profileDirs:
  - $prof
roles:
  planner: { model: m, effort: e }
  worker: { model: m, effort: e }
  grader: { model: m, effort: e }
  reviewer2: { model: m, effort: e }
  lessons: { model: m, effort: e }
limits:
  maxRounds: 5
  plateauRounds: 2
EOF
}
export SURROGENT_CONFIG="$cfg"

# The owner's checkout and a run with a worktree on branch surrogent/x, one commit ahead.
src="$tmp/src"
git init -q "$src"
git -C "$src" config user.email t@example.com; git -C "$src" config user.name t
echo base > "$src/a.txt"; git -C "$src" add a.txt; git -C "$src" commit -qm base
# mkrun <name> <commit message>: prints the run folder.
mkrun() {
  local run="$tmp/$1"
  mkdir -p "$run"
  git -C "$src" rev-parse HEAD > "$run/base.txt"
  git -C "$src" worktree add -q -b "surrogent/$1" "$run/worktree" "$(cat "$run/base.txt")"
  echo "surrogent/$1" > "$run/branch.txt"
  echo null > "$run/identity.json"
  echo "$1" > "$run/worktree/$1.txt"
  git -C "$run/worktree" add "$1.txt"
  git -C "$run/worktree" -c user.email=t@example.com -c user.name=t commit -qm "$2"
  echo "$run"
}
auto() { printf '{"level":"%s","source":"config","cap":null,"capSource":null}\n' "$2" > "$1/autonomy.json"; }
newbare() { rm -rf "$GIT_STUB_BARE"; git init -q --bare "$GIT_STUB_BARE"; }
remote_ref() { "$real_git" -C "$GIT_STUB_BARE" rev-parse --verify --quiet "$1" || true; }
url=https://github.com/Me-Dev/fork

run=$(mkrun r1 "Fix the parser")
head=$(git -C "$run/worktree" rev-parse HEAD)
sel=(--folder "$tmp/src")

# --- push: allowed to the owner's own fork (owner compared case-insensitively) ---
setcfg review; auto "$run" review; newbare
set +e; out=$("$aa" push "$run" "${sel[@]}" -- "$run/worktree" "$url" feature-x 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(remote_ref refs/heads/feature-x)" = "$head" ] && [ "$(tail -n 1 "$GIT_STUB_LOG")" = "$url" ] \
  && grep -q '^## auto (autonomy=review): push' "$run/actions.md" && grep -qF 'refs/heads/surrogent/r1:refs/heads/feature-x' "$run/actions.md" \
  && ok "push: the run's branch goes to the owner's fork, logged as auto (autonomy=review)" || bad "push allowed (exit $code): $out"
! "$real_git" -C "$GIT_STUB_BARE" for-each-ref --format='%(refname)' | grep -qv '^refs/heads/feature-x$' \
  && ok "push: only that one branch reaches the remote" || bad "push: other refs: $("$real_git" -C "$GIT_STUB_BARE" for-each-ref)"
"$aa" push "$run" "${sel[@]}" -- "$run/worktree" "$url.git" feature-y > /dev/null 2>&1 && [ "$(remote_ref refs/heads/feature-y)" = "$head" ] \
  && ok "push: a .git URL works too" || bad "push .git URL"

# refused_push <label> <args after --...>: exit 3, nothing new on the remote, the refusal logged.
refused_push() {
  local label=$1 before after code out; shift
  newbare; before=$(wc -l < "$run/actions.md")
  set +e; out=$("$aa" push "$run" "${sel[@]}" -- "$@" 2>&1); code=$?; set -e
  after=$("$real_git" -C "$GIT_STUB_BARE" for-each-ref --format='%(refname)')
  if [ "$code" -eq 3 ] && [ -z "$after" ] && grep -q 'refused' <<< "$out" \
     && [ "$(wc -l < "$run/actions.md")" -gt "$before" ] && tail -n 5 "$run/actions.md" | grep -q 'refused'; then
    ok "push refused: $label ($(grep -o 'refused: .*' <<< "$out" | head -n 1))"
  else bad "push not refused: $label (exit $code, refs: $after): $out"; fi
}
refused_push "a tag as the remote branch (refs/tags/v1)" "$run/worktree" "$url" refs/tags/v1
refused_push "a refs/ path" "$run/worktree" "$url" refs/heads/x
refused_push "deleting a branch (:x)" "$run/worktree" "$url" :x
refused_push "a forced refspec (+x)" "$run/worktree" "$url" +x
refused_push "an empty remote branch" "$run/worktree" "$url" ""
refused_push "a branch name with .." "$run/worktree" "$url" a..b
refused_push "--mirror as an extra argument" "$run/worktree" "$url" feature-x --mirror
refused_push "--tags as an extra argument" "$run/worktree" "$url" feature-x --tags
refused_push "an extra refspec" "$run/worktree" "$url" feature-x HEAD:other
refused_push "--force as the branch" "$run/worktree" "$url" --force
refused_push "the default branch" "$run/worktree" "$url" main
refused_push "the default branch in another case" "$run/worktree" "$url" Main
GH_STUB_DEFAULT=develop refused_push "the default branch when it is not main" "$run/worktree" "$url" develop
refused_push "a repository of another owner" "$run/worktree" https://github.com/other/fork feature-x
refused_push "a non-GitHub URL" "$run/worktree" https://gitlab.com/Me-Dev/fork feature-x
refused_push "an ssh URL" "$run/worktree" git@github.com:Me-Dev/fork.git feature-x
refused_push "a look-alike host" "$run/worktree" https://github.com.example.net/Me-Dev/fork feature-x
refused_push "http instead of https" "$run/worktree" http://github.com/Me-Dev/fork feature-x
refused_push "a URL with a path after the repository" "$run/worktree" https://github.com/Me-Dev/fork/extra feature-x
refused_push "a bare remote name" "$run/worktree" origin feature-x
refused_push "a local path" "$run/worktree" "$GIT_STUB_BARE" feature-x
refused_push "a worktree other than the run's" "$src" "$url" feature-x
"$real_git" -C "$run/worktree" config url."https://github.com/other/".pushInsteadOf "https://github.com/Me-Dev/"
refused_push "a pushInsteadOf that would redirect the URL" "$run/worktree" "$url" feature-x
"$real_git" -C "$run/worktree" config --unset url."https://github.com/other/".pushInsteadOf
"$real_git" -C "$src" config url."https://github.com/other/".insteadOf "https://github.com/Me-Dev/"
refused_push "an insteadOf that would redirect the URL" "$run/worktree" "$url" feature-x
"$real_git" -C "$src" config --unset url."https://github.com/other/".insteadOf

# The level: recomputed by the brain, the lower of that and autonomy.json wins.
setcfg ask; auto "$run" trusted
refused_push "autonomy.json raised to trusted while the recomputed level is ask" "$run/worktree" "$url" feature-x
setcfg trusted; rm -f "$run/autonomy.json"
refused_push "a missing autonomy.json counts as ask" "$run/worktree" "$url" feature-x
echo '{not json' > "$run/autonomy.json"
refused_push "an unparseable autonomy.json counts as ask" "$run/worktree" "$url" feature-x
auto "$run" yolo
refused_push "an unknown level in autonomy.json counts as ask" "$run/worktree" "$url" feature-x
setcfg review; auto "$run" review
sel=(--folder "$tmp/src" --config "$tmp/evil.yaml")
refused_push "SEL with --config (only --repo, --folder and --use)" "$run/worktree" "$url" feature-x
sel=(--folder "$tmp/src")
SURROGENT_MODE=backtest refused_push "backtest mode" "$run/worktree" "$url" feature-x
SURROGENT_UNATTENDED=1 refused_push "an unattended run" "$run/worktree" "$url" feature-x

# Commit messages that would notify someone outside the owner's repositories.
for m in "Fix the parser, thanks @someone" "Fixes other-org/proj#12" "See https://github.com/other-org/proj/issues/3"; do
  n=$((${n:-1} + 1)); r=$(mkrun "m$n" "$m"); auto "$r" review
  newbare
  set +e; out=$("$aa" push "$r" "${sel[@]}" -- "$r/worktree" "$url" feature-x 2>&1); code=$?; set -e
  [ "$code" -eq 3 ] && [ -z "$("$real_git" -C "$GIT_STUB_BARE" for-each-ref)" ] \
    && ok "push refused: a commit message with \"$m\"" || bad "push with commit message \"$m\" (exit $code): $out"
done
r=$(mkrun m9 "$(printf 'Fix the parser\n\nSigned-off-by: T Dev <t@example.com>')"); auto "$r" review; newbare
"$aa" push "$r" "${sel[@]}" -- "$r/worktree" "$url" feature-x > /dev/null 2>&1 \
  && ok "push: an email address in a commit message is not a mention" || bad "push with an email in a commit message"

# --- draft-pr ---
body="$tmp/body.md"
printf 'Fixes #3.\n\nSee https://github.com/Me-Dev/proj/pull/2.\n' > "$body"
setcfg trusted; auto "$run" trusted
: > "$GH_STUB_LOG"
set +e; out=$("$aa" draft-pr "$run" "${sel[@]}" -- Me-Dev/proj me-dev:feature-x main "Fix the parser" "$body" 2>&1); code=$?; set -e
want="pr|create|--draft|--repo=Me-Dev/proj|--head=me-dev:feature-x|--base=main|--title=Fix the parser|--body-file=$body"
[ "$code" -eq 0 ] && grep -qxF "$want" "$GH_STUB_LOG" && grep -q '^## auto (autonomy=trusted): draft-pr' "$run/actions.md" \
  && grep -q 'pull/1' "$run/actions.md" \
  && ok "draft-pr: a draft PR into the owner's repository, exactly those flags, logged" || bad "draft-pr allowed (exit $code): $out; gh: $(cat "$GH_STUB_LOG")"

# refused_pr <label> <args after --...>: exit 3, gh pr create never called, the refusal logged.
refused_pr() {
  local label=$1 code out; shift
  : > "$GH_STUB_LOG"
  set +e; out=$("$aa" draft-pr "$run" "${sel[@]}" -- "$@" 2>&1); code=$?; set -e
  if [ "$code" -eq 3 ] && ! grep -q '^pr|create' "$GH_STUB_LOG" && tail -n 5 "$run/actions.md" | grep -q 'refused'; then
    ok "draft-pr refused: $label ($(grep -o 'refused: .*' <<< "$out" | head -n 1))"
  else bad "draft-pr not refused: $label (exit $code): $out; gh: $(cat "$GH_STUB_LOG")"; fi
}
refused_pr "a base repository of another owner" other-org/proj me-dev:feature-x main "Fix" "$body"
refused_pr "a head of another owner" Me-Dev/proj other:feature-x main "Fix" "$body"
refused_pr "an @mention in the title" Me-Dev/proj feature-x main "Fix, cc @someone" "$body"
printf 'Thanks @someone.\n' > "$tmp/b-mention.md"
refused_pr "an @mention in the body" Me-Dev/proj feature-x main "Fix" "$tmp/b-mention.md"
printf 'Fixes other-org/proj#12.\n' > "$tmp/b-xref.md"
refused_pr "a cross-repository reference in the body" Me-Dev/proj feature-x main "Fix" "$tmp/b-xref.md"
refused_pr "a cross-repository reference in the title" Me-Dev/proj feature-x main "Fix other-org/proj#12" "$body"
printf 'See https://github.com/other-org/proj/issues/3.\n' > "$tmp/b-url.md"
refused_pr "a link to a repository the owner does not own" Me-Dev/proj feature-x main "Fix" "$tmp/b-url.md"
refused_pr "an extra flag after the body file" Me-Dev/proj feature-x main "Fix" "$body" --label=bug
refused_pr "a flag as the title" Me-Dev/proj feature-x main "--label=bug" "$body"
refused_pr "a flag as the head" Me-Dev/proj --reviewer=other main "Fix" "$body"
refused_pr "a flag as the base branch" Me-Dev/proj feature-x --assignee=other "Fix" "$body"
refused_pr "a missing body file" Me-Dev/proj feature-x main "Fix" "$tmp/nope.md"
refused_pr "too few arguments" Me-Dev/proj feature-x main "Fix"
setcfg review; auto "$run" review
refused_pr "the review level" Me-Dev/proj feature-x main "Fix" "$body"
setcfg review; auto "$run" trusted
refused_pr "autonomy.json raised to trusted while the recomputed level is review" Me-Dev/proj feature-x main "Fix" "$body"
setcfg trusted; auto "$run" trusted; sel=(--folder "$tmp/src" --use prog)
refused_pr "a program cap of review (--use prog)" Me-Dev/proj feature-x main "Fix" "$body"
sel=(--folder "$tmp/src")
setcfg trusted; rm -f "$run/autonomy.json"
refused_pr "a missing autonomy.json counts as ask" Me-Dev/proj feature-x main "Fix" "$body"

# --- usage ---
set +e; "$aa" push > /dev/null 2>&1; c1=$?; "$aa" merge "$run" -- x > /dev/null 2>&1; c2=$?
"$aa" push "$run" "${sel[@]}" "$run/worktree" "$url" feature-x > /dev/null 2>&1; c3=$?; set -e
[ "$c1" -eq 2 ] && [ "$c2" -eq 2 ] && [ "$c3" -eq 2 ] && ok "usage errors exit 2 (no arguments, unknown action, no --)" \
  || bad "usage exits: $c1 $c2 $c3"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
