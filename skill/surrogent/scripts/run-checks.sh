#!/usr/bin/env bash
# Usage: run-checks.sh <dir> <command...>
# Runs the command in <dir> and prints one line of JSON:
#   {"ok":true|false,"exitCode":n,"logTail":"last 80 lines of stdout and stderr",
#    "changedTracked":["tracked files the command modified", ...]}
# changedTracked is empty when <dir> is not a git work tree.
# Exits 0 when the command passed, 1 when it failed or was refused, 2 on bad usage.
#
# Three layers keep checks local. Layers 1 and 2 prevent accidents; only layer 3
# enforces anything, and only for the listed credential files, the agent sockets
# named below and (on macOS, without their environments; see below) other processes.
#
# 1. Tripwire (advisory). The script a shell will execute is scanned before anything
#    runs: the file argument of bash/sh/zsh/dash/ksh (as in "bash checks.sh"), or the
#    command itself when it is a "#!" script. Ordinary source or test files passed as
#    arguments are never scanned. Comment lines are skipped. A line that names an
#    outward step (publish, deploy, release, upload, push, docker push, coverage
#    upload, gh, curl or wget writes, npm/pnpm publish, twine, cargo publish) refuses
#    the run: ok false, exitCode 126, a "refused" message. A denylist is easy to get
#    around (quoting, variables, make targets, npm scripts), so this only catches
#    honest mistakes; it is not a security boundary.
#
# 2. Credential-free environment (accident prevention, not a boundary). The command
#    runs with a clean
#    environment: only PATH, LANG, LC_*, TERM, TMPDIR, CI, USER, LOGNAME, SHELL,
#    toolchain locations (PNPM_HOME, NVM_DIR, VOLTA_HOME, JAVA_HOME, GOPATH, GOROOT,
#    GOMODCACHE, GOCACHE, RUSTUP_HOME, PYENV_ROOT, VIRTUAL_ENV, CONDA_PREFIX) and the
#    names listed in $SURROGENT_CHECKS_ENV (space-separated) are kept. Credentials are
#    never kept, even when listed: GH_TOKEN, GITHUB_TOKEN, GH_ENTERPRISE_TOKEN,
#    NPM_TOKEN, NODE_AUTH_TOKEN, TWINE_*, CARGO_REGISTRY_TOKEN, AWS_*,
#    GOOGLE_APPLICATION_CREDENTIALS, SSH_AUTH_SOCK, GIT_ASKPASS, ANTHROPIC_API_KEY,
#    and any name containing TOKEN, SECRET, PASSWORD or CREDENTIAL.
#    Also set: GIT_TERMINAL_PROMPT=0; git credential helpers off (GIT_CONFIG_COUNT=1,
#    credential.helper="", and GIT_CONFIG_NOSYSTEM=1 so a system-wide helper such as
#    osxkeychain is not loaded); NPM_CONFIG_USERCONFIG = an empty file.
#    HOME is a fresh temp folder, so tools that look for logins under $HOME
#    (~/.config/gh, ~/.npmrc, ~/.pypirc, ~/.aws, ~/.netrc, ...) do not find them.
#    That is not a boundary: a check can still read the real home by absolute path,
#    which is what layer 3 is for. To keep toolchains working, credential-free caches
#    and installs under the real home are passed by path when they exist and are not
#    already set: PNPM_HOME, NVM_DIR, RUSTUP_HOME, PYENV_ROOT, GOPATH and the npm
#    cache. CARGO_HOME is not passed, because it holds cargo's registry token; cargo
#    downloads crates again instead. SURROGENT_CHECKS_REAL_HOME=1 keeps the real HOME
#    for a toolchain that cannot cope. Credentials in the environment are still
#    removed, but every login file under the real HOME that layer 3 does not cover
#    (all of them where there is no sandbox) is then found by the usual tools.
#
# 3. Credential-path sandbox. The command cannot read, write or connect to (sockets)
#    the paths in the cred_paths registry below, under the real home
#    ($SURROGENT_REAL_HOME, else $HOME; the override exists for tests): ~/.ssh,
#    ~/.gnupg, ~/.aws, ~/.azure, ~/.kube, gh/glab/gcloud/op/hub config, keyrings,
#    pass, the keychain, npm/yarn/pypi/cargo/docker/podman/terraform tokens,
#    .netrc and git credential files. A listed path that is a symlink, or sits under
#    a symlinked folder, is also denied at its resolved target, as is the target of
#    any symlink up to two levels inside a listed folder.
#    - macOS: sandbox-exec with a profile that allows everything else. The home,
#      resolved targets, ancestors and agent socket are passed with -D, never spliced
#      into the profile text. The profile also denies:
#        * renaming or replacing any folder above a protected path or a socket
#          folder, up to and including the home (file-write-unlink and
#          file-write-create on each existing ancestor), so "mv ~/.docker ~/.d2"
#          cannot move a credential out from under its deny. A missing ancestor gets
#          only the file-write-unlink deny: ~/.cargo or ~/.config can still be
#          created, but once created they cannot be moved away either. Other files
#          and folders can still be created and renamed;
#        * in the socket folders: connecting to unix sockets, and creating, removing,
#          renaming or hard-linking anything (file-write-create, file-write-unlink,
#          file-link), so a socket cannot be moved or linked out of the folder and
#          then connected to. The socket folders are ~/Library/Group Containers and
#          ~/Library/Containers (1Password, Secretive and other app agents),
#          ~/.1password, ~/.gnupg (gpg-agent), and the Docker-type daemons
#          ~/.docker/run, ~/.colima, ~/.orbstack and ~/.rd, plus /var/run/docker.sock.
#          A container daemon would let a check mount the home and read everything,
#          so checks cannot use Docker. Other daemon sockets (for example a Podman
#          machine socket under TMPDIR) are not covered;
#        * connecting to SSH agents: the parent's $SSH_AUTH_SOCK (and its resolved
#          target) and the per-user launchd socket folders /private/tmp/com.apple.launchd.*;
#        * writing the repository's git hooks/, info/ and config files (in the git
#          common dir, so also for a worktree), or renaming that dir or any folder
#          above it. The hooks git would run (common hooks/ and any core.hooksPath
#          folder, which may be in the work tree) are also fingerprinted before and
#          after the command; a change fails the run with "checks changed git hooks
#          — needs owner" on every platform, sandbox or not;
#        * process inspection of anything but the command itself and its direct
#          children (process-info*: pid info, executable paths, open files);
#        * mach-lookup of com.apple.SecurityServer, so the keychain cannot be queried.
#      git, node and pnpm work under it.
#      NOT covered on macOS: any same-user process can read the argv AND the full
#      environment of other same-user processes that are not Apple platform binaries
#      (sysctl KERN_PROCARGS2). That includes node and the claude binary, so a check
#      can read ANTHROPIC_API_KEY, GH_TOKEN and the like from the claude process that
#      started it, or from any shell or tool holding them. No sandbox-exec rule
#      mediates that sysctl. Removing credentials from the checks' own environment
#      (layer 2) does not help, because the parent still holds them. So this script
#      warns on stderr (variable names only, never values) when its own inherited
#      environment holds credential variables (every exported name that the
#      credential scrub removes, plus any name containing API_KEY, TOKEN, SECRET,
#      PASSWORD or CREDENTIAL or ending in _KEY; paths such as SSH_AUTH_SOCK are not
#      counted), and SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1
#      turns that warning into a refusal (ok false, exitCode 126). The fix is to keep
#      keys out of the environment: see the README, "Keep your API key out of the
#      environment". Do not put secrets in command-line arguments either.
#    - Linux: bwrap when installed, binding the whole filesystem, masking those paths
#      at their resolved locations (folders with tmpfs, files and the agent socket
#      with /dev/null), in new pid and IPC namespaces with a fresh /proc, so other
#      processes, and their environments, are invisible. Mounts move with a renamed
#      folder, so renaming an ancestor does not unmask anything. The per-user runtime
#      folder ($XDG_RUNTIME_DIR, else /run/user/<uid>) is replaced by an empty tmpfs:
#      it holds the gpg-agent, gnome-keyring and gcr sockets, the session D-Bus (and
#      with it the Secret Service), podman's auth.json and rootless docker's socket,
#      none of which a local check needs. If the checks folder or TMPDIR lies inside
#      it, only gnupg, keyring, gcr, bus, *agent*, containers, docker.sock and podman
#      in it are masked instead. OpenSSH agent folders /tmp/ssh-* owned by the user
#      are masked too. Without bwrap, or where bwrap cannot start, a one-line
#      warning is printed and the checks run without it; then, as when no pid
#      namespace can be made, other processes' environments (/proc/<pid>/environ)
#      are readable and the credential-variable warning above applies too.
#      Not tested here: the development machine has no bwrap.
#    - SURROGENT_CHECKS_NO_SANDBOX=1 turns layer 3 off, with a warning.
#    The command is started through env -i, so neither the sandbox wrapper nor
#    anything it runs inherits the parent's environment.
#
# Network access itself is not blocked by any layer; full network isolation is left
# to the app's sandbox.
set -uo pipefail

