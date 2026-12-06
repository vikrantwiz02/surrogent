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
  SURROGENT_GIT_NAME SURROGENT_GIT_EMAIL GH_STUB_REDIRECT GH_STUB_DEFAULT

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
# The stub gh: `api user` prints the login; `repo view <r>` prints the repository's JSON, where
# GH_STUB_REDIRECT="<from>=<to>" makes <from> resolve to <to> (a renamed or moved repository).
cat > "$bin/gh" <<'STUB'
#!/usr/bin/env bash
( IFS='|'; printf '%s\n' "$*" ) >> "$GH_STUB_LOG"
# auto-action.sh must pin every gh call to github.com, without an enterprise token.
if [ "${GH_HOST:-}" != github.com ] || [ -n "${GH_ENTERPRISE_TOKEN:-}${GITHUB_ENTERPRISE_TOKEN:-}" ]; then
  echo "stub gh: GH_HOST=${GH_HOST:-} with an enterprise token set: ${GH_ENTERPRISE_TOKEN:+yes}${GITHUB_ENTERPRISE_TOKEN:+yes}" >&2; exit 97
fi
case "$1 $2" in
  "api user") echo "$GH_STUB_LOGIN" ;;
  "repo view")
    nwo=$3
    [ -n "${GH_STUB_REDIRECT:-}" ] && [ "$nwo" = "${GH_STUB_REDIRECT%%=*}" ] && nwo=${GH_STUB_REDIRECT#*=}
    printf '{"owner":{"login":"%s"},"nameWithOwner":"%s","defaultBranchRef":{"name":"%s"}}\n' \
      "${nwo%%/*}" "$nwo" "${GH_STUB_DEFAULT:-main}" ;;
  "pr create") echo "https://github.com/$GH_STUB_LOGIN/proj/pull/1" ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 1 ;;
esac
STUB
cat > "$bin/git" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  [ "\$a" = push ] || continue
  # A push from auto-action.sh must never prompt for credentials.
  [ "\${GIT_TERMINAL_PROMPT:-}" = 0 ] || { echo "stub git: push without GIT_TERMINAL_PROMPT=0" >&2; exit 98; }
  if [ -n "\${GIT_STUB_AUTH_FAIL:-}" ]; then
    echo "fatal: could not read Username for 'https://github.com': terminal prompts disabled" >&2; exit 128
  fi
  if [ -n "\${GIT_STUB_PUSH_FAIL:-}" ]; then
    echo "error: failed to push some refs (stub)" >&2; exit 1
  fi
done
args=()
for a in "\$@"; do
  case "\$a" in https://github.com/*) echo "\$a" >> "\$GIT_STUB_LOG"; a=\$GIT_STUB_BARE ;; esac
  args+=("\$a")
done
exec "$real_git" "\${args[@]}"
STUB
chmod +x "$bin/gh" "$bin/git"
export PATH="$bin:$PATH"
# An enterprise host and token in the environment: the script must not let gh use them.
export GH_HOST=enterprise.example.com GH_ENTERPRISE_TOKEN=fake-enterprise GITHUB_ENTERPRISE_TOKEN=fake-enterprise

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
  cat > "$cfg" <<CFG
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
CFG
}
export SURROGENT_CONFIG="$cfg"

