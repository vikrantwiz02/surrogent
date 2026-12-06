#!/usr/bin/env bash
# Usage:
#   auto-action.sh push <run> <SEL...> -- <worktree> <github-url> <remote-branch>
#   auto-action.sh draft-pr <run> <SEL...> -- <base-repo> <head> <base-branch> <title> <body-file>
#
# The only way SKILL.md step 8 runs an outward action without the owner's yes. It accepts one
# exact shape per action and refuses everything else; a refused action goes to the owner's card.
#
# Level. It runs `surrogent-brain autonomy <SEL...>` itself and takes the lower of that and
# <run>/autonomy.json, so a changed file can never raise the level; a missing or unreadable
# file counts as ask, and `full` acts as `trusted`. SEL may hold only --repo, --folder and --use.
# push needs review or above, draft-pr needs trusted. Backtest (SURROGENT_MODE=backtest) and
# unattended (SURROGENT_UNATTENDED=1) runs are always refused.
#
# push: <worktree> must be <run>/worktree. Pushes exactly the branch in <run>/branch.txt as
#   refs/heads/<branch>:refs/heads/<remote-branch> to the URL itself (never a remote name, so a
#   remote's pushurl cannot redirect it; a matching url.*.insteadOf or pushInsteadOf is refused),
#   through safe-git.sh, with push.followTags off and no push options. The URL must be
#   https://github.com/<owner>/<repo>[.git] with <owner> the login `gh api user` prints
#   (case-insensitive). <remote-branch> must match ^[A-Za-z0-9][A-Za-z0-9._/-]*$, not start with
#   refs/, not contain .., and not be the repository's default branch (`gh repo view`). The
#   run's commit messages (base.txt..branch) must not @mention anyone, reference another
#   repository's issue (owner/repo#N) or link to a GitHub repository of another owner.
# draft-pr: <base-repo> is <owner>/<repo> with <owner> the login; <head> is <branch> or
#   <login>:<branch>. Runs exactly
#     gh pr create --draft --repo=<base-repo> --head=<head> --base=<base-branch> --title=<title> --body-file=<body-file>
#   and refuses a title or body with an @mention (@[A-Za-z0-9-]+), a reference owner/repo#N, or a
#   link to a GitHub repository of another owner.
#
# Every action and every refusal is appended to <run>/actions.md under
# "## auto (autonomy=<level>): <action>", with the exact command and its output.
# Brain: $SURROGENT_BRAIN, else ~/.surrogent/bin/surrogent-brain.
# Exit: 0 ran and succeeded; 1 ran and failed; 2 usage error (nothing ran); 3 refused (nothing ran).
set -euo pipefail

usage() {
  echo "usage: auto-action.sh push <run> <SEL...> -- <worktree> <github-url> <remote-branch>" >&2
  echo "       auto-action.sh draft-pr <run> <SEL...> -- <base-repo> <head> <base-branch> <title> <body-file>" >&2
  exit 2
}
[ $# -ge 2 ] || usage
action=$1; run=$2; shift 2
case "$action" in push|draft-pr) ;; *) usage ;; esac
[ -d "$run" ] || { echo "auto-action.sh: no run folder: $run" >&2; exit 2; }
run=$(cd "$run" && pwd -P)
sel=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do sel+=("$1"); shift; done
[ $# -gt 0 ] || usage
shift
args=("$@")
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
sgit="$here/safe-git.sh"
brain=${SURROGENT_BRAIN:-$HOME/.surrogent/bin/surrogent-brain}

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

# SEL: only --repo, --folder and --use, each with a value.
i=0
while [ $i -lt ${#sel[@]} ]; do
  case "${sel[$i]}" in
    --repo|--folder|--use) ;;
    *) refuse "SEL may hold only --repo, --folder and --use, not ${sel[$i]}" ;;
  esac
  v=${sel[$((i+1))]:-}
  case "$v" in ''|-*) refuse "${sel[$i]} needs a value" ;; esac
  i=$((i+2))
done

