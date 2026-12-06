#!/usr/bin/env bash
# Usage:
#   auto-action.sh save-sel <run> <SEL...>
#   auto-action.sh push <run> [SEL...] -- <worktree> <github-url> <remote-branch>
#   auto-action.sh draft-pr <run> [SEL...] -- <base-repo> <head> <base-branch> <title> <body-file>
#
# The only way SKILL.md step 8 runs an outward action without the owner's yes. It accepts one
# exact shape per action and refuses everything else; a refused action goes to the owner's card.
#
# Threat model. This gate prevents mistakes by the orchestrator (a proposal steered by repository
# content, a misread rule, a tampered or stale file it would otherwise trust). It is not a
# boundary against a hostile worker: workers have unrestricted Bash and can write the run folder
# (sel.json, autonomy.json, proposals) and run gh or git themselves. That matches the project's
# accident-prevention model (README, "Security limits").
#
# save-sel: step 2 records the selection (SEL: --folder, --repo, --use only) in <run>/sel.json as
#   {"folder", "repo" (or null), "profiles" (sorted)}. An existing sel.json is never replaced by a
#   different one (exit 3).
#
# Level. push and draft-pr read SEL from <run>/sel.json (missing: refused). SEL given on the
# command line must equal it, else refused. They run `surrogent-brain autonomy <SEL>` themselves
# and take the lower of that and <run>/autonomy.json, so a changed file can never raise the
# level; a missing or unreadable autonomy.json counts as ask, and `full` acts as `trusted`.
# push needs review or above, draft-pr needs trusted. Backtest (SURROGENT_MODE=backtest) and
# unattended (SURROGENT_UNATTENDED=1) runs are always refused.
#
# Ownership. A repository <owner>/<repo> is the owner's only when `gh repo view <owner>/<repo>
# --json owner,nameWithOwner` gives owner.login equal to `gh api user -q .login` and
# nameWithOwner equal to <owner>/<repo> (both case-insensitive), so a renamed or moved
# repository that redirects cannot pass by its old name.
#
# push: <worktree> must be <run>/worktree. Pushes exactly the branch in <run>/branch.txt as
#   refs/heads/<branch>:refs/heads/<remote-branch> to the URL itself (never a remote name, so a
#   remote's pushurl cannot redirect it; a matching url.*.insteadOf or pushInsteadOf is refused),
#   through safe-git.sh, with push.followTags off and no push options. The URL must be
#   https://github.com/<owner>/<repo>[.git], owned as above. <remote-branch> must match
#   ^[A-Za-z0-9][A-Za-z0-9._/-]*$, not start with refs/, not contain .., and not be the
#   repository's default branch. Every commit that would be new on the target, that is
#   `git rev-list refs/heads/<branch> --not` the target's refs (git ls-remote <url>) and the SHAs
#   in <run>/upstream-shas.txt (required), is checked: its message for mentions, references and
#   links (below) and with `surrogent-brain check-text`, its diff with `check-diff`. base.txt is
#   not used. Target SHAs this repository does not have are left out, which can only widen the
#   set checked. More than 500 new commits is refused.
# draft-pr: <base-repo> is <owner>/<repo>, owned as above; <head> is <branch> or <login>:<branch>;
#   <body-file> must resolve, with no symlink at any level, to a regular file of at most 64 KB
#   inside <run>/proposals/. Runs exactly
#     gh pr create --draft --repo=<base-repo> --head=<head> --base=<base-branch> --title=<title> --body-file=<body-file>
#   after checking the title and body: they may contain no @ at all, no < (HTML) and no HTML
#   entity (&#64;, &#x40;, &commat;), with no exemption; then references and links (below) and
#   `surrogent-brain check-text`.
# Mentions in commit messages, references, links: an @ followed by [A-Za-z0-9-] at the start of
#   a line or after a non-word character is a mention (GitHub's rule, on the raw text;
#   first.last@example.com passes, user-@x.com is refused), owner/repo#N is a cross-repository reference, and github.com/<x> with <x> not the
#   login is a link to another owner. Any of them refuses.
#
# Every push and draft-pr, and every refusal, is appended to <run>/actions.md under
# "## auto (autonomy=<level>): <action>", with the exact command and its output.
# Brain: $SURROGENT_BRAIN, else ~/.surrogent/bin/surrogent-brain.
# Exit: 0 ran and succeeded; 1 ran and failed; 2 usage error (nothing ran); 3 refused (nothing ran).
set -euo pipefail