# The owner's checkout, and runs with a worktree on branch surrogent/<name>.
src="$tmp/src"
git init -q "$src"
git -C "$src" config user.email t@example.com; git -C "$src" config user.name t
echo base > "$src/a.txt"; git -C "$src" add a.txt; git -C "$src" commit -qm base
# mkrun <name> <commit message>... [-- <SEL...>]: one commit per message; SEL (default
# --folder <src>) saved with save-sel. Prints the run folder.
mkrun() {
  local name=$1 run="$tmp/$1" i=0 m; shift
  local msgs=() s=(--folder "$src")
  while [ $# -gt 0 ] && [ "$1" != -- ]; do msgs+=("$1"); shift; done
  if [ $# -gt 0 ]; then shift; s=("$@"); fi
  mkdir -p "$run/proposals"
  git -C "$src" rev-parse HEAD > "$run/base.txt"
  cp "$run/base.txt" "$run/upstream-shas.txt"
  git -C "$src" worktree add -q -b "surrogent/$name" "$run/worktree" "$(cat "$run/base.txt")"
  echo "surrogent/$name" > "$run/branch.txt"
  echo null > "$run/identity.json"
  for m in "${msgs[@]}"; do
    i=$((i+1)); echo "$name $i" > "$run/worktree/$name-$i.txt"
    git -C "$run/worktree" add "$name-$i.txt"
    git -C "$run/worktree" -c user.email=t@example.com -c user.name=t commit -qm "$m"
  done
  "$aa" save-sel "$run" "${s[@]}" >&2
  echo "$run"
}
auto() { printf '{"level":"%s","source":"config","cap":null,"capSource":null}\n' "$2" > "$1/autonomy.json"; }
newbare() { rm -rf "$GIT_STUB_BARE"; "$real_git" init -q --bare "$GIT_STUB_BARE"; }
remote_ref() { "$real_git" -C "$GIT_STUB_BARE" rev-parse --verify --quiet "$1" || true; }
remote_refs() { "$real_git" -C "$GIT_STUB_BARE" for-each-ref --format='%(refname)'; }
url=https://github.com/Me-Dev/fork
# push_aa <run> [SEL...] -- <worktree> <url> <remote branch> [extra...]: writes the remote branch
# to <run>/proposals/1-push-branch.txt and calls auto-action.sh push with that file.
push_aa() {
  local r=$1 a=() pre=(); shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do pre+=("$1"); shift; done
  shift; a=("$@")
  if [ ${#a[@]} -ge 3 ]; then printf '%s\n' "${a[2]}" > "$r/proposals/1-push-branch.txt"; a[2]="$r/proposals/1-push-branch.txt"; fi
  "$aa" push "$r" ${pre[@]+"${pre[@]}"} -- "${a[@]}"
}
# pr_aa <run> -- <base-repo> <head> <base-branch> <title> [<body-file> extra...]: writes the title
# to <run>/proposals/1-pr-title.txt and calls auto-action.sh draft-pr with that file.
pr_aa() {
  local r=$1 a=(); shift 2; a=("$@")
  if [ ${#a[@]} -ge 4 ]; then printf '%s\n' "${a[3]}" > "$r/proposals/1-pr-title.txt"; a[3]="$r/proposals/1-pr-title.txt"; fi
  "$aa" draft-pr "$r" -- "${a[@]}"
}

run=$(mkrun r1 "Fix the parser")
head=$(git -C "$run/worktree" rev-parse HEAD)

# --- save-sel ---
[ "$(node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))))' "$run/sel.json")" \
  = "{\"folder\":\"$src\",\"repo\":null,\"profiles\":[]}" ] && ok "save-sel: writes sel.json" || bad "save-sel: $(cat "$run/sel.json")"
"$aa" save-sel "$run" --folder "$src" && ok "save-sel: the same SEL again is fine" || bad "save-sel same"
set +e; "$aa" save-sel "$run" --folder "$src" --use prog 2>/dev/null; c=$?; set -e
[ "$c" -eq 3 ] && ! grep -q prog "$run/sel.json" && ok "save-sel: a different SEL never replaces sel.json" || bad "save-sel different: exit $c"
mkdir -p "$tmp/r-bad"
set +e; "$aa" save-sel "$tmp/r-bad" --folder "$src" --config x 2>/dev/null; c=$?; set -e
[ "$c" -eq 3 ] && [ ! -e "$tmp/r-bad/sel.json" ] && ok "save-sel: only --repo, --folder and --use" || bad "save-sel --config: exit $c"

# --- push: allowed to the owner's own fork (owner compared case-insensitively) ---
setcfg review; auto "$run" review; newbare
set +e; out=$(push_aa "$run" -- "$run/worktree" "$url" feature-x 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(remote_ref refs/heads/feature-x)" = "$head" ] && [ "$(tail -n 1 "$GIT_STUB_LOG")" = "$url" ] \
  && grep -q '^## auto (autonomy=review): push' "$run/actions.md" && grep -qF 'refs/heads/surrogent/r1:refs/heads/feature-x' "$run/actions.md" \
  && ok "push: the run's branch goes to the owner's fork, logged as auto (autonomy=review)" || bad "push allowed (exit $code): $out"
! remote_refs | grep -qv '^refs/heads/feature-x$' \
  && ok "push: only that one branch reaches the remote" || bad "push: other refs: $(remote_refs)"
push_aa "$run" --folder "$src" -- "$run/worktree" "$url.git" feature-y > /dev/null 2>&1 && [ "$(remote_ref refs/heads/feature-y)" = "$head" ] \
  && ok "push: a .git URL, and SEL in argv equal to sel.json" || bad "push .git URL"

# refused_push <label> <args after --...>: exit 3, nothing new on the remote, the refusal logged.
# PUSH_RUN (default $run) and PUSH_SEL (default none) choose the run and the argv SEL.
refused_push() {
  local label=$1 before code out r=${PUSH_RUN:-$run}; shift
  newbare; before=$({ cat "$r/actions.md" 2>/dev/null || true; } | wc -l)
  set +e
  # shellcheck disable=SC2086  # PUSH_SEL is a word list written in this file
  out=$(push_aa "$r" ${PUSH_SEL:-} -- "$@" 2>&1); code=$?
  set -e
  if [ "$code" -eq 3 ] && [ -z "$(remote_refs)" ] && grep -q 'refused' <<< "$out" \
     && [ "$(wc -l < "$r/actions.md")" -gt "$before" ] && tail -n 5 "$r/actions.md" | grep -q 'refused'; then
    ok "push refused: $label ($(grep -o 'refused: .*' <<< "$out" | head -n 1))"
  else bad "push not refused: $label (exit $code, refs: $(remote_refs)): $out"; fi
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
GH_STUB_REDIRECT="Me-Dev/fork=other/fork" refused_push "a name that redirects to another owner's repository" "$run/worktree" "$url" feature-x
GH_STUB_REDIRECT="Me-Dev/fork=Me-Dev/renamed" refused_push "a name that redirects to a renamed repository" "$run/worktree" "$url" feature-x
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

# The level: recomputed by the brain from sel.json, the lower of that and autonomy.json wins.
setcfg ask; auto "$run" trusted
refused_push "autonomy.json raised to trusted while the recomputed level is ask" "$run/worktree" "$url" feature-x
setcfg trusted; rm -f "$run/autonomy.json"
refused_push "a missing autonomy.json counts as ask" "$run/worktree" "$url" feature-x
echo '{not json' > "$run/autonomy.json"
refused_push "an unparseable autonomy.json counts as ask" "$run/worktree" "$url" feature-x
auto "$run" yolo
refused_push "an unknown level in autonomy.json counts as ask" "$run/worktree" "$url" feature-x
setcfg review; auto "$run" review
PUSH_SEL="--folder $src --config $tmp/evil.yaml" refused_push "SEL in argv with --config" "$run/worktree" "$url" feature-x
PUSH_SEL="--folder $tmp" refused_push "SEL in argv that differs from sel.json" "$run/worktree" "$url" feature-x
mv "$run/sel.json" "$run/sel.json.away"
refused_push "no sel.json" "$run/worktree" "$url" feature-x
mv "$run/sel.json.away" "$run/sel.json"
SURROGENT_MODE=backtest refused_push "backtest mode" "$run/worktree" "$url" feature-x
SURROGENT_UNATTENDED=1 refused_push "an unattended run" "$run/worktree" "$url" feature-x

# Commit messages and diffs of every commit that would be new on the target.
n=1
for m in "Fix the parser, thanks @someone" "@someone fixed it" "Fix (@someone)" "Fix, see:@someone" \
         "Fixes other-org/proj#12" "See https://github.com/other-org/proj/issues/3" "Fix it

Generated with Copilot"; do
  n=$((n + 1)); r=$(mkrun "m$n" "$m"); auto "$r" review
  PUSH_RUN=$r refused_push "a commit message with \"${m%%$'\n'*}\"" "$r/worktree" "$url" feature-x
done
r=$(mkrun m-email "Fix the parser

Reported-by: T Dev <t.dev@example.com>, see also a-b@sub.example.org"); auto "$r" review; newbare
push_aa "$r" -- "$r/worktree" "$url" feature-x > /dev/null 2>&1 \
  && ok "push: email addresses in a commit message are not mentions" || bad "push with emails in a commit message"
r=$(mkrun m-secret "Add config"); auto "$r" review
printf 'key = %s\n' "AKI""A$(printf 'Q%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16)" > "$r/worktree/conf.txt"
git -C "$r/worktree" add conf.txt; git -C "$r/worktree" -c user.email=t@example.com -c user.name=t commit -qm "Add key"
PUSH_RUN=$r refused_push "a secret in a new commit's diff" "$r/worktree" "$url" feature-x
# A mention in an earlier commit: refused while that commit is new on the target, whatever base.txt says.
r=$(mkrun m-range "Thanks @someone" "Fix the parser"); auto "$r" review
git -C "$r/worktree" rev-parse HEAD > "$r/base.txt"   # base.txt moved past the mention
PUSH_RUN=$r refused_push "a mention in a commit base.txt skips but the target lacks" "$r/worktree" "$url" feature-x
newbare; "$real_git" -C "$r/worktree" push -q "$GIT_STUB_BARE" "HEAD~1:refs/heads/older"
set +e; out=$(push_aa "$r" -- "$r/worktree" "$url" feature-x 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(remote_ref refs/heads/feature-x)" = "$(git -C "$r/worktree" rev-parse HEAD)" ] \
  && ok "push: a commit the target already has is not checked again" || bad "push with the mention already on the target (exit $code): $out"
r=$(mkrun m-noup "Fix the parser"); auto "$r" review; rm "$r/upstream-shas.txt"
PUSH_RUN=$r refused_push "no upstream-shas.txt" "$r/worktree" "$url" feature-x

# --- draft-pr ---
body="$run/proposals/1-pr-body.md"
printf 'Fixes #3.\n\nSee https://github.com/Me-Dev/proj/pull/2 (plain text: no at sign, HTML or entities).\n' > "$body"
setcfg trusted; auto "$run" trusted
: > "$GH_STUB_LOG"
set +e; out=$(pr_aa "$run" -- Me-Dev/proj me-dev:feature-x main "Fix the parser" "$body" 2>&1); code=$?; set -e
want="pr|create|--draft|--repo=Me-Dev/proj|--head=me-dev:feature-x|--base=main|--title=Fix the parser|--body-file=$body"
# (the title went through $run/proposals/1-pr-title.txt)
[ "$code" -eq 0 ] && grep -qxF "$want" "$GH_STUB_LOG" && grep -q '^## auto (autonomy=trusted): draft-pr' "$run/actions.md" \
  && grep -q 'pull/1' "$run/actions.md" \
  && ok "draft-pr: a draft PR into the owner's repository, exactly those flags, logged" || bad "draft-pr allowed (exit $code): $out; gh: $(cat "$GH_STUB_LOG")"

# refused_pr <label> <args after --...>: exit 3, gh pr create never called, the refusal logged.
refused_pr() {
  local label=$1 code out r=${PR_RUN:-$run}; shift
  : > "$GH_STUB_LOG"
  set +e; out=$(pr_aa "$r" -- "$@" 2>&1); code=$?; set -e
  if [ "$code" -eq 3 ] && ! grep -q '^pr|create' "$GH_STUB_LOG" && tail -n 5 "$r/actions.md" | grep -q 'refused'; then
    ok "draft-pr refused: $label ($(grep -o 'refused: .*' <<< "$out" | head -n 1))"
  else bad "draft-pr not refused: $label (exit $code): $out; gh: $(cat "$GH_STUB_LOG")"; fi
}
# pb <file> <text>: a body file in the run's proposals folder; prints its path.
pb() { printf '%s\n' "$2" > "$run/proposals/$1"; echo "$run/proposals/$1"; }
refused_pr "a base repository of another owner" other-org/proj me-dev:feature-x main "Fix" "$body"
GH_STUB_REDIRECT="Me-Dev/proj=other-org/proj" refused_pr "a base that redirects to another owner's repository" Me-Dev/proj feature-x main "Fix" "$body"
GH_STUB_REDIRECT="Me-Dev/proj=Me-Dev/renamed" refused_pr "a base that redirects to a renamed repository" Me-Dev/proj feature-x main "Fix" "$body"
refused_pr "a head of another owner" Me-Dev/proj other:feature-x main "Fix" "$body"
refused_pr "an @mention in the title" Me-Dev/proj feature-x main "Fix, cc @someone" "$body"
refused_pr "an @mention at the start of a line" Me-Dev/proj feature-x main "Fix" "$(pb b1.md '@someone please look')"
refused_pr "an @mention in parentheses" Me-Dev/proj feature-x main "Fix" "$(pb b2.md 'Fix (thanks @someone)')"
refused_pr "an @mention after punctuation" Me-Dev/proj feature-x main "Fix" "$(pb b3.md 'Fix,@someone')"
refused_pr "a team mention" Me-Dev/proj feature-x main "Fix" "$(pb b4.md 'cc @org/team')"
# A draft PR's title and body may hold no @ at all, no HTML (<) and no HTML entity: nothing to
# normalise, so nothing can smuggle a mention past the check.
refused_pr "_@user (Markdown emphasis)" Me-Dev/proj feature-x main "Fix" "$(pb b8.md 'Fix _@user_')"
refused_pr "an email address in the body" Me-Dev/proj feature-x main "Fix" "$(pb b9.md 'Reported by a@b.com')"
refused_pr "an email address in the title" Me-Dev/proj feature-x main "Fix for first.last@example.com" "$body"
refused_pr "the entity &#64;" Me-Dev/proj feature-x main "Fix" "$(pb b10.md 'cc &#64;user')"
refused_pr "the entity &#x40;" Me-Dev/proj feature-x main "Fix" "$(pb b11.md 'cc &#x40;user')"
refused_pr "the entity &commat;" Me-Dev/proj feature-x main "Fix" "$(pb b12.md 'cc &commat;user')"
refused_pr "an entity in the title" Me-Dev/proj feature-x main "Fix &amp; tidy" "$body"
refused_pr "an HTML tag around an @" Me-Dev/proj feature-x main "Fix" "$(pb b13.md 'cc <span>@</span>user')"
refused_pr "an HTML comment" Me-Dev/proj feature-x main "Fix" "$(pb b14.md 'Fix <!-- --> it')"
refused_pr "a < in the title" Me-Dev/proj feature-x main "Fix a < b" "$body"
: > "$GH_STUB_LOG"
pr_aa "$run" -- Me-Dev/proj feature-x main "Fix the parser: a > b & c" "$(pb ok-plain.md 'Plain text, a > b & c, 100% #3 fixed.')" > /dev/null 2>&1 \
  && grep -q '^pr|create' "$GH_STUB_LOG" && ok "draft-pr: plain text (with > and a lone &) passes" \
  || bad "draft-pr with plain text refused"
refused_pr "a cross-repository reference in the body" Me-Dev/proj feature-x main "Fix" "$(pb b5.md 'Fixes other-org/proj#12.')"
refused_pr "a cross-repository reference in the title" Me-Dev/proj feature-x main "Fix other-org/proj#12" "$body"
refused_pr "a link to a repository the owner does not own" Me-Dev/proj feature-x main "Fix" "$(pb b6.md 'See https://github.com/other-org/proj/issues/3.')"
refused_pr "AI attribution in the body" Me-Dev/proj feature-x main "Fix" "$(pb b7.md 'Generated with Copilot')"
refused_pr "an extra flag after the body file" Me-Dev/proj feature-x main "Fix" "$body" --label=bug
refused_pr "a flag as the title" Me-Dev/proj feature-x main "--label=bug" "$body"
refused_pr "a flag as the head" Me-Dev/proj --reviewer=other main "Fix" "$body"
refused_pr "a flag as the base branch" Me-Dev/proj feature-x --assignee=other "Fix" "$body"
refused_pr "a missing body file" Me-Dev/proj feature-x main "Fix" "$run/proposals/nope.md"
printf 'Fix\n' > "$tmp/outside.md"
refused_pr "a body file outside proposals/" Me-Dev/proj feature-x main "Fix" "$tmp/outside.md"
refused_pr "a body file reached through .." Me-Dev/proj feature-x main "Fix" "$run/proposals/../branch.txt"
ln -s "$body" "$run/proposals/link.md"
refused_pr "a body file that is a symlink" Me-Dev/proj feature-x main "Fix" "$run/proposals/link.md"
mkdir -p "$tmp/elsewhere"; printf 'Fix\n' > "$tmp/elsewhere/b.md"; ln -s "$tmp/elsewhere" "$run/proposals/dir"
refused_pr "a body file under a symlinked folder" Me-Dev/proj feature-x main "Fix" "$run/proposals/dir/b.md"
mkdir -p "$run/proposals/sub"; ln -s "$run/proposals" "$run/proposals/sub/up"
refused_pr "a body file reached through a symlink back into proposals/" Me-Dev/proj feature-x main "Fix" "$run/proposals/sub/up/1-pr-body.md"
mkfifo "$run/proposals/fifo.md"
refused_pr "a body file that is not a regular file" Me-Dev/proj feature-x main "Fix" "$run/proposals/fifo.md"
head -c 65537 /dev/zero | tr '\0' 'a' > "$run/proposals/big.md"
refused_pr "a body file over 64 KB" Me-Dev/proj feature-x main "Fix" "$run/proposals/big.md"
head -c 65536 /dev/zero | tr '\0' 'a' > "$run/proposals/max.md"
: > "$GH_STUB_LOG"
pr_aa "$run" -- Me-Dev/proj feature-x main "Fix" "$run/proposals/max.md" > /dev/null 2>&1 && grep -q '^pr|create' "$GH_STUB_LOG" \
  && ok "draft-pr: a body of exactly 64 KB is fine" || bad "draft-pr 64 KB body"
refused_pr "too few arguments" Me-Dev/proj feature-x main "Fix"
setcfg review; auto "$run" review
refused_pr "the review level" Me-Dev/proj feature-x main "Fix" "$body"
setcfg review; auto "$run" trusted
refused_pr "autonomy.json raised to trusted while the recomputed level is review" Me-Dev/proj feature-x main "Fix" "$body"
setcfg trusted; rm -f "$run/autonomy.json"
refused_pr "a missing autonomy.json counts as ask" Me-Dev/proj feature-x main "Fix" "$body"
rp=$(mkrun r-prog "Fix the parser" -- --folder "$src" --use prog); auto "$rp" trusted
cp "$body" "$rp/proposals/1-pr-body.md"
PR_RUN=$rp refused_pr "a program cap of review from sel.json (--use prog), with no SEL in argv" Me-Dev/proj feature-x main "Fix" "$rp/proposals/1-pr-body.md"

# --- N1: no proposal text on the command line; the files are read literally, never run ---
canary="$tmp/canary"
# shellcheck disable=SC2016  # the $(...) and backticks are meant to stay literal
title='fix: handle `null` and $(touch '"$canary"') and `touch '"$canary"'` for $HOME'
printf '%s\n' "$title" > "$run/proposals/2-pr-title.txt"
setcfg trusted; auto "$run" trusted; : > "$GH_STUB_LOG"
set +e; out=$("$aa" draft-pr "$run" -- Me-Dev/proj feature-x main "$run/proposals/2-pr-title.txt" "$body" 2>&1); code=$?; set -e
[ "$code" -eq 0 ] && grep -qxF -- "pr|create|--draft|--repo=Me-Dev/proj|--head=feature-x|--base=main|--title=$title|--body-file=$body" "$GH_STUB_LOG" \
  && [ ! -e "$canary" ] && ok "draft-pr: a title with backticks, \$(...) and \$VAR is passed literally, never run" \
  || bad "draft-pr literal title (exit $code, canary $([ -e "$canary" ] && echo made)): $out; gh: $(cat "$GH_STUB_LOG")"
# shellcheck disable=SC2016  # literal on purpose
printf 'feature-$(touch %s)\n' "$canary" > "$run/proposals/3-push-branch.txt"
setcfg review; auto "$run" review; newbare
set +e; out=$("$aa" push "$run" -- "$run/worktree" "$url" "$run/proposals/3-push-branch.txt" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && [ ! -e "$canary" ] && [ -z "$(remote_refs)" ] \
  && ok "push: a branch file holding \$(...) is refused, never run" || bad "push branch file with \$(...) (exit $code): $out"
setcfg trusted; auto "$run" trusted
refused_pr "a title over 256 characters" Me-Dev/proj feature-x main "$(head -c 257 /dev/zero | tr '\0' 't')" "$body"
printf 'one\ntwo\n' > "$run/proposals/4-pr-title.txt"
: > "$GH_STUB_LOG"
set +e; out=$("$aa" draft-pr "$run" -- Me-Dev/proj feature-x main "$run/proposals/4-pr-title.txt" "$body" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && ! grep -q '^pr|create' "$GH_STUB_LOG" && ok "draft-pr refused: a title file with two lines" || bad "two-line title (exit $code): $out"
printf 'Fix\n' > "$tmp/title-outside.txt"
set +e; out=$("$aa" draft-pr "$run" -- Me-Dev/proj feature-x main "$tmp/title-outside.txt" "$body" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && grep -q 'inside' <<< "$out" && ok "draft-pr refused: a title file outside proposals/" || bad "title outside (exit $code): $out"
ln -s "$run/proposals/2-pr-title.txt" "$run/proposals/5-pr-title.txt"
set +e; out=$("$aa" draft-pr "$run" -- Me-Dev/proj feature-x main "$run/proposals/5-pr-title.txt" "$body" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && grep -q 'symlink' <<< "$out" && ok "draft-pr refused: a title file that is a symlink" || bad "title symlink (exit $code): $out"
setcfg review; auto "$run" review
printf 'feature-x\n' > "$tmp/branch-outside.txt"
set +e; out=$("$aa" push "$run" -- "$run/worktree" "$url" "$tmp/branch-outside.txt" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && grep -q 'inside' <<< "$out" && ok "push refused: a branch file outside proposals/" || bad "branch file outside (exit $code): $out"
printf 'feature-x\nfeature-y\n' > "$run/proposals/6-push-branch.txt"
newbare
set +e; out=$("$aa" push "$run" -- "$run/worktree" "$url" "$run/proposals/6-push-branch.txt" 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && [ -z "$(remote_refs)" ] && ok "push refused: a branch file with two lines" || bad "two-line branch file (exit $code): $out"

# --- N2: gh is pinned to github.com (the stub gh fails otherwise; every passing test above shows it) ---
grep -q '^api|user' "$GH_STUB_LOG" && ok "gh ran with GH_HOST=github.com and no enterprise token, although both were set" \
  || bad "gh was not called in the last test"

# --- N3: no credential prompt; an authentication failure goes to the card (exit 3) ---
newbare
set +e; out=$(GIT_STUB_AUTH_FAIL=1 push_aa "$run" -- "$run/worktree" "$url" feature-x 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && grep -q 'authentication' <<< "$out" && tail -n 12 "$run/actions.md" | grep -q 'refused: .*authentication' \
  && ok "push: an authentication failure is a refusal (exit 3), logged with git's output" || bad "auth failure (exit $code): $out"
set +e; out=$(GIT_STUB_PUSH_FAIL=1 push_aa "$run" -- "$run/worktree" "$url" feature-x 2>&1); code=$?; set -e
[ "$code" -eq 1 ] && ok "push: any other failure exits 1" || bad "push failure (exit $code): $out"

# --- N4: an existing branch on the target is never pushed to ---
newbare; "$real_git" -C "$run/worktree" push -q "$GIT_STUB_BARE" "$(cat "$run/base.txt"):refs/heads/gh-pages"
before=$(remote_ref refs/heads/gh-pages)
set +e; out=$(push_aa "$run" -- "$run/worktree" "$url" gh-pages 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && [ "$(remote_ref refs/heads/gh-pages)" = "$before" ] && grep -q 'already exists' <<< "$out" \
  && ok "push refused: the remote branch already exists (gh-pages)" || bad "existing branch (exit $code): $out"
set +e; out=$(push_aa "$run" -- "$run/worktree" "$url" GH-Pages 2>&1); code=$?; set -e
[ "$code" -eq 3 ] && ok "push refused: the remote branch exists in another case" || bad "existing branch other case (exit $code): $out"

# --- usage ---
set +e; "$aa" push > /dev/null 2>&1; c1=$?; "$aa" merge "$run" -- x > /dev/null 2>&1; c2=$?
"$aa" push "$run" "$run/worktree" "$url" feature-x > /dev/null 2>&1; c3=$?; set -e
[ "$c1" -eq 2 ] && [ "$c2" -eq 2 ] && [ "$c3" -eq 2 ] && ok "usage errors exit 2 (no arguments, unknown action, no --)" \
  || bad "usage exits: $c1 $c2 $c3"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