if [ $# -lt 2 ] || [ ! -d "$1" ]; then
  echo "usage: run-checks.sh <dir> <command...>" >&2
  exit 2
fi
dir=$1; shift

log=$(mktemp)
fakehome=""
# The command runs in its own process group (see the end of this script). killgroup
# stops that whole group, background processes a check left behind included: TERM,
# then KILL for anything still there. It runs when the command ends, on exit and on
# INT/TERM. A process that starts its own session (setsid) leaves the group and is
# not reached.
pgid=""
killgroup() {
  [ -n "$pgid" ] || return 0
  local g=$pgid; pgid=""
  kill -TERM -- "-$g" 2>/dev/null || return 0
  sleep 0.2
  kill -KILL -- "-$g" 2>/dev/null
  return 0
}
trap 'killgroup; rm -f "$log" "$log.tail"; [ -n "$fakehome" ] && rm -rf "$fakehome"' EXIT
trap 'exit 130' INT TERM

# emit <exit code> <changed files, one per line>: prints the JSON line from $log.
emit() {
  tail -n 80 "$log" > "$log.tail" 2>/dev/null; mv "$log.tail" "$log"
  if command -v node >/dev/null 2>&1; then
    node -e '
      const fs = require("fs");
      const code = Number(process.argv[1]);
      const tail = fs.readFileSync(process.argv[2], "utf8");
      const changed = process.argv[3].split("\n").filter(Boolean);
      process.stdout.write(JSON.stringify({ ok: code === 0, exitCode: code, logTail: tail, changedTracked: changed }) + "\n");
    ' "$1" "$log" "$2"
  elif command -v jq >/dev/null 2>&1; then
    jq -cRs --argjson c "$1" --arg ch "$2" \
      '{ok: ($c == 0), exitCode: $c, logTail: ., changedTracked: ($ch | split("\n") | map(select(length > 0)))}' < "$log"
  else
    echo "run-checks.sh: needs node or jq to write JSON" >&2
    exit 2
  fi
}

# outward <line>: prints why the line would act outward, or nothing.
outward() {
  local l w='(^|[^[:alnum:]_])' e='([^[:alnum:]_]|$)'
  l=$(printf '%s' "$1" | sed -E 's/--release([^[:alnum:]_-]|$)/\1/g')
  if printf '%s' "$l" | grep -Eiq "${w}(publish|deploy|release|upload|push)${e}"; then
    echo "publish, deploy, release, upload or push"
  elif printf '%s' "$l" | grep -Eiq "${w}(twine|codecov|coveralls)${e}"; then
    echo "package or coverage upload"
  elif printf '%s' "$l" | grep -Eiq "${w}gh${e}"; then
    echo "gh"
  elif printf '%s' "$l" | grep -Eiq "${w}(curl|wget)${e}" \
    && printf '%s' "$l" | grep -Eiq -- "(-X|--request|--data|--form|--upload-file|--json|--post-data|--post-file|--method)|(^|[[:space:]])-(d|F|T)([[:space:]]|$)"; then
    echo "curl or wget write"
  fi
}

# script_to_scan <command...>: prints the script file a shell will execute, if any.
script_to_scan() {
  local cmd=$1 base; shift
  base=${cmd##*/}
  case "$base" in
    bash|sh|zsh|dash|ksh)
      while [ $# -gt 0 ]; do
        case "$1" in
          --) shift; break ;;
          -o|+o) [ $# -ge 2 ] || return 0; shift 2; continue ;;
          -*c*|+*c*) [ "${1#--}" = "$1" ] && return 0; shift ;;
          -*|+*) shift ;;
          *) break ;;
        esac
      done
      [ $# -gt 0 ] || return 0
      if [ -f "$1" ]; then printf '%s' "$1"; elif [ -f "$dir/$1" ]; then printf '%s' "$dir/$1"; fi ;;
    *)
      local f=""
      case "$cmd" in */*) if [ -f "$cmd" ]; then f=$cmd; elif [ -f "$dir/$cmd" ]; then f="$dir/$cmd"; fi ;; esac
      [ -n "$f" ] && [ "$(head -c 2 "$f" 2>/dev/null)" = '#!' ] && printf '%s' "$f" ;;
  esac
  return 0
}

f=$(script_to_scan "$@")
if [ -n "$f" ]; then
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    trimmed=${line#"${line%%[![:space:]]*}"}
    case "$trimmed" in ''|'#'*) continue ;; esac
    why=$(outward "$trimmed")
    if [ -n "$why" ]; then
      msg="run-checks.sh: refused: $f line $n acts outward ($why): $trimmed"
      echo "$msg" >&2
      printf '%s\nChecks may only build, lint, type-check and test locally. Remove that line.\n' "$msg" > "$log"
      emit 126 ""
      exit 1
    fi
  done < "$f"
fi

# --- credential-free environment ---
denied() {
  case "$1" in
    GH_TOKEN|GITHUB_TOKEN|GH_ENTERPRISE_TOKEN|NPM_TOKEN|NODE_AUTH_TOKEN|TWINE_*|CARGO_REGISTRY_TOKEN|AWS_*) return 0 ;;
    GOOGLE_APPLICATION_CREDENTIALS|SSH_AUTH_SOCK|GIT_ASKPASS|SSH_ASKPASS|ANTHROPIC_API_KEY) return 0 ;;
    *TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*) return 0 ;;
  esac
  return 1
}
keep=(PATH LANG LC_ALL LC_CTYPE LC_MESSAGES TERM TMPDIR CI USER LOGNAME SHELL
  PNPM_HOME NVM_DIR VOLTA_HOME JAVA_HOME GOPATH GOROOT GOMODCACHE GOCACHE RUSTUP_HOME
  PYENV_ROOT VIRTUAL_ENV CONDA_PREFIX)
# shellcheck disable=SC2206  # word-splitting the name list is intended
keep+=(${SURROGENT_CHECKS_ENV:-})
envargs=()
for name in "${keep[@]}"; do
  case "$name" in ''|*[!A-Za-z0-9_]*) continue ;; esac
  denied "$name" && continue
  if [ -n "${!name+x}" ]; then envargs+=("$name=${!name}"); fi
done

real_home=${HOME:-}

# --- credential-path sandbox (layer 3) ---
# The credential registry, relative to the real home: one entry per line, folders end
# in "/". Add new login locations here; both the macOS and Linux sandboxes read it.
# Names must not contain a double quote or backslash (they go into the profile text).
# This is a denylist on purpose: a home that is denied by default breaks toolchains
# (pnpm store, nvm, rustup, pyenv, Go modules, caches), so known secrets are blocked
# and everything else stays reachable. Anything not listed here is readable.
cred_paths=(
  .ssh/ .gnupg/ .aws/ .azure/ .kube/ .password-store/ .1password/
  .config/gh/ .config/glab-cli/ .config/gcloud/ .config/op/
  .local/share/keyrings/
  "Library/Keychains/" "Library/Application Support/com.github.GitHub/"
  .npmrc .yarnrc.yml .pypirc .netrc .git-credentials .config/git/credentials .config/hub
  .cargo/credentials .cargo/credentials.toml .docker/config.json .config/containers/auth.json
  .terraform.d/credentials.tfrc.json
)
sandbox=()
procs_isolated=0   # 1 when other processes (and their environments) are hidden
sandbox_home=${SURROGENT_REAL_HOME:-$real_home}
if [ -n "$sandbox_home" ] && [ -d "$sandbox_home" ]; then sandbox_home=$(cd "$sandbox_home" && pwd -P); fi
warn() { echo "run-checks.sh: warning: $*" >&2; }

# resolve <path>: prints the path with every symlink resolved (the path must exist).
resolve() {
  if command -v realpath >/dev/null 2>&1; then realpath "$1" 2>/dev/null; return; fi
  local p=$1 t i=0 d
  while [ -L "$p" ] && [ "$i" -lt 40 ]; do
    t=$(readlink "$p"); case "$t" in /*) p=$t ;; *) p="$(dirname "$p")/$t" ;; esac; i=$((i + 1))
  done
  if [ -d "$p" ]; then (cd -P "$p" 2>/dev/null && pwd -P)
  else d=$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P) && printf '%s/%s\n' "$d" "$(basename "$p")"; fi
}
# Symlinked credentials: the sandboxes match resolved paths, so a listed path that is
# a symlink, or sits under a symlinked folder, would escape a deny on its own name.
# For each listed path that exists, its resolved target is denied too, and so is the
# target of any symlink up to two levels inside a listed folder (~/.ssh/id_x -> elsewhere).
# Collected as "d:<path>" (folder) or "f:<path>" (file); only ever passed as parameters.
resolved=()
add_resolved() { # add_resolved <path>
  local r; r=$(resolve "$1") || return 0
  [ -n "$r" ] || return 0
  if [ -d "$r" ]; then resolved+=("d:$r"); elif [ -e "$r" ]; then resolved+=("f:$r"); fi
}
if [ -n "$sandbox_home" ]; then
  for entry in "${cred_paths[@]}"; do
    p="$sandbox_home/${entry%/}"
    [ -e "$p" ] || [ -L "$p" ] || continue
    [ "$(resolve "$p")" != "$p" ] && add_resolved "$p"
    if [ -d "$p" ]; then
      while IFS= read -r l; do add_resolved "$l"; done < <(find "$p/" -maxdepth 2 -type l 2>/dev/null)
    fi
  done
fi
# --- git: hooks, config and info the checks must not change ---
# A hook (or a core.hooksPath setting) planted by a check would run outside every
# sandbox the next time the agent commits. The git common dir (the main .git, also for
# a worktree) is resolved here, outside the sandbox, as an absolute real path; its
# hooks/ and info/ folders and its config files are made unwritable for the checks
# (layer 3), and the hooks git would run are fingerprinted before and after (below).
# Entries are "d:<folder>" or "f:<file>"; only ever passed as parameters.
is_git=0; git_common=""; git_dir=""
git_protect=()
if git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  is_git=1
  git_abs() { (cd "$dir" && g=$(git rev-parse "$1" 2>/dev/null) && cd "$g" 2>/dev/null && pwd -P); }
  git_common=$(git_abs --git-common-dir) || git_common=""
  git_dir=$(git_abs --git-dir) || git_dir=""
  if [ -n "$git_common" ]; then
    git_protect+=("d:$git_common/hooks" "d:$git_common/info" "f:$git_common/config" "f:$git_common/config.lock"
      "f:$git_common/config.worktree" "f:$git_common/config.worktree.lock")
  fi
  if [ -n "$git_dir" ] && [ "$git_dir" != "$git_common" ]; then
    git_protect+=("f:$git_dir/config.worktree" "f:$git_dir/config.worktree.lock")
  fi
fi
# hooks_fingerprint: the core.hooksPath setting and, for the common dir's hooks/ and the
# folder core.hooksPath names (which may be inside the work tree, such as .husky), every
# entry's name, type, executable bit, link target and content hash. Names only of files,
# never their contents, are printed.
hooks_fingerprint() {
  [ "$is_git" -eq 1 ] || return 0
  local hp top d f list
  hp=$(git -C "$dir" config --get core.hooksPath 2>/dev/null) || hp=""
  printf 'core.hooksPath=%s\n' "$hp"
  set --
  [ -n "$git_common" ] && set -- "$git_common/hooks"
  if [ -n "$hp" ]; then
    case "$hp" in
      \~/*) hp="$real_home/${hp#\~/}" ;;
      /*) ;;
      *) top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) && hp="$top/$hp" ;;
    esac
    set -- "$@" "$hp"
  fi
  for d in "$@"; do
    printf 'dir %s\n' "$d"
    if [ ! -e "$d" ] && [ ! -L "$d" ]; then echo absent; continue; fi
    list=$(find -H "$d" -print 2>/dev/null | LC_ALL=C sort)
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if [ -L "$f" ]; then printf 'l %s -> %s\n' "${f#"$d"}" "$(readlink "$f")"
      elif [ -d "$f" ]; then printf 'd %s\n' "${f#"$d"}"
      elif [ -x "$f" ]; then printf 'x %s\n' "${f#"$d"}"
      else printf 'f %s\n' "${f#"$d"}"; fi
    done <<< "$list"
    # Content hashes in one call, without filters (no attribute or config driver runs).
    while IFS= read -r f; do [ -f "$f" ] && printf '%s\n' "$f"; done <<< "$list" \
      | git -C "$dir" hash-object --no-filters --stdin-paths 2>/dev/null
  done
  return 0
}

# Socket folders, relative to the real home: agent and container-daemon sockets live
# here. The sandbox denies connecting to anything under them and creating, removing,
# renaming or hard-linking anything in them (see layer 3 above).
sock_dirs=("Library/Group Containers" "Library/Containers" .1password .gnupg .docker/run .colima .orbstack .rd)
# Ancestors: renaming a folder above a protected path would move the credential out
# from under its deny (mv ~/.docker ~/.d2). Every existing folder between the home and
# each registry entry or socket folder, the home itself, and every folder above a
# resolved target (up to, not including, /) gets a rename and replace deny. A folder
# that does not exist yet gets only the rename (file-write-unlink) deny: a deny on
# creating it would stop a toolchain making it (mkdir ~/.cargo with
# SURROGENT_CHECKS_REAL_HOME=1), but once made it still cannot be moved away.
# Only paths, never profile text.
ancestors=()          # existing: no rename, no replace
missing_ancestors=()  # not there yet: may be created, never renamed
anc_seen=$'\n'
add_ancestor() { # add_ancestor <folder>
  case "$anc_seen" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  anc_seen+="$1"$'\n'
  if [ -d "$1" ]; then ancestors+=("$1"); else missing_ancestors+=("$1"); fi
}
if [ -n "$sandbox_home" ]; then
  add_ancestor "$sandbox_home"
  for entry in "${cred_paths[@]}" "${sock_dirs[@]}"; do
    a=$(dirname "$sandbox_home/${entry%/}")
    while [ "${#a}" -gt "${#sandbox_home}" ]; do add_ancestor "$a"; a=$(dirname "$a"); done
  done
  for r in ${resolved[@]+"${resolved[@]}"}; do
    a=$(dirname "${r#?:}")
    while [ "$a" != / ] && [ "$a" != . ]; do add_ancestor "$a"; a=$(dirname "$a"); done
  done
fi
# The git common dir and the worktree's git dir themselves, and every folder above
# them: "mv .git .g; edit .g/hooks; mv .g .git" must fail at the first step.
for a in "$git_common" "$git_dir"; do
  while [ -n "$a" ] && [ "$a" != / ] && [ "$a" != . ]; do add_ancestor "$a"; a=$(dirname "$a"); done
done
# The parent's SSH agent socket, for the sandbox to block (the variable itself is
# never passed to checks). Canonical folder plus the resolved target of a symlink.
agent_socks=()
if [ -n "${SSH_AUTH_SOCK:-}" ]; then
  d=$(cd -P "$(dirname "$SSH_AUTH_SOCK")" 2>/dev/null && pwd -P) && agent_socks+=("$d/$(basename "$SSH_AUTH_SOCK")")
  r=$(resolve "$SSH_AUTH_SOCK") && [ -n "$r" ] && agent_socks+=("$r")
fi

if [ "${SURROGENT_CHECKS_NO_SANDBOX:-}" = "1" ]; then
  warn "SURROGENT_CHECKS_NO_SANDBOX=1: checks can read credential files under $sandbox_home"
elif [ -z "$sandbox_home" ]; then
  warn "no home folder known; checks run without the credential-path sandbox"
elif [ "$(uname -s)" = Darwin ]; then
  if [ -x /usr/bin/sandbox-exec ]; then
    # The profile text is built only from the constant names above and parameter
    # names; the home, resolved targets and agent socket arrive as -D parameters.
    params=(-D "REAL_HOME=$sandbox_home")
    profile='(version 1)
(allow default)
(deny file-read* file-write* network-outbound'
    for entry in "${cred_paths[@]}"; do
      case "$entry" in *'"'*|*\\*) continue ;; esac
      case "$entry" in
        */) profile+=$'\n  (subpath (string-append (param "REAL_HOME") "/'"${entry%/}"'"))' ;;
        *) profile+=$'\n  (literal (string-append (param "REAL_HOME") "/'"$entry"'"))' ;;
      esac
    done
    i=0
    for r in ${resolved[@]+"${resolved[@]}"}; do
      params+=(-D "CRED_$i=${r#?:}")
      case "$r" in d:*) profile+=$'\n  (subpath (param "CRED_'$i'"))' ;; *) profile+=$'\n  (literal (param "CRED_'$i'"))' ;; esac
      i=$((i + 1))
    done
    profile+=')'
    # No renaming or replacing a folder above a protected path (rename needs
    # file-write-unlink on its source, so that alone stops the move; file-write-create
    # stops something else being moved into the folder's place).
    # (A deny with no filter would deny everything, so it is only added with paths.)
    if [ ${#ancestors[@]} -gt 0 ]; then
      profile+=$'\n(deny file-write-unlink file-write-create'
      i=0
      for a in "${ancestors[@]}"; do
        params+=(-D "ANC_$i=$a"); profile+=$'\n  (literal (param "ANC_'$i'"))'; i=$((i + 1))
      done
      profile+=')'
    fi
    # Git hooks, info and config files: never written by a check (reads stay allowed).
    if [ ${#git_protect[@]} -gt 0 ]; then
      profile+=$'\n(deny file-write*'
      i=0
      for g in "${git_protect[@]}"; do
        params+=(-D "GIT_$i=${g#?:}")
        case "$g" in d:*) profile+=$'\n  (subpath (param "GIT_'$i'"))' ;; *) profile+=$'\n  (literal (param "GIT_'$i'"))' ;; esac
        i=$((i + 1))
      done
      profile+=')'
    fi
    if [ ${#missing_ancestors[@]} -gt 0 ]; then
      profile+=$'\n(deny file-write-unlink'
      i=0
      for a in "${missing_ancestors[@]}"; do
        params+=(-D "MANC_$i=$a"); profile+=$'\n  (literal (param "MANC_'$i'"))'; i=$((i + 1))
      done
      profile+=')'
    fi
    # Agent and daemon sockets: the socket folders (app agents, gpg, Docker-type
    # daemons), the system Docker socket, the per-user launchd socket folders, and the
    # parent's SSH agent socket.
    profile+=$'\n(deny network-outbound (regex #"^/private/tmp/com\\.apple\\.launchd\\.[^/]+/")'
    profile+=$'\n  (literal "/private/var/run/docker.sock") (literal "/var/run/docker.sock")'
    socks=""
    for s in "${sock_dirs[@]}"; do
      socks+=$'\n  (subpath (string-append (param "REAL_HOME") "/'"$s"'"))'
    done
    profile+=$socks
    i=0
    for s in ${agent_socks[@]+"${agent_socks[@]}"}; do
      params+=(-D "AGENT_SOCK_$i=$s"); profile+=$'\n  (literal (param "AGENT_SOCK_'$i'"))'; i=$((i + 1))
    done
    profile+=')'
    # Nothing in a socket folder can be created, removed, renamed or hard-linked, so a
    # socket (or the folder holding it) cannot be moved or linked out and connected to.
    profile+=$'\n(deny file-write-unlink file-write-create file-link'"$socks"')'
    # No inspecting other processes (pid info, paths, open files); own children are fine.
    profile+=$'\n(deny process-info*)\n(allow process-info* (target self))\n(allow process-info* (target children))'
    profile+=$'\n(deny mach-lookup (global-name "com.apple.SecurityServer"))'
    sandbox=(/usr/bin/sandbox-exec "${params[@]}" -p "$profile")
  else
    warn "sandbox-exec not found; checks run without the credential-path sandbox"
  fi
elif command -v bwrap >/dev/null 2>&1; then
  bw=(bwrap --dev-bind / / --die-with-parent)
  isolate=(--unshare-pid --proc /proc --unshare-ipc)
  if bwrap --dev-bind / / "${isolate[@]}" true >/dev/null 2>&1; then
    sandbox=("${bw[@]}" "${isolate[@]}"); procs_isolated=1
  elif bwrap --dev-bind / / true >/dev/null 2>&1; then
    warn "bwrap cannot create a pid namespace here; checks can see other processes"
    sandbox=("${bw[@]}")
  else
    warn "bwrap cannot start here; checks run without the credential-path sandbox"
  fi
  if [ ${#sandbox[@]} -gt 0 ]; then
    # The per-user runtime folder: agent sockets (gpg, gnome-keyring, gcr), the session
    # D-Bus (Secret Service), podman auth and rootless docker. Replaced whole by an
    # empty tmpfs, unless the checks folder or TMPDIR is inside it; then only the
    # known entries are masked. Any other mask under a replaced folder is skipped,
    # because bwrap would have to create its parent inside the empty tmpfs.
    rt=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    rt_whole=""
    inside() { case "$1/" in "$2"/*) return 0 ;; esac; return 1; }
    if [ -d "$rt" ] && rt=$(resolve "$rt") && [ -n "$rt" ] && [ "$rt" != / ]; then
      dir_abs=$(cd "$dir" && pwd -P); tmp_abs=$(resolve "${TMPDIR:-/tmp}") || tmp_abs=""
      if inside "$dir_abs" "$rt" || { [ -n "$tmp_abs" ] && inside "$tmp_abs" "$rt"; }; then
        for e in "$rt"/gnupg "$rt"/keyring "$rt"/gcr "$rt"/bus "$rt"/*agent* "$rt"/containers "$rt"/docker.sock "$rt"/podman; do
          if [ -d "$e" ] && [ ! -L "$e" ]; then sandbox+=(--tmpfs "$e"); elif [ -e "$e" ]; then sandbox+=(--ro-bind /dev/null "$e"); fi
        done
      else
        sandbox+=(--tmpfs "$rt"); rt_whole=$rt
      fi
    fi
    # OpenSSH's own agent folders (/tmp/ssh-XXXX/agent.<pid>) that belong to this user.
    sshdirs=()
    for d in /tmp/ssh-*; do [ -d "$d" ] && [ -O "$d" ] && [ ! -L "$d" ] && sshdirs+=("$(resolve "$d")"); done
    mask() { # mask d|f <path>
      if [ -n "$rt_whole" ] && inside "$2" "$rt_whole"; then return 0; fi
      if [ "$1" = d ]; then sandbox+=(--tmpfs "$2"); else sandbox+=(--ro-bind /dev/null "$2"); fi
    }
    for d in ${sshdirs[@]+"${sshdirs[@]}"}; do [ -n "$d" ] && mask d "$d"; done
    # Mounts follow symlinks, so each listed path is masked at its resolved location.
    for entry in "${cred_paths[@]}"; do
      p="$sandbox_home/${entry%/}"
      [ -e "$p" ] || continue
      r=$(resolve "$p") || continue
      if [ -d "$r" ]; then mask d "$r"; elif [ -f "$r" ]; then mask f "$r"; fi
    done
    for r in ${resolved[@]+"${resolved[@]}"}; do
      case "$r" in d:*) mask d "${r#d:}" ;; *) mask f "${r#f:}" ;; esac
    done
    for s in ${agent_socks[@]+"${agent_socks[@]}"}; do
      [ -S "$s" ] || continue
      skip=0; for d in ${sshdirs[@]+"${sshdirs[@]}"}; do inside "$s" "$d" && skip=1; done
      [ "$skip" -eq 1 ] || mask f "$s"
    done
    # Git hooks, info and config files read-only (bind mounts cannot be renamed away).
    # Untested, like the rest of the bwrap path; a missing hooks folder cannot be
    # mounted, so its creation is caught only by the hooks fingerprint.
    for g in ${git_protect[@]+"${git_protect[@]}"}; do
      p=${g#?:}
      if [ -e "$p" ] && [ ! -L "$p" ]; then sandbox+=(--ro-bind "$p" "$p"); fi
    done
  fi
else
  warn "bwrap not found; checks run without the credential-path sandbox"
fi

# --- credentials in the parent's environment ---
# They are already removed from the checks' environment, but this script inherited
# them, so the processes that started it (claude, a shell) hold them too. Where other
# processes are visible (macOS always: KERN_PROCARGS2 returns the environment of any
# same-user non-Apple binary, claude included; Linux without a pid namespace:
# /proc/<pid>/environ), a check can read them there. Names only, never values.
# Every exported name is checked with the scrub's own denied() test plus the usual key
# shapes. Paths to sockets and helper programs are not secrets. ${!name:+x} tests
# for a value without expanding it, so even "bash -x run-checks.sh" never traces one.
parent_creds=()
while IFS= read -r name; do
  case "$name" in
    SSH_AUTH_SOCK|GIT_ASKPASS|SSH_ASKPASS) continue ;;
    *API_KEY*|*_KEY|*TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*) ;;
    *) denied "$name" || continue ;;
  esac
  [ -n "${!name:+x}" ] && parent_creds+=("$name")
done < <(compgen -e)
if [ ${#parent_creds[@]} -gt 0 ] && [ "$procs_isolated" -eq 0 ]; then
  creds_msg="credential variables are set in the environment that started the checks: ${parent_creds[*]}. They are removed from the checks' own environment, but the parent processes (claude, your shell) still hold them, and on this system a check can read another process's environment. Keep keys out of the environment instead (README: \"Keep your API key out of the environment\"; macOS Keychain plus Claude Code's apiKeyHelper, gh auth login)."
  if [ "${SURROGENT_REQUIRE_CLEAN_PARENT_ENV:-}" = "1" ]; then
    echo "run-checks.sh: refused: $creds_msg" >&2
    printf 'run-checks.sh: refused (SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1): credential variables in the parent environment: %s\n' \
      "${parent_creds[*]}" > "$log"
    emit 126 ""
    exit 1
  fi
  warn "$creds_msg Set SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1 to refuse instead."
fi

if [ "${SURROGENT_CHECKS_REAL_HOME:-}" = "1" ] && [ -n "$real_home" ]; then
  envargs+=("HOME=$real_home")
else
  fakehome=$(mktemp -d)
  envargs+=("HOME=$fakehome")
  # set_if_dir <name> <path>: pass a credential-free toolchain location by path.
  set_if_dir() { if [ -z "${!1:-}" ] && [ -n "$real_home" ] && [ -d "$2" ]; then envargs+=("$1=$2"); fi; }
  if [ -d "$real_home/Library/pnpm" ]; then set_if_dir PNPM_HOME "$real_home/Library/pnpm"
  else set_if_dir PNPM_HOME "$real_home/.local/share/pnpm"; fi
  set_if_dir NVM_DIR "$real_home/.nvm"
  set_if_dir RUSTUP_HOME "$real_home/.rustup"
  set_if_dir PYENV_ROOT "$real_home/.pyenv"
  set_if_dir GOPATH "$real_home/go"
  if [ -n "$real_home" ] && [ -d "$real_home/.npm" ]; then envargs+=("NPM_CONFIG_CACHE=$real_home/.npm"); fi
fi
: > "$log.npmrc"
trap 'killgroup; rm -f "$log" "$log.tail" "$log.npmrc"; [ -n "$fakehome" ] && rm -rf "$fakehome"' EXIT
envargs+=(GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
  "NPM_CONFIG_USERCONFIG=$log.npmrc")

tracked() { git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null; }
before=""
[ "$is_git" -eq 1 ] && before=$(tracked)
hooks_before=""
[ "$is_git" -eq 1 ] && hooks_before=$(hooks_fingerprint)

# set -m starts the background job in a process group of its own (its leader's pid),
# so killgroup can stop everything the command started once it returns.
set -m
(cd "$dir" && exec env -i "${envargs[@]}" ${sandbox[@]+"${sandbox[@]}"} "$@") >"$log" 2>&1 </dev/null &
pgid=$!
set +m
wait "$pgid"
code=$?
killgroup

changed=""
if [ "$is_git" -eq 1 ]; then
  after=$(tracked)
  if [ "$after" != "$before" ]; then
    # Paths whose status line is new or different after the command.
    changed=$(comm -13 <(printf '%s\n' "$before" | LC_ALL=C sort) <(printf '%s\n' "$after" | LC_ALL=C sort) \
      | sed -E 's/^.. //; s/^.* -> //' | sed '/^$/d')
  fi
fi

# Changed hooks (in .git where the sandbox could not stop it, or in a core.hooksPath
# folder inside the work tree) would run unsandboxed on the next commit: fail, and
# say that the owner must look before anything else runs git here.
if [ "$is_git" -eq 1 ] && [ "$(hooks_fingerprint)" != "$hooks_before" ]; then
  hooks_msg="checks changed git hooks — needs owner"
  echo "run-checks.sh: $hooks_msg" >&2
  printf '\nrun-checks.sh: the git hooks or core.hooksPath changed while the checks ran. Run no git commit or other git command in %s until the owner has looked.\nrun-checks.sh: %s\n' \
    "$dir" "$hooks_msg" >> "$log"
  emit 126 "$changed"
  exit 1
fi

emit "$code" "$changed"
[ "$code" -eq 0 ] && exit 0
exit 1