# --- level: the lower of autonomy.json and the brain's own answer ---
rank() { case "$1" in review) echo 1 ;; trusted|full) echo 2 ;; *) echo 0 ;; esac; }
# shellcheck disable=SC2016  # JavaScript, not shell
file_level=$(node -e '
  try {
    const j = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.stdout.write(["ask", "review", "trusted", "full"].includes(j?.level) ? j.level : "ask");
  } catch { process.stdout.write("ask"); }
' "$run/autonomy.json" 2>/dev/null) || file_level=ask
brain_out=$("$brain" autonomy ${sel[@]+"${sel[@]}"} 2>&1) || refuse "cannot recompute the level: $(head -n 1 <<< "$brain_out")"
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

# valid_branch <name>: a plain branch name.
valid_branch() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || return 1
  case "$1" in refs/*|*..*) return 1 ;; esac
  git check-ref-format "refs/heads/$1" 2>/dev/null
}
# check_text <what> <text> <strict>: refuses mentions, cross-repository references and links to
# GitHub repositories of other owners. strict: any @word is a mention; otherwise an @ right
# after an email's local part (t@example.com) is not.
check_text() {
  local what=$1 text=$2 o
  if [ "$3" = strict ]; then
    grep -Eq '@[A-Za-z0-9-]+' <<< "$text" && refuse "$what has an @mention"
  else
    grep -Eq '(^|[^A-Za-z0-9._%+-])@[A-Za-z0-9-]+' <<< "$text" && refuse "$what has an @mention"
  fi
  grep -Eq '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+' <<< "$text" && refuse "$what references another repository (owner/repo#N)"
  while IFS= read -r o; do
    [ -z "$o" ] && continue
    [ "$(lc "$o")" = "$(lc "$login")" ] || refuse "$what links to a GitHub repository of $o"
  done < <(grep -Eio 'github\.com/[A-Za-z0-9-]+' <<< "$text" | sed -E 's#^[^/]*/##' || true)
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
  [ "$(lc "$owner")" = "$(lc "$login")" ] || refuse "$owner/$repo is not owned by $login"
  valid_branch "$rb" || refuse "the remote branch must be a plain branch name, not '$rb'"
  default=$(gh repo view "$owner/$repo" --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null) \
    || refuse "cannot read the default branch of $owner/$repo"
  [ -n "$default" ] || refuse "cannot read the default branch of $owner/$repo"
  [ "$(lc "$rb")" = "$(lc "$default")" ] && refuse "$rb is the default branch of $owner/$repo"
  # A url.<base>.insteadOf or pushInsteadOf rewrites even a URL given on the command line.
  while read -r _ val; do
    [ -z "$val" ] && continue
    case "$(lc "$url")" in "$(lc "$val")"*) refuse "git config rewrites $url (insteadOf $val)" ;; esac
  done < <("$sgit" -C "$wt" config --get-regexp '^url\..*\.(pushinsteadof|insteadof)$' 2>/dev/null || true)
  "$sgit" -C "$wt" rev-parse --verify --quiet "refs/heads/$branch^{commit}" > /dev/null || refuse "no local branch $branch"
  [ -f "$run/base.txt" ] || refuse "no base.txt"
  base=$(tr -d '[:space:]' < "$run/base.txt")
  msgs=$("$sgit" -C "$wt" log --format=%B "$base..refs/heads/$branch" 2>/dev/null) || refuse "cannot read the run's commit messages"
  check_text "a commit message" "$msgs" lenient
  cmd=("$sgit" -C "$wt" -c push.followTags=false -c push.pushOption= -c push.recurseSubmodules=no
       push "$url" "refs/heads/$branch:refs/heads/$rb")
else
  [ ${#args[@]} -eq 5 ] || refuse "draft-pr takes exactly <base-repo> <head> <base-branch> <title> <body-file>, got ${#args[@]} arguments"
  base_repo=${args[0]}; head=${args[1]}; base_branch=${args[2]}; title=${args[3]}; body=${args[4]}
  [[ "$base_repo" =~ ^([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]] || refuse "the base repository must be <owner>/<repo>, not $base_repo"
  [ "$(lc "${BASH_REMATCH[1]}")" = "$(lc "$login")" ] || refuse "$base_repo is not owned by $login"
  hb=$head
  case "$head" in
    *:*) hown=${head%%:*}; hb=${head#*:}
         [ "$(lc "$hown")" = "$(lc "$login")" ] || refuse "the head $head is not the owner's" ;;
  esac
  valid_branch "$hb" || refuse "the head must be a plain branch name, not '$head'"
  valid_branch "$base_branch" || refuse "the base must be a plain branch name, not '$base_branch'"
  case "$title" in ''|-*) refuse "the title must not be empty or start with -" ;; esac
  [ "$title" = "${title//$'\n'/}" ] || refuse "the title must be one line"
  [ -f "$body" ] && [ -r "$body" ] || refuse "no readable body file: $body"
  body="$(cd "$(dirname "$body")" && pwd -P)/$(basename "$body")"
  check_text "the title" "$title" strict
  check_text "the body" "$(cat "$body")" strict
  cmd=(gh pr create --draft "--repo=$base_repo" "--head=$head" "--base=$base_branch" "--title=$title" "--body-file=$body")
fi

cmd_str=$(printf '%q ' "${cmd[@]}"); cmd_str=${cmd_str% }
set +e; out=$("${cmd[@]}" 2>&1); rc=$?; set -e
printf '%s\n' "$out"
if [ "$rc" -eq 0 ]; then log "ran, exit 0" "$out"; exit 0; fi
log "ran and failed (exit $rc)" "$out"
echo "auto-action.sh: $action failed (exit $rc)" >&2
exit 1