usage() {
  echo "usage: auto-action.sh save-sel <run> <SEL...>" >&2
  echo "       auto-action.sh push <run> [SEL...] -- <worktree> <github-url> <remote-branch>" >&2
  echo "       auto-action.sh draft-pr <run> [SEL...] -- <base-repo> <head> <base-branch> <title> <body-file>" >&2
  exit 2
}
[ $# -ge 2 ] || usage
action=$1; run=$2; shift 2
case "$action" in save-sel|push|draft-pr) ;; *) usage ;; esac
[ -d "$run" ] || { echo "auto-action.sh: no run folder: $run" >&2; exit 2; }
run_arg=${run%/}
run=$(cd "$run" && pwd -P)
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
sgit="$here/safe-git.sh"
brain=${SURROGENT_BRAIN:-$HOME/.surrogent/bin/surrogent-brain}

# sel_json <SEL...>: the normalized JSON of a selection, or exit 1 if it is not one.
sel_json() {
  # shellcheck disable=SC2016  # JavaScript, not shell
  node -e '
    const a = process.argv.slice(1);
    let folder = null, repo = null; const profiles = new Set();
    for (let i = 0; i < a.length; i += 2) {
      const k = a[i], v = a[i + 1];
      if (v === undefined || v === "" || v.startsWith("-")) process.exit(1);
      if (k === "--folder" && folder === null) folder = v;
      else if (k === "--repo" && repo === null) repo = v;
      else if (k === "--use" && /^[a-z0-9][a-z0-9._-]*$/.test(v)) profiles.add(v);
      else process.exit(1);
    }
    if (folder === null) process.exit(1);
    process.stdout.write(JSON.stringify({ folder, repo, profiles: [...profiles].sort() }));
  ' -- "$@"
}

if [ "$action" = save-sel ]; then
  want=$(sel_json "$@") || { echo "auto-action.sh: refused: SEL must be --folder <dir>, at most one --repo and any --use <profile>, nothing else" >&2; exit 3; }
  if [ -e "$run/sel.json" ] || [ -L "$run/sel.json" ]; then
    [ "$(cat "$run/sel.json")" = "$want" ] && exit 0
    echo "auto-action.sh: refused: $run/sel.json already holds another selection; it is never replaced" >&2
    exit 3
  fi
  printf '%s' "$want" > "$run/sel.json"
  exit 0
fi

argsel=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do argsel+=("$1"); shift; done
[ $# -gt 0 ] || usage
shift
args=("$@")

level=ask; levels="not computed"; cmd_str=
log() {
  {
    printf '\n## auto (autonomy=%s): %s\n\n' "$level" "$action"
    printf -- '- time: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf -- '- levels: %s\n' "$levels"
    printf -- '- command: %s\n' "${cmd_str:-none}"
    printf -- '- result: %s\n' "$1"
    # shellcheck disable=SC2016  # a Markdown fence, not an expansion
    if [ -n "${2:-}" ]; then printf '\n```\n%s\n```\n' "$2"; fi
  } >> "$run/actions.md"
}
refuse() { echo "auto-action.sh: refused: $1" >&2; log "refused: $1"; exit 3; }
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

[ "${SURROGENT_MODE:-normal}" = backtest ] && refuse "backtest mode takes no outward action"
[ "${SURROGENT_UNATTENDED:-0}" = 1 ] && refuse "unattended runs take no outward action"

# --- SEL: from sel.json; the command line may only repeat it ---
[ -f "$run/sel.json" ] && [ ! -L "$run/sel.json" ] || refuse "no $run/sel.json (step 2 writes it with save-sel)"
saved=$(cat "$run/sel.json")
sel=()
# shellcheck disable=SC2016  # JavaScript, not shell
while IFS= read -r -d '' a; do sel+=("$a"); done < <(node -e '
  const j = JSON.parse(process.argv[1]);
  const out = ["--folder", j.folder];
  if (j.repo !== null) out.push("--repo", j.repo);
  for (const p of j.profiles) out.push("--use", p);
  process.stdout.write(out.map(s => s + "\0").join(""));
' "$saved" 2>/dev/null || true)
[ ${#sel[@]} -ge 2 ] && [ "$(sel_json "${sel[@]}" 2>/dev/null || true)" = "$saved" ] || refuse "$run/sel.json is not a valid selection"
if [ ${#argsel[@]} -gt 0 ]; then
  given=$(sel_json "${argsel[@]}") || refuse "SEL may hold only --folder, --repo and --use"
  [ "$given" = "$saved" ] || refuse "SEL on the command line differs from sel.json"
fi

# --- level: the lower of autonomy.json and the brain's own answer ---
rank() { case "$1" in review) echo 1 ;; trusted|full) echo 2 ;; *) echo 0 ;; esac; }
# shellcheck disable=SC2016  # JavaScript, not shell
file_level=$(node -e '
  try {
    const j = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.stdout.write(["ask", "review", "trusted", "full"].includes(j?.level) ? j.level : "ask");
  } catch { process.stdout.write("ask"); }
' "$run/autonomy.json" 2>/dev/null) || file_level=ask
brain_out=$("$brain" autonomy "${sel[@]}" 2>&1) || refuse "cannot recompute the level: $(head -n 1 <<< "$brain_out")"
# shellcheck disable=SC2016
brain_level=$(node -e '
  const j = JSON.parse(process.argv[1]);
  if (!["ask", "review", "trusted", "full"].includes(j?.level)) process.exit(1);
  process.stdout.write(j.level);
' "$brain_out" 2>/dev/null) || refuse "the brain printed no level"
names=(ask review trusted)
r=$(rank "$file_level"); b=$(rank "$brain_level"); [ "$b" -lt "$r" ] && r=$b
level=${names[$r]}
levels="autonomy.json $file_level, recomputed $brain_level"
need=1; [ "$action" = draft-pr ] && need=2
[ "$r" -ge "$need" ] || refuse "$action needs autonomy ${names[$need]} or above; this run has $level"

login=$(gh api user -q .login 2>/dev/null) || refuse "cannot read the GitHub login (gh api user)"
[[ "$login" =~ ^[A-Za-z0-9-]+$ ]] || refuse "unexpected GitHub login: $login"

# repo_info <owner/repo>: prints "<owner login> <nameWithOwner> <default branch>", or fails.
repo_info() {
  local j
  j=$(gh repo view "$1" --json owner,nameWithOwner,defaultBranchRef 2>/dev/null) || return 1
  # shellcheck disable=SC2016  # JavaScript, not shell
  node -e '
    const j = JSON.parse(process.argv[1]);
    const o = j?.owner?.login, n = j?.nameWithOwner, d = j?.defaultBranchRef?.name ?? "";
    if (typeof o !== "string" || typeof n !== "string" || !o || !n || /\s/.test(o + n + d)) process.exit(1);
    process.stdout.write(`${o} ${n} ${d}`);
  ' "$j"
}
# require_owned <owner/repo>: refuses unless the repository is the login's, by its current name.
# Sets default_branch.
require_owned() {
  local info o n
  info=$(repo_info "$1") || refuse "cannot read $1 (gh repo view)"
  read -r o n default_branch <<< "$info"
  [ "$(lc "$o")" = "$(lc "$login")" ] || refuse "$1 is owned by $o, not $login"
  [ "$(lc "$n")" = "$(lc "$1")" ] || refuse "$1 resolves to $n (renamed or moved)"
}
# valid_branch <name>: a plain branch name.
valid_branch() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || return 1
  case "$1" in refs/*|*..*) return 1 ;; esac
  git check-ref-format "refs/heads/$1" 2>/dev/null
}
# check_text <what> <text> <pr|commit>: refuses mentions, cross-repository references, links to
# GitHub repositories of other owners, and anything `check-text` finds (AI attribution, secrets).
# pr (a draft PR's title and body, which GitHub renders as Markdown and HTML): any @, any < and
# any HTML entity are refused, with no exemption and no normalisation, so neither an entity
# (&#64;), a tag nor emphasis (_@user) can carry a mention. commit (commit messages, which GitHub
# does not render as HTML): GitHub's mention rule on the raw text, so first.last@example.com in
# a Signed-off-by trailer passes.
check_text() {
  local what=$1 text=$2 o
  if [ "$3" = pr ]; then
    [[ "$text" == *@* ]] && refuse "$what has an @ (automatic draft PRs may contain none)"
    [[ "$text" == *'<'* ]] && refuse "$what has a < (automatic draft PRs may contain no HTML)"
    grep -Eq '&#?[A-Za-z0-9]+;' <<< "$text" && refuse "$what has an HTML entity (automatic draft PRs may contain none)"
  else
    grep -Eq '(^|[^A-Za-z0-9_])@[A-Za-z0-9-]' <<< "$text" && refuse "$what has an @mention"
  fi
  grep -Eq '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+' <<< "$text" && refuse "$what references another repository (owner/repo#N)"
  while IFS= read -r o; do
    [ -z "$o" ] && continue
    [ "$(lc "$o")" = "$(lc "$login")" ] || refuse "$what links to a GitHub repository of $o"
  done < <(grep -Eio 'github\.com/[A-Za-z0-9-]+' <<< "$text" | sed -E 's#^[^/]*/##' || true)
  printf '%s' "$text" | "$brain" check-text > /dev/null 2>&1 || refuse "$what has AI attribution or a secret (check-text)"
  return 0
}

if [ "$action" = push ]; then
  [ ${#args[@]} -eq 3 ] || refuse "push takes exactly <worktree> <github-url> <remote-branch>, got ${#args[@]} arguments"
  wt=${args[0]}; url=${args[1]}; rb=${args[2]}
  [ -d "$wt" ] && [ -d "$run/worktree" ] && [ "$(cd "$wt" && pwd -P)" = "$(cd "$run/worktree" && pwd -P)" ] \
    || refuse "the worktree must be $run/worktree"
  wt="$run/worktree"
  [ -f "$run/branch.txt" ] || refuse "no branch.txt"
  branch=$(tr -d '[:space:]' < "$run/branch.txt")
  valid_branch "$branch" || refuse "branch.txt holds no plain branch name"
  [[ "$url" =~ ^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]] \
    || refuse "the target must be https://github.com/<owner>/<repo>, not $url"
  owner=${BASH_REMATCH[1]}; repo=${BASH_REMATCH[2]%.git}
  case "$repo" in ''|.|..) refuse "no repository name in $url" ;; esac
  valid_branch "$rb" || refuse "the remote branch must be a plain branch name, not '$rb'"
  require_owned "$owner/$repo"
  [ -n "$default_branch" ] || refuse "cannot read the default branch of $owner/$repo"
  [ "$(lc "$rb")" = "$(lc "$default_branch")" ] && refuse "$rb is the default branch of $owner/$repo"
  # A url.<base>.insteadOf or pushInsteadOf rewrites even a URL given on the command line.
  while read -r _ val; do
    [ -z "$val" ] && continue
    case "$(lc "$url")" in "$(lc "$val")"*) refuse "git config rewrites $url (insteadOf $val)" ;; esac
  done < <("$sgit" -C "$wt" config --get-regexp '^url\..*\.(pushinsteadof|insteadof)$' 2>/dev/null || true)
  tip=$("$sgit" -C "$wt" rev-parse --verify --quiet "refs/heads/$branch^{commit}") || refuse "no local branch $branch"

  # The commits that would be new on the target: not reachable from any of its refs, nor from
  # the run's recorded upstream.
  [ -f "$run/upstream-shas.txt" ] || refuse "no upstream-shas.txt"
  remote=$("$sgit" -C "$wt" ls-remote "$url" 2>/dev/null) || refuse "cannot list the refs of $url"
  not=()
  while IFS= read -r sha; do
    [[ "$sha" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || continue
    "$sgit" -C "$wt" cat-file -e "$sha^{commit}" 2>/dev/null && not+=("$sha")
  done < <({ awk '{ print $1 }' <<< "$remote"; tr -d '\r' < "$run/upstream-shas.txt"; } | sort -u)
  new=$("$sgit" -C "$wt" rev-list "$tip" --not ${not[@]+"${not[@]}"}) || refuse "cannot list the commits new on the target"
  count=$(grep -c . <<< "$new" || true)
  [ "$count" -le 500 ] || refuse "$count commits would be new on the target (more than 500)"
  if [ "$count" -gt 0 ]; then
    newlist=()
    while IFS= read -r sha; do [ -n "$sha" ] && newlist+=("$sha"); done <<< "$new"
    msgs=$("$sgit" -C "$wt" log --no-walk=unsorted --format=%B "${newlist[@]}") || refuse "cannot read the new commits' messages"
    check_text "a commit message" "$msgs" commit
    diffs=$("$sgit" -C "$wt" log --no-walk=unsorted --format= -p --diff-merges=first-parent "${newlist[@]}") \
      || refuse "cannot read the new commits' diffs"
    printf '%s\n' "$diffs" | "$brain" check-diff > /dev/null 2>&1 || refuse "a new commit's diff has a secret (check-diff)"
  fi
  cmd=("$sgit" -C "$wt" -c push.followTags=false -c push.pushOption= -c push.recurseSubmodules=no
       push "$url" "refs/heads/$branch:refs/heads/$rb")
else
  [ ${#args[@]} -eq 5 ] || refuse "draft-pr takes exactly <base-repo> <head> <base-branch> <title> <body-file>, got ${#args[@]} arguments"
  base_repo=${args[0]}; head=${args[1]}; base_branch=${args[2]}; title=${args[3]}; body=${args[4]}
  [[ "$base_repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || refuse "the base repository must be <owner>/<repo>, not $base_repo"
  hb=$head
  case "$head" in
    *:*) hown=${head%%:*}; hb=${head#*:}
         [ "$(lc "$hown")" = "$(lc "$login")" ] || refuse "the head $head is not the owner's" ;;
  esac
  valid_branch "$hb" || refuse "the head must be a plain branch name, not '$head'"
  valid_branch "$base_branch" || refuse "the base must be a plain branch name, not '$base_branch'"
  case "$title" in ''|-*) refuse "the title must not be empty or start with -" ;; esac
  [ "$title" = "${title//$'\n'/}" ] || refuse "the title must be one line"
  require_owned "$base_repo"
  # The body file: absolute, inside <run>/proposals/, no symlink at any level, regular, <= 64 KB.
  case "$body" in /*) ;; *) refuse "the body file must be an absolute path" ;; esac
  props="$run/proposals"
  [ -d "$props" ] && [ ! -L "$props" ] || refuse "no proposals folder"
  rel=
  for pre in "$props/" "$run_arg/proposals/"; do
    case "$body" in "$pre"*) rel=${body#"$pre"}; break ;; esac
  done
  [ -n "$rel" ] || refuse "the body file must be inside $props"
  p=$props
  IFS=/ read -r -a parts <<< "$rel"
  for part in "${parts[@]}"; do
    case "$part" in ''|.|..) refuse "the body file path has an empty, . or .. part" ;; esac
    p="$p/$part"
    [ -L "$p" ] && refuse "the body file path has a symlink: $p"
  done
  [ -f "$p" ] || refuse "the body file is not a regular file: $p"
  size=$(wc -c < "$p" | tr -d ' ')
  [ "$size" -le 65536 ] || refuse "the body file is over 64 KB ($size bytes)"
  body=$p
  check_text "the title" "$title" pr
  check_text "the body" "$(cat "$body")" pr
  cmd=(gh pr create --draft "--repo=$base_repo" "--head=$head" "--base=$base_branch" "--title=$title" "--body-file=$body")
fi

cmd_str=$(printf '%q ' "${cmd[@]}"); cmd_str=${cmd_str% }
set +e; out=$("${cmd[@]}" 2>&1); rc=$?; set -e
printf '%s\n' "$out"
if [ "$rc" -eq 0 ]; then log "ran, exit 0" "$out"; exit 0; fi
log "ran and failed (exit $rc)" "$out"
echo "auto-action.sh: $action failed (exit $rc)" >&2
exit 1
