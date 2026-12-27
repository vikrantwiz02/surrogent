#!/usr/bin/env bash
# Usage: run-checks.sh <dir> <command...>
# Runs the command in <dir> and prints one line of JSON:
#   {"ok":true|false,"exitCode":n,"logTail":"last 80 lines of stdout and stderr",
#    "changedTracked":["tracked files the command modified", ...],
#    "notes":["checks created the hooks dir <path>", ...]}   (notes only when there are any)
# changedTracked is empty when <dir> is not a git work tree.
# Exits 0 when the command passed, 1 when it failed or was refused, 2 on bad usage.
#
# Threat model (stage 0). This is protection against accidents and a hurdle for an
# attacker, not a security boundary against hostile project code; running a repository's
# checks here carries roughly the risk of running its tests by hand. Stage 1 moves checks
# into a deny-by-default container or VM.
# Enforced (macOS): credential paths unreadable; writes allowlisted (work tree, temp,
# the repository's check cache); git dirs and every .git in the work tree read-only; no
# mounts, disk images, LaunchServices or Apple Events; hooks never run through the
# agent (safe-git.sh), git changes caught afterwards and recorded in the needs-owner
# marker. This script never writes, removes or copies anything in the work tree.
# Not enforced: a process that calls setsid survives the run and can keep changing the
# work tree afterwards; other macOS services may still start programs outside the
# sandbox; reads beyond the credential denylist; the network; Linux is partial and
# untested; a nested repository reached through an untracked symlinked folder is not
# fingerprinted.
#
# Three layers keep checks local. Layers 1 and 2 prevent accidents; layer 3 enforces.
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
#    RUSTUP_HOME, PYENV_ROOT, VIRTUAL_ENV, CONDA_PREFIX) and the
#    names listed in $SURROGENT_CHECKS_ENV (space-separated) are kept. Credentials are
#    never kept, even when listed: GH_TOKEN, GITHUB_TOKEN, GH_ENTERPRISE_TOKEN,
#    NPM_TOKEN, NODE_AUTH_TOKEN, TWINE_*, CARGO_REGISTRY_TOKEN, AWS_*,
#    GOOGLE_APPLICATION_CREDENTIALS, SSH_AUTH_SOCK, GIT_ASKPASS, ANTHROPIC_API_KEY,
#    and any name containing TOKEN, SECRET, PASSWORD or CREDENTIAL.
#    Also set: GIT_TERMINAL_PROMPT=0; git credential helpers off (GIT_CONFIG_COUNT=1,
#    credential.helper="", and GIT_CONFIG_NOSYSTEM=1 so a system-wide helper such as
#    osxkeychain is not loaded); NPM_CONFIG_USERCONFIG=/dev/null (empty).
#    HOME is a fresh temp folder, so tools that look for logins under $HOME
#    (~/.config/gh, ~/.npmrc, ~/.pypirc, ~/.aws, ~/.netrc, ...) do not find them.
#    That is not a boundary: a check can still read the real home by absolute path,
#    which is what layer 3 is for. Toolchains installed under the real home are passed
#    by path when they exist and are not already set: NVM_DIR, RUSTUP_HOME and
#    PYENV_ROOT, which are only read. PNPM_HOME and GOPATH are not passed in this mode
#    (they point into the real home, which is not writable). In both modes every tool
#    cache points into the checks' own cache, $SURROGENT_CHECK_CACHE (default
#    ~/.surrogent/check-cache, made private if missing): XDG_CACHE_HOME, the npm cache,
#    the pnpm store, YARN_CACHE_FOLDER, GOCACHE, GOMODCACHE, CARGO_HOME (PATH and
#    RUSTUP_HOME unchanged), GRADLE_USER_HOME, Maven's local repository (MAVEN_OPTS),
#    PIP_CACHE_DIR, UV_CACHE_DIR, PLAYWRIGHT_BROWSERS_PATH and BUN_INSTALL_CACHE_DIR;
#    the parent's values for these are never passed. SURROGENT_CHECKS_REAL_HOME=1
#    keeps the real HOME (read-only, layer 3) for a toolchain that cannot cope; it is
#    refused on Linux (see layer 3). Credentials in the environment are still removed,
#    but every login file under the real HOME that layer 3 does not cover (all of them
#    where there is no sandbox) is then found by the usual tools.
#
# 3. Sandbox. macOS: sandbox-exec. Linux: bwrap when installed (partial; see below).
#    Writes are denied by default. The command may write only:
#      - the work tree: <dir> and its git toplevel, but never the git dir, the common
#        dir or the worktree's .git gitfile;
#      - temp: $TMPDIR, the temp HOME, /tmp (/private/tmp) and, on macOS, this user's
#        temp folder (getconf DARWIN_USER_TEMP_DIR, …/T; not its siblings C/ and X/).
#        Checks get TMPDIR set to a short folder of their own (/tmp/sgc.*) that is
#        removed when they end, with a mktemp on macOS that honours it;
#      - /dev/null, /dev/zero, /dev/tty, /dev/ttys*, /dev/fd/*, /dev/ptmx,
#        /dev/random, /dev/urandom and /dev/dtracehelper;
#      - the repository's folder in the checks' own cache ($SURROGENT_CHECK_CACHE,
#        default ~/.surrogent/check-cache, then a hash of the repository; unused for
#        14 days, it is removed). Only
#        checks, inside this sandbox, ever run what is in it, so poisoning it can only
#        affect later checks of the same repository. Checked before use (see below).
#    Never readable or writable: this script's private folder (the log and the JSON
#    tail), except the log's metadata. No mounting or unmounting (hdiutil attach over a
#    protected folder), no preference writes, and no mach-lookup of LaunchServices
#    (open), Apple Events (osascript) or the disk image and DiskArbitration services
#    (hdiutil attach -nomount).
#    The real home is read-only in every mode, its shared caches included (~/.cache,
#    ~/.npm, ~/.cargo, ~/go/pkg, ~/.m2, ~/.gradle, ~/Library/Caches, ...): the owner's
#    own tools later run the code in them.
#    Never writable, in any mode, even inside an allowed folder: shell startup files
#    (~/.zshrc, ~/.zshenv, ~/.zprofile, ~/.zlogin, ~/.bashrc, ~/.bash_profile,
#    ~/.profile and similar, ~/.config/fish), ~/.gitconfig, ~/.config/git,
#    ~/Library/LaunchAgents, every bin folder (each folder on PATH that is not inside
#    the work tree, ~/bin, ~/.local/bin, ~/.cargo/bin, ~/go/bin, ~/.bun/bin and
#    similar, /usr/local/bin, /opt/homebrew/bin), the run folder ($SURROGENT_RUN_DIR,
#    except the work tree inside it), the needs-owner marker, the state folder, and,
#    when <dir> is a git work tree, every path component named .git under the work
#    tree (a submodule's gitfile, a nested repository, a new .git anywhere).
#    Rule order matters, and was established by experiment on macOS 27 (see the
#    profile below). SURROGENT_CHECKS_TEST_TMPDIR_ONLY=1 narrows temp to $TMPDIR
#    alone (it only takes permissions away; the tests use it to put a fake home
#    outside every writable folder).
#    The command also cannot read, write or connect to (sockets) the paths in the
#    cred_paths registry below, under the real home ($SURROGENT_REAL_HOME, else $HOME;
#    the override exists for tests): ~/.ssh, ~/.gnupg, ~/.aws, ~/.azure, ~/.kube,
#    gh/glab/gcloud/op/hub config, keyrings, pass, the keychain,
#    npm/yarn/pypi/cargo/docker/podman/terraform tokens, .netrc and git credential
#    files. A listed path that is a symlink, or sits under a symlinked folder, is also
#    denied at its resolved target, as is the target of any symlink up to two levels
#    inside a listed folder.
#    - macOS: sandbox-exec. Every path is passed with -D, never spliced into the
#      profile text. The profile also denies:
#        * renaming or replacing any folder above a protected path, a socket folder,
#          the git dir or the work tree, up to and including the home
#          (file-write-unlink and file-write-create on each existing ancestor), so
#          "mv ~/.docker ~/.d2" cannot move a credential out from under its deny. A
#          missing ancestor gets only the file-write-unlink deny: it can be created,
#          but once created it cannot be moved away either;
#        * in the socket folders: connecting to unix sockets, and creating, removing,
#          renaming or hard-linking anything (file-write-create, file-write-unlink,
#          file-link), so a socket cannot be moved or linked out of the folder and
#          then connected to. The socket folders are ~/Library/Group Containers and
#          ~/Library/Containers (1Password, Secretive and other app agents),
#          ~/.1password, ~/.gnupg (gpg-agent), and the Docker-type daemons
#          ~/.docker/run, ~/.colima, ~/.orbstack, ~/.rd and ~/.lima, plus
#          /var/run/docker.sock. A container daemon would let a check mount the home
#          and read everything, so checks cannot use Docker. Other daemon sockets (for
#          example a Podman machine socket under TMPDIR) are not covered;
#        * connecting to SSH agents: the parent's $SSH_AUTH_SOCK (and its resolved
#          target) and the per-user launchd socket folders /private/tmp/com.apple.launchd.*;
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
#      PASSWORD or CREDENTIAL or ending in _KEY; paths such as SSH_AUTH_SOCK, and
#      non-secret names such as AWS_REGION, AWS_DEFAULT_REGION, AWS_PROFILE,
#      AWS_SDK_LOAD_CONFIG, TOKENIZERS_PARALLELISM, *_USERNAME, *_USER, *_TOKEN_URL,
#      *_KEY_ID and *_ENDPOINT, are not counted; AWS_ACCESS_KEY_ID is, as half of a
#      key pair), and SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1
#      turns that warning into a refusal (ok false, exitCode 126). The fix is to keep
#      keys out of the environment: see the README, "Keep secrets out of the
#      environment". Do not put secrets in command-line arguments either.
#    - Linux: bwrap when installed: the whole filesystem read-only (--ro-bind / /),
#      /dev as a device bind, writable binds for the same allowlist, read-only binds
#      again for the git dirs, every existing .git in the work tree, the run folder
#      and the state folder (where they exist) and the existing bin folders, startup
#      files and other never-writable paths inside an allowed folder. These only
#      cover paths that exist: a .git a check creates is not covered, and with a
#      writable real home a missing startup file could be created, so
#      SURROGENT_CHECKS_REAL_HOME=1 is refused on Linux. The
#      credential paths are masked at their resolved locations (folders with tmpfs,
#      files and the agent socket with /dev/null), in new pid and IPC namespaces
#      with a fresh /proc, so other processes, and their environments, are
#      invisible. Mounts move with a renamed folder, so renaming an ancestor does not
#      unmask anything. The per-user runtime folder ($XDG_RUNTIME_DIR, else
#      /run/user/<uid>) is replaced by an empty tmpfs: it holds the gpg-agent,
#      gnome-keyring and gcr sockets, the session D-Bus (and with it the Secret
#      Service), podman's auth.json and rootless docker's socket, none of which a
#      local check needs. If the checks folder or TMPDIR lies inside it, only gnupg,
#      keyring, gcr, bus, *agent*, containers, docker.sock and podman in it are
#      masked instead. OpenSSH agent folders /tmp/ssh-* owned by the user are masked
#      too. Without bwrap, or where bwrap cannot start, a one-line warning is printed
#      and the checks run without it; then, as when no pid namespace can be made,
#      other processes' environments (/proc/<pid>/environ) are readable and the
#      credential-variable warning above applies too.
#      Not tested here: the development machine has no bwrap.
#    - SURROGENT_CHECKS_NO_SANDBOX=1 turns layer 3 off, with a warning.
#    The command is started through env -i, so neither the sandbox wrapper nor
#    anything it runs inherits the parent's environment.
#
# The checks get the caller's PATH with only its absolute entries. This script resolves
# git and node from it once at start (not from a folder checks may write), then runs its
# own commands with PATH=/usr/bin:/bin:/usr/sbin:/sbin. The checks also get
# NO_UPDATE_NOTIFIER=1 and npm_config_update_notifier=false.
#
# Git. Every git command this script runs itself (outside the sandbox) has
# core.fsmonitor off, and status, ls-files and hash-object also run with
# core.hooksPath=/dev/null, submodule.recurse=false, core.sshCommand=false,
# protocol.file.allow=never, GIT_CONFIG_GLOBAL=/dev/null and GIT_CONFIG_NOSYSTEM=1 (and
# status with --ignore-submodules=all), so a planted fsmonitor, hook or filter never
# runs here. (rev-parse and config --get, which run no hook, fsmonitor or
# filter, keep the normal config: they must see the real core.hooksPath and
# safe.directory.) Before the command, the absolute git dir, common dir (real paths) and
# hooks path (git rev-parse --git-path hooks) are recorded; afterwards they are resolved
# again before any other git command runs. If any differs, or the fixed fingerprint (the
# core.hooksPath setting, the common hooks/ folder, a hooks folder outside the work tree,
# and every entry named .git in the work tree, found with find -P, capped) differs, the
# run fails with
# "checks changed git hooks — needs owner", on every platform, sandbox or not. A hooks
# folder inside the work tree (core.hooksPath=.husky/_, gitignored, made by husky's
# install step) that did not exist before and does after is allowed and listed in
# "notes" ("checks created the hooks dir <path>"); safe-git.sh never runs hooks. Any
# change to one that existed, or a symlink on the way to it, means needs owner. Files
# read after the command are read only if they are regular files, never through a
# symlink, and under a time limit (a FIFO cannot hang this script).
#
# Needs-owner marker. When the run fails with "checks changed git hooks — needs owner",
# or the command is the no-checks script (exit 2, last line "no test command"), this
# script (outside the sandbox) writes a marker file whose first line is that reason:
# $SURROGENT_RUN_DIR/needs-owner when SURROGENT_RUN_DIR is set, else
# <state>/needs-owner-<key>, where <state> is $SURROGENT_STATE_DIR (default
# ~/.surrogent/state) and <key> is the real path of $SURROGENT_MARKER_REPO (default: the
# git toplevel of <dir>, else <dir>) with every character outside A-Za-z0-9._ replaced
# by "-". record-round.sh and `surrogent-brain next` stop the run for the owner when it
# exists. Checks cannot write or remove it (layer 3). Only the owner deletes it. A
# symlink at the marker path or a marker folder reached through one is refused (a
# warning instead), so the marker is never written through a link.
#
# Stopping. The command runs in a process group of its own; when it ends, on exit and on
# INT/TERM, the whole group is stopped (TERM, then KILL). A watcher outside that group
# checks every second that this script is still alive; if it was killed (SIGKILL cannot
# be trapped), the watcher stops the group the same way and removes the temp files.
#
# Network access itself is not blocked by any layer; full network isolation is left
# to the app's sandbox.
set -uo pipefail

if [ $# -lt 2 ] || [ ! -d "$1" ]; then
  echo "usage: run-checks.sh <dir> <command...>" >&2
  exit 2
fi
dir=$1; shift
# The checks get the caller's PATH with only its absolute entries (a relative one, "." or
# "bin", would pick up files from the current folder). This script itself resolves git
# and node from that PATH once, now, and then runs on the system folders only, so a bin
# folder in the work tree that is on the caller's PATH (and that checks can write) never
# supplies a command this script runs afterwards (tail, sed, find, ...).
checks_path=""
IFS=: read -r -a path_in <<< "${PATH:-}"
for p in ${path_in[@]+"${path_in[@]}"}; do case "$p" in /*) checks_path="${checks_path:+$checks_path:}$p" ;; esac; done
git_bin=$(PATH=$checks_path command -v git 2>/dev/null) || git_bin=""
case "$git_bin" in /*) ;; *) git_bin=/usr/bin/false ;; esac
node_bin=$(PATH=$checks_path command -v node 2>/dev/null) || node_bin=""
case "$node_bin" in /*) ;; *) node_bin="" ;; esac
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
work=$(cd "$dir" && pwd -P)
real_home=${HOME:-}
real_mode=0   # 1 with SURROGENT_CHECKS_REAL_HOME=1: the checks keep the real HOME
if [ "${SURROGENT_CHECKS_REAL_HOME:-}" = "1" ] && [ -n "$real_home" ]; then real_mode=1; fi

# This script's private folder: the log and the JSON tail. It is in
# the temp area checks may write, so the sandbox denies it to them entirely (no reading,
# writing, listing, renaming or replacing it or the folders above it); the checks'
# output reaches the log through a descriptor opened here, outside the sandbox.
ptmp=${TMPDIR:-/tmp}; [ -d "$ptmp" ] || ptmp=/tmp
priv=$(mktemp -d "${ptmp%/}/run-checks-priv.XXXXXX") || { echo "run-checks.sh: cannot make a private temp folder" >&2; exit 2; }
priv=$(cd "$priv" && pwd -P) && chmod 700 "$priv"
log="$priv/log"; : > "$log"
# The checks' own TMPDIR: private to this run and removed when it ends, so throwaway
# installs a check makes there (a venv from mktemp -d, say) never pile up in the temp
# folder. It is separate from $priv, which checks may not touch.
# It lives under /tmp with a short name: Unix socket paths are limited to about 104 bytes,
# and tools that make sockets in TMPDIR (Python's multiprocessing, so black) fail under
# the long per-user temp folder. Only in the tests' TMPDIR-only mode is $TMPDIR used.
cbase=/tmp
if [ "${SURROGENT_CHECKS_TEST_TMPDIR_ONLY:-}" = "1" ] || [ ! -d /tmp ] || [ ! -w /tmp ]; then cbase=$ptmp; fi
ctmp=$(mktemp -d "${cbase%/}/sgc.XXXXXX") || { echo "run-checks.sh: cannot make a temp folder for the checks" >&2; rm -rf "$priv"; exit 2; }
ctmp=$(cd "$ctmp" && pwd -P) && chmod 700 "$ctmp"
# macOS's mktemp ignores TMPDIR (it uses the user temp folder), so checks get one that
# honours it, first on their PATH; with a template of its own, the real one runs unchanged.
if [ "$(uname -s)" = Darwin ] && mkdir "$ctmp/.bin" 2>/dev/null; then
  cat > "$ctmp/.bin/mktemp" <<'MKTEMP'
#!/bin/sh
for a in "$@"; do case "$a" in *XXX*) exec /usr/bin/mktemp "$@" ;; esac; done
flags=""; prefix=tmp
while [ $# -gt 0 ]; do
  case "$1" in
    -d|-q|-u) flags="$flags $1" ;;
    -dq|-qd) flags="$flags -d -q" ;;
    -t) [ $# -ge 2 ] || exec /usr/bin/mktemp "$@"; prefix=$2; shift ;;
    *) exec /usr/bin/mktemp "$@" ;;
  esac
  shift
done
# shellcheck disable=SC2086
exec /usr/bin/mktemp $flags "${TMPDIR:-/tmp}/$prefix.XXXXXXXXXX"
MKTEMP
  chmod 755 "$ctmp/.bin/mktemp" && checks_path="$ctmp/.bin${checks_path:+:$checks_path}"
fi
fakehome=""
# The command runs in its own process group (see the end of this script). killgroup
# stops that whole group, background processes a check left behind included: TERM,
# then KILL for anything still there. It runs when the command ends, on exit and on
# INT/TERM. A process that starts its own session (setsid) leaves the group and is
# not reached. It also stops the watcher, which handles the case where this script is
# killed with SIGKILL and none of this runs.
pgid=""; watcher=""
killgroup() {
  if [ -n "$watcher" ]; then
    kill -KILL -- "-$watcher" 2>/dev/null || kill -KILL "$watcher" 2>/dev/null
    watcher=""
  fi
  [ -n "$pgid" ] || return 0
  local g=$pgid; pgid=""
  kill -TERM -- "-$g" 2>/dev/null || return 0
  sleep 0.2
  kill -KILL -- "-$g" 2>/dev/null
  return 0
}
# rmtree <folder>: removes it, read-only files and folders included (Go's module cache is read-only).
rmtree() { [ -n "$1" ] && [ -e "$1" ] || return 0; chmod -R u+w "$1" 2>/dev/null; rm -rf "$1"; }
cleanup_files() { rm -rf "$priv"; rmtree "$ctmp"; if [ -n "$fakehome" ]; then rmtree "$fakehome"; fi; }
trap 'killgroup; cleanup_files' EXIT
trap 'exit 130' INT TERM

# emit <exit code> <changed files, one per line>: prints the JSON line from $log.
# A log that is no longer a plain file (replaced by a symlink) is never read. $notes
# (one per line) become a "notes" array when set.
notes=""
emit() {
  local t; t=$(mktemp "$priv/tail.XXXXXX") || exit 2
  if [ -f "$log" ] && [ ! -L "$log" ]; then tail -n 80 "$log" > "$t" 2>/dev/null
  else printf 'run-checks.sh: the log is no longer a plain file (replaced by the checks?); it is not shown\n' > "$t"; fi
  if [ -n "$node_bin" ]; then
    "$node_bin" -e '
      const fs = require("fs");
      const code = Number(process.argv[1]);
      const tail = fs.readFileSync(process.argv[2], "utf8");
      const changed = process.argv[3].split("\n").filter(Boolean);
      const notes = process.argv[4].split("\n").filter(Boolean);
      const out = { ok: code === 0, exitCode: code, logTail: tail, changedTracked: changed };
      if (notes.length) out.notes = notes;
      process.stdout.write(JSON.stringify(out) + "\n");
    ' "$1" "$t" "$2" "${notes:-}"
  elif command -v jq >/dev/null 2>&1; then
    jq -cRs --argjson c "$1" --arg ch "$2" --arg nt "${notes:-}" \
      '{ok: ($c == 0), exitCode: $c, logTail: ., changedTracked: ($ch | split("\n") | map(select(length > 0)))}
       + (($nt | split("\n") | map(select(length > 0))) as $n | if ($n | length) > 0 then {notes: $n} else {} end)' < "$t"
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

# --- Linux: no real-HOME mode ---
# bwrap's read-only binds and masks only cover paths that exist, so with the real home
# writable a missing startup file or credential path could be created. Linux support is
# partial and untested, so real-HOME mode is refused there.
if [ "$real_mode" -eq 1 ] && [ "$(uname -s)" != Darwin ]; then
  msg="run-checks.sh: refused: SURROGENT_CHECKS_REAL_HOME=1 is not supported on Linux (the sandbox cannot protect paths in the real home that do not exist yet). Run without it."
  echo "$msg" >&2
  printf '%s\n' "$msg" > "$log"
  emit 126 ""
  exit 1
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
  PNPM_HOME NVM_DIR VOLTA_HOME JAVA_HOME GOPATH GOROOT RUSTUP_HOME
  PYENV_ROOT VIRTUAL_ENV CONDA_PREFIX)
# Set below to the checks' own cache, never taken from the parent or $SURROGENT_CHECKS_ENV.
cache_vars=" XDG_CACHE_HOME npm_config_cache NPM_CONFIG_CACHE pnpm_config_store_dir npm_config_store_dir PNPM_STORE_DIR YARN_CACHE_FOLDER
  GOCACHE GOMODCACHE CARGO_HOME GRADLE_USER_HOME MAVEN_OPTS PIP_CACHE_DIR UV_CACHE_DIR PLAYWRIGHT_BROWSERS_PATH
  BUN_INSTALL_CACHE_DIR NO_UPDATE_NOTIFIER npm_config_update_notifier "
# shellcheck disable=SC2206  # word-splitting the name list is intended
keep+=(${SURROGENT_CHECKS_ENV:-})
envargs=()
for name in "${keep[@]}"; do
  case "$name" in ''|*[!A-Za-z0-9_]*) continue ;; esac
  denied "$name" && continue
  case "$cache_vars" in *[[:space:]]"$name"[[:space:]]*) continue ;; esac
  # With the temp HOME, PNPM_HOME and GOPATH (global commands, go install) would point
  # into the real home, which is not writable; they are not passed.
  if [ "$real_mode" -eq 0 ]; then case "$name" in PNPM_HOME|GOPATH) continue ;; esac; fi
  if [ "$name" = PATH ]; then envargs+=("PATH=$checks_path"); continue; fi
  if [ -n "${!name+x}" ]; then envargs+=("$name=${!name}"); fi
done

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

# canon <absolute path>: sets CANON to the path with the part that exists resolved (it
# need not exist). realpath runs only when a component on the way is a symlink.
canon_known=$'\n'   # folders known to be resolved already (the homes)
canon() {
  local p=$1 rest="" q r
  while [ -n "$p" ] && [ ! -e "$p" ]; do rest="/${p##*/}$rest"; p=${p%/*}; done
  CANON="$p$rest"
  [ -n "$p" ] || return 0
  q=$p
  while [ -n "$q" ]; do
    case "$canon_known" in *$'\n'"$q"$'\n'*) return 0 ;; esac
    [ -L "$q" ] && break
    q=${q%/*}
  done
  [ -n "$q" ] || return 0
  r=$(resolve "$p" 2>/dev/null) || r=""
  [ -n "$r" ] && [ "$r" != / ] && CANON="$r$rest"
  return 0
}
# inside <path> <folder>: true when path is the folder or lies under it.
inside() { case "$1/" in "$2"/*) return 0 ;; esac; return 1; }

# --- git: the git dir, the common dir and the .git gitfile are read-only to checks ---
# A hook, a core.hooksPath or a core.fsmonitor planted by a check, or a redirect of git
# to a copied git dir (through the worktree's .git gitfile or .git/commondir), would make
# code run outside every sandbox: in this script's own git status below, or the next
# time anything runs git here. So the whole git dir, common dir and gitfile are
# unwritable (layer 3), where git looks is resolved again after the command, and the
# hooks are fingerprinted (a second line of defence).
# gread: rev-parse and config --get only; they run no hook, fsmonitor or filter, and
# must see the real core.hooksPath (repository and global) and safe.directory.
gread() { "$git_bin" -c core.fsmonitor=false "$@"; }
# gsafe: every other git command here (status, ls-files, hash-object); nothing from any
# config file can run, it never goes into a submodule, and no transport could start
# (ssh command "false", no file protocol). diff.external is not set to empty: git then
# tries to run an empty command, and none of these commands diff anyway.
# It runs under the time limit (timed, below), so a FIFO in the work tree cannot hang it.
gsafe() {
  timed env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$git_bin" -c core.fsmonitor=false -c core.hooksPath=/dev/null \
    -c submodule.recurse=false -c core.sshCommand=false -c protocol.file.allow=never "$@"
}
# git_where: the absolute real git dir, the common dir and the hooks path git would use,
# one per line; fails when they cannot be resolved.
git_where() {
  (cd "$dir" 2>/dev/null || exit 1
   g=$(gread rev-parse --absolute-git-dir 2>/dev/null) && g=$(cd "$g" 2>/dev/null && pwd -P) || exit 1
   c=$(gread rev-parse --git-common-dir 2>/dev/null) && c=$(cd "$c" 2>/dev/null && pwd -P) || exit 1
   h=$(gread rev-parse --git-path hooks 2>/dev/null) || exit 1
   case "$h" in /*) ;; *) h="$PWD/$h" ;; esac
   printf '%s\n%s\n%s\n' "$g" "$c" "$h")
}
# timed_git_where: git_where under the time limit (after the checks; a FIFO must not hang).
timed_git_where() {
  if command -v perl >/dev/null 2>&1; then
    perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "${SURROGENT_CHECKS_FP_SECONDS:-60}" \
      bash -c "$(declare -f gread git_where); git_bin=\$1; dir=\$2; git_where" _ "$git_bin" "$dir"
  else git_where; fi
}
is_git=0; git_common=""; git_dir=""; git_top=""; where_before=""
git_protect=()   # folders and files checks must never write (subpath denies)
if gread -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  is_git=1
  where_before=$(git_where) || where_before="unresolved"
  if [ "$where_before" != unresolved ]; then
    { IFS= read -r git_dir; IFS= read -r git_common; } <<< "$where_before"
  fi
  git_top=$(cd "$dir" && t=$(gread rev-parse --show-toplevel 2>/dev/null) && cd "$t" 2>/dev/null && pwd -P) || git_top=""
  [ -n "$git_dir" ] && git_protect+=("$git_dir")
  [ -n "$git_common" ] && [ "$git_common" != "$git_dir" ] && git_protect+=("$git_common")
  [ -n "$git_top" ] && git_protect+=("$git_top/.git")
  # A new .git in <dir> itself (a subfolder of the repo) would redirect git -C <dir>.
  [ "$work" != "$git_top" ] && git_protect+=("$work/.git")
fi
# --- fingerprints (outside the sandbox, before and after the command) ---
# Nothing is followed (find -P), and there is a cap: more than $SURROGENT_CHECKS_FP_MAX
# entries (default 20000) or a find running longer than $SURROGENT_CHECKS_FP_SECONDS
# (default 60) prints "capped", and a capped fingerprint means needs owner, never a hang.
# Names of files and their cksum only, never their contents, are printed.
fp_cap=${SURROGENT_CHECKS_FP_MAX:-20000}
fp_secs=${SURROGENT_CHECKS_FP_SECONDS:-60}
case "$fp_cap" in ''|*[!0-9]*) fp_cap=20000 ;; esac
case "$fp_secs" in ''|*[!0-9]*) fp_secs=60 ;; esac
# capped_find <out file> <find arguments>: find -P with a time limit; fails if cut off.
capped_find() {
  local out=$1 rc; shift
  if command -v perl >/dev/null 2>&1; then
    perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "$fp_secs" find -P "$@" > "$out" 2>/dev/null; rc=$?
  else
    find -P "$@" > "$out" 2>/dev/null; rc=$?
  fi
  [ "$rc" -lt 128 ]
}
# timed <command...>: runs it with the time limit (perl alarm), so a FIFO or a slow file
# system cannot hang this script after the checks; fails when cut off.
timed() {
  if command -v perl >/dev/null 2>&1; then perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "$fp_secs" "$@"
  else "$@"; fi
}
# safe_sum <file>: cksum of a regular file, never through a symlink, never blocking on a
# FIFO (cksum opens the file itself, under the time limit); "not-a-file" otherwise.
safe_sum() {
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    timed cksum "$1" 2>/dev/null | { read -r c n _ && echo "$c $n"; } || echo unreadable
  else echo not-a-file; fi
}
# dir_fp <folder>: every entry's name, type, executable bit, link target and cksum.
dir_fp() {
  local d=$1 f n=0
  printf 'dir %s\n' "$d"
  if [ ! -e "$d" ] && [ ! -L "$d" ]; then echo absent; return 0; fi
  capped_find "$priv/fp.list" "$d" -print || { echo capped; return 0; }
  while IFS= read -r f; do
    n=$((n + 1)); if [ "$n" -gt "$fp_cap" ]; then echo capped; return 0; fi
    [ -n "$f" ] || continue
    if [ -L "$f" ]; then printf 'l %s -> %s\n' "${f#"$d"}" "$(readlink "$f")"
    elif [ -d "$f" ]; then printf 'd %s\n' "${f#"$d"}"
    elif [ -f "$f" ]; then printf 'f %s %s %s\n' "${f#"$d"}" "$([ -x "$f" ] && echo x)" "$(safe_sum "$f")"
    else printf 'o %s\n' "${f#"$d"}"; fi
  done < <(LC_ALL=C sort "$priv/fp.list")
}
# git_entries_fp: every entry named .git (any case) in the work tree, found without
# following symlinks: a symlink's target, a gitfile's cksum, and for a folder its config,
# commondir and gitdir files and its hooks. Moving a nested repository or a submodule out
# of the work tree (where the sandbox's .git deny does not reach), editing its .git and
# moving it back shows up here. Submodule folders that are symlinks are listed too.
git_entries_fp() {
  [ -n "$git_top" ] || return 0
  local g f n=0 m p
  capped_find "$priv/fpg.list" "$git_top" -iname .git -prune -print0 || { echo "capped .git"; return 0; }
  while IFS= read -r -d '' g; do
    n=$((n + 1)); if [ "$n" -gt "$fp_cap" ]; then echo "capped .git"; return 0; fi
    printf 'git %s\n' "${g#"$git_top"}"
    if [ -L "$g" ]; then printf 'l %s\n' "$(readlink "$g")"
    elif [ -f "$g" ]; then printf 'f %s\n' "$(safe_sum "$g")"
    elif [ -d "$g" ]; then
      for f in config commondir gitdir; do
        if [ -L "$g/$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$g/$f")"
        elif [ -e "$g/$f" ]; then printf '%s %s\n' "$f" "$(safe_sum "$g/$f")"; fi
      done
      dir_fp "$g/hooks"
    fi
  done < <(LC_ALL=C sort -z "$priv/fpg.list")
  while IFS= read -r -d '' m; do
    p="$git_top/${m#*$'\t'}"
    if [ -L "$p" ]; then printf 'sub %s -> %s\n' "${p#"$git_top"/}" "$(readlink "$p")"; fi
  done < <(gsafe -C "$git_top" ls-files --stage -z 2>/dev/null | LC_ALL=C grep -z '^160000 ')
}
# The hooks folder git would use: core.hooksPath (relative to the top of the work tree,
# where git runs hooks), else the common dir's hooks/. When it lies inside the work tree
# it is work_hooks (husky's .husky/_, gitignored and made by the install step), checked
# by work_hooks_fp below. Anywhere else (the common dir's hooks/, a folder outside the
# work tree) it is part of fp_fixed. This script never writes, removes or copies
# anything in the work tree.
hooks_dir=""; work_hooks=""
if [ "$is_git" -eq 1 ]; then
  hp=$(gread -C "$dir" config --get core.hooksPath 2>/dev/null) || hp=""
  case "$hp" in
    '') hooks_dir=${git_common:+$git_common/hooks} ;;
    \~/*) hooks_dir="$real_home/${hp#\~/}" ;;
    /*) hooks_dir=$hp ;;
    *) [ -n "$git_top" ] && hooks_dir="$git_top/${hp#./}" ;;
  esac
  hooks_dir=${hooks_dir%/}
  if [ -n "$hooks_dir" ] && [ -n "$git_top" ] && [ "$hooks_dir" != "$git_top" ] && inside "$hooks_dir" "$git_top"; then
    work_hooks=$hooks_dir
    for a in ${git_dir:+"$git_dir"} ${git_common:+"$git_common"} "$git_top/.git"; do inside "$hooks_dir" "$a" && work_hooks=""; done
    case "/${hooks_dir#"$git_top"/}/" in */..?/*|*/../*|*/./*) work_hooks="" ;; esac
  fi
fi
# fp_fixed: what checks must never change (a change means needs owner): the
# core.hooksPath setting, the common dir's hooks/, a hooks folder outside the work tree,
# and every .git in the work tree.
fp_fixed() {
  [ "$is_git" -eq 1 ] || return 0
  printf 'core.hooksPath=%s\n' "$(gread -C "$dir" config --get core.hooksPath 2>/dev/null)"
  [ -n "$git_common" ] && dir_fp "$git_common/hooks"
  [ -n "$hooks_dir" ] && [ -z "$work_hooks" ] && dir_fp "$hooks_dir"
  git_entries_fp
}
# work_hooks_fp: "symlink" when the hooks folder or any folder between the top of the
# work tree and it is a symlink; "absent" when it does not exist; else its resolved path
# (cd, pwd -P) and dir_fp of that, links not followed any deeper. After the checks:
# absent before and present after is allowed (the project's install made it, as the
# owner's own install would; safe-git.sh never runs hooks) and noted; any other change,
# and any symlink, means needs owner.
work_hooks_fp() {
  local rel=${work_hooks#"$git_top"/} cur=$git_top c r
  while [ -n "$rel" ]; do
    c=${rel%%/*}; if [ "$c" = "$rel" ]; then rel=""; else rel=${rel#*/}; fi
    cur="$cur/$c"
    if [ -L "$cur" ]; then echo symlink; return 0; fi
    if [ ! -e "$cur" ]; then echo absent; return 0; fi
  done
  r=$(cd "$work_hooks" 2>/dev/null && pwd -P) || { echo "not-a-folder"; return 0; }
  printf 'resolved %s\n' "$r"
  dir_fp "$r"
}

# --- needs-owner marker (see the header) ---
run_dir=""
if [ -n "${SURROGENT_RUN_DIR:-}" ] && [ -d "$SURROGENT_RUN_DIR" ]; then run_dir=$(cd "$SURROGENT_RUN_DIR" && pwd -P); fi
state_dir=${SURROGENT_STATE_DIR:-}
if [ -z "$state_dir" ] && [ -n "$real_home" ]; then state_dir="$real_home/.surrogent/state"; fi
if [ -n "$state_dir" ]; then canon "$state_dir"; state_dir=$CANON; fi
marker=""
if [ -n "$run_dir" ]; then
  marker="$run_dir/needs-owner"
elif [ -n "$state_dir" ]; then
  key_src=${SURROGENT_MARKER_REPO:-${git_top:-$work}}
  [ -d "$key_src" ] && key_src=$(cd "$key_src" && pwd -P)
  marker="$state_dir/needs-owner-$(printf '%s' "$key_src" | tr -c 'A-Za-z0-9._' '-')"
fi
# needs_owner <reason> <detail>: writes the marker, reason on the first line.
# A symlink at the marker path, or a marker folder that is (or now resolves through) a
# symlink, is refused: writing through it would write wherever it points.
needs_owner() {
  [ -n "$marker" ] || return 0
  local md; md=$(dirname "$marker")
  mkdir -p "$md" 2>/dev/null
  if [ -L "$marker" ] || [ -L "$md" ] || [ "$(cd "$md" 2>/dev/null && pwd -P)" != "$md" ]; then
    warn "refused to write the needs-owner marker $marker: it, or its folder, is a symlink. Needs owner: $1"
    return 0
  fi
  if printf '%s\n%s\n' "$1" "$2" > "$marker" 2>/dev/null; then
    echo "run-checks.sh: needs-owner marker written: $marker (only the owner deletes it)" >&2
  else
    warn "could not write the needs-owner marker $marker"
  fi
}

# --- the temp HOME, made now so the sandbox can allow it ---
if [ "$real_mode" -eq 0 ]; then fakehome=$(mktemp -d) && fakehome=$(cd "$fakehome" && pwd -P); fi

# --- writes: the allowlist and what is never writable (layer 3) ---
# Only paths, never profile text.
tmp_dirs=()
if [ -n "${TMPDIR:-}" ] && [ -d "$TMPDIR" ]; then tmp_dirs+=("$(cd "$TMPDIR" && pwd -P)"); fi
[ -n "$fakehome" ] && tmp_dirs+=("$fakehome")
if [ "${SURROGENT_CHECKS_TEST_TMPDIR_ONLY:-}" != "1" ]; then
  canon /tmp; tmp_dirs+=("$CANON")
  if [ "$(uname -s)" = Darwin ]; then
    # This user's temp folder (…/T) only; not its siblings C/ (caches) and X/.
    ut=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) && [ -d "$ut" ] && ut=$(cd "$ut" && pwd -P) && tmp_dirs+=("$ut")
  else
    canon /var/tmp; tmp_dirs+=("$CANON")
  fi
fi
work_dirs=("$work")
[ -n "$git_top" ] && [ "$git_top" != "$work" ] && work_dirs+=("$git_top")
# Never writable, even inside an allowed folder, relative to each home (the sandbox's
# real home and $HOME, when they differ).
never_rel=(.zshrc .zshenv .zprofile .zlogin .zlogout .bashrc .bash_profile .bash_login .bash_logout .profile
  .kshrc .mkshrc .cshrc .tcshrc .login .logout .inputrc .config/fish .config/nushell .config/powershell
  .gitconfig .config/git Library/LaunchAgents)
bin_rel=(bin .local/bin .cargo/bin go/bin .bun/bin .deno/bin .volta/bin .npm-global/bin .yarn/bin .pyenv/shims
  .pyenv/bin .rbenv/shims .nodenv/shims .asdf/shims)
never=(); bins=()
homes=()
for h in "${SURROGENT_REAL_HOME:-}" "$real_home"; do
  [ -n "$h" ] && [ -d "$h" ] || continue
  h=$(cd "$h" && pwd -P)
  case " ${homes[*]-} " in *" $h "*) continue ;; esac
  homes+=("$h"); canon_known+="$h"$'\n'
  for n in "${never_rel[@]}"; do canon "$h/$n"; never+=("$CANON"); done
  for b in "${bin_rel[@]}"; do canon "$h/$b"; bins+=("$CANON"); done
done
for b in /usr/local/bin /usr/local/sbin /opt/homebrew/bin /opt/homebrew/sbin /opt/local/bin /opt/local/sbin; do canon "$b"; bins+=("$CANON"); done
IFS=: read -r -a path_dirs <<< "$checks_path"
for b in ${path_dirs[@]+"${path_dirs[@]}"}; do
  case "$b" in /*) if [ -d "$b" ]; then canon "${b%/}"; bins+=("$CANON"); fi ;; esac
done
# A bin folder inside the work tree is the project's own (node_modules/.bin), and one
# that holds the work tree, a temp folder or the temp HOME cannot be denied without
# denying those; both are skipped.
bins_plain=()
for b in ${bins[@]+"${bins[@]}"}; do
  [ -n "$b" ] && [ "$b" != / ] || continue
  skip=0
  for w in "${work_dirs[@]}"; do inside "$b" "$w" && skip=1; done
  for w in "${work_dirs[@]}" ${tmp_dirs[@]+"${tmp_dirs[@]}"}; do inside "$w" "$b" && skip=1; done
  [ "$skip" -eq 0 ] && bins_plain+=("$b")
done

# git and node found in a folder checks may write (a bin folder in the work tree or temp
# on the caller's PATH) could be replaced by the checks; this script then uses the
# system git and no node (jq writes the JSON, if installed).
for w in "${work_dirs[@]}" ${tmp_dirs[@]+"${tmp_dirs[@]}"}; do
  inside "$git_bin" "$w" && git_bin=/usr/bin/git
  [ -n "$node_bin" ] && inside "$node_bin" "$w" && node_bin=""
done

# --- the checks' own cache ---
# Persistent across runs, one folder per repository: <root>/<key>, where <root> is
# $SURROGENT_CHECK_CACHE (default ~/.surrogent/check-cache) and <key> is a hash of
# "repo:$SURROGENT_REPO" when that is set (backtest snapshots), else of the repository's
# shared git folder (git rev-parse --git-common-dir, of $SURROGENT_MARKER_REPO when set),
# so every linked work tree, each run's new one included, and verify-clean's throwaway
# clones share their repository's cache. Every tool
# cache points at a subfolder of it (see the environment below), in both modes. Only
# checks, inside this sandbox, ever run what is in it, so poisoning it can only affect
# later checks of the same repository. The real home's shared caches (~/.cache, ~/.npm,
# ~/.cargo, ~/go/pkg, ~/.m2, ~/.gradle, ...) are read-only to checks: the owner's own
# tools run the code in them.
# Only the two folders are made here (outside the sandbox, mode 700); the tools make
# their subfolders, so nothing a check left in the cache is ever followed out here.
# Before use, both folders must be real folders (no symlink), owned by this user, mode
# 700, resolve to where they are named, and not be or hold the home, nor be, hold or lie
# inside a bin folder, the state or run folder or a never-writable path; otherwise the
# run is refused.
cache_root=${SURROGENT_CHECK_CACHE:-}
if [ -z "$cache_root" ] && [ -n "$real_home" ]; then cache_root="$real_home/.surrogent/check-cache"; fi
check_cache=""; cache_err=""
cache_bad() { # cache_bad <folder>: prints why the folder cannot be the cache, or nothing
  local d=$1 m e a
  if [ -L "$d" ]; then echo "is a symlink"; return; fi
  [ -d "$d" ] || { echo "is not a folder"; return; }
  [ -O "$d" ] || { echo "is not owned by you"; return; }
  # GNU form first: BSD stat rejects -c and prints nothing, but GNU stat takes -f as
  # "file system" and prints its details even though it fails.
  m=$(stat -c %a "$d" 2>/dev/null || stat -f %Lp "$d" 2>/dev/null)
  [ "$m" = 700 ] || { echo "is not mode 700 (it is $m)"; return; }
  e="$(cd "$(dirname "$d")" 2>/dev/null && pwd -P)/$(basename "$d")"
  a=$(cd "$d" 2>/dev/null && pwd -P)
  [ "$a" = "$e" ] || { echo "resolves elsewhere ($a)"; return; }
  for a in ${homes[@]+"${homes[@]}"}; do inside "$a" "$d" && { echo "overlaps the home $a"; return; }; done
  for a in ${bins_plain[@]+"${bins_plain[@]}"} ${never[@]+"${never[@]}"} ${state_dir:+"$state_dir"} ${run_dir:+"$run_dir"}; do
    if inside "$d" "$a" || inside "$a" "$d"; then echo "overlaps $a"; return; fi
  done
}
if [ -n "$cache_root" ]; then
  case "$cache_root" in /*) ;; *) cache_err="$cache_root is not an absolute path" ;; esac
  if [ -z "$cache_err" ] && [ ! -e "$cache_root" ] && [ ! -L "$cache_root" ]; then (umask 077 && mkdir -p "$cache_root") 2>/dev/null; fi
  if [ -z "$cache_err" ] && [ ! -e "$cache_root" ] && [ ! -L "$cache_root" ]; then
    warn "could not create the checks' cache $cache_root; tools use their default caches"; cache_root=""
  fi
fi
if [ -n "$cache_root" ] && [ -z "$cache_err" ]; then
  why=$(cache_bad "$cache_root"); [ -n "$why" ] && cache_err="$cache_root $why"
fi
if [ -n "$cache_root" ] && [ -z "$cache_err" ]; then
  cache_root=$(cd "$cache_root" && pwd -P)
  key_dir=${SURROGENT_MARKER_REPO:-${git_top:-$work}}
  [ -d "$key_dir" ] && key_dir=$(cd "$key_dir" && pwd -P)
  if [ -n "${SURROGENT_REPO:-}" ]; then
    key_src="repo:$SURROGENT_REPO"
  else
    # The shared git folder, which every linked work tree of a repository has in common,
    # so each run's new work tree reuses its repository's cache.
    key_src=$(cd "$key_dir" 2>/dev/null && c=$(gread rev-parse --git-common-dir 2>/dev/null) && cd "$c" 2>/dev/null && pwd -P) || key_src=""
    [ -n "$key_src" ] || key_src=$key_dir
  fi
  key=$(printf '%s' "$key_src" | { shasum -a 256 2>/dev/null || sha256sum 2>/dev/null || cksum; } | cut -c1-16 | tr -dc 'a-f0-9')
  [ -n "$key" ] || key=$(printf '%s' "$key_src" | cksum | tr -dc '0-9')
  check_cache="$cache_root/$key"
  if [ ! -e "$check_cache" ] && [ ! -L "$check_cache" ]; then (umask 077 && mkdir "$check_cache") 2>/dev/null; fi
  why=$(cache_bad "$check_cache"); [ -n "$why" ] && cache_err="$check_cache $why"
fi
# Repository caches unused for 14 days are removed, at most once a day. Only folders named
# like a key, real folders owned by this user, are considered; the current one never.
# The last-used stamps sit in the cache root (.used-<key>), which checks cannot write, so
# nothing a check plants in its own cache folder is ever followed here.
if [ -n "$check_cache" ] && [ -z "$cache_err" ]; then
  used="$cache_root/.used-$key"
  if [ -L "$used" ] || { [ -e "$used" ] && [ ! -f "$used" ]; }; then rm -f "$used"; fi
  : > "$used" 2>/dev/null
  stamp="$cache_root/.pruned"
  if [ ! -e "$stamp" ] || [ -n "$(find "$stamp" -maxdepth 0 -mtime +0 2>/dev/null)" ]; then
    : > "$stamp" 2>/dev/null
    for d in "$cache_root"/*; do
      n=${d##*/}
      [[ "$n" =~ ^[0-9a-f]{16}$ ]] || continue
      [ "$d" = "$check_cache" ] && continue
      [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || continue
      ref="$cache_root/.used-$n"; [ -f "$ref" ] && [ ! -L "$ref" ] || ref=$d
      if [ -n "$(find "$ref" -maxdepth 0 -mtime +14 2>/dev/null)" ]; then rmtree "$d"; rm -f "$cache_root/.used-$n"; fi
    done
  fi
fi
if [ -n "$cache_err" ]; then
  msg="run-checks.sh: refused: the checks' cache $cache_err. Fix or remove it, or point SURROGENT_CHECK_CACHE at a private folder (mode 700) of its own."
  echo "$msg" >&2; printf '%s\n' "$msg" > "$log"
  emit 126 ""
  exit 1
fi

# Socket folders, relative to the real home: agent and container-daemon sockets live
# here. The sandbox denies connecting to anything under them and creating, removing,
# renaming or hard-linking anything in them (see layer 3 above).
sock_dirs=("Library/Group Containers" "Library/Containers" .1password .gnupg .docker/run .colima .orbstack .rd .lima)
# Ancestors: renaming a folder above a protected path would move the credential out
# from under its deny (mv ~/.docker ~/.d2). Every existing folder between the home and
# each registry entry or socket folder, the home itself, and every folder above a
# resolved target (up to, not including, /) gets a rename and replace deny. A folder
# that does not exist yet gets only the rename (file-write-unlink) deny: it can be
# created, but once made it still cannot be moved away.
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
# The git dir, the common dir and the work tree themselves, and every folder above
# them: "mv .git .g; edit .g/hooks; mv .g .git" and "mv <worktree> x; make a new one
# with another .git" must fail at the first step.
# The private folder too: renaming a folder above it would let a check put its own in
# its place.
for a in "$git_common" "$git_dir" "$git_top" "$priv"; do
  while [ -n "$a" ] && [ "$a" != / ] && [ "$a" != . ]; do add_ancestor "$a"; a=$(dirname "$a"); done
done
# The checks' cache folder, its root and the folder above the root (~/.surrogent): a
# check may write inside the cache, but never rename or replace these.
if [ -n "$check_cache" ]; then add_ancestor "$check_cache"; add_ancestor "$cache_root"; add_ancestor "$(dirname "$cache_root")"; fi
# The parent's SSH agent socket, for the sandbox to block (the variable itself is
# never passed to checks). Canonical folder plus the resolved target of a symlink.
agent_socks=()
if [ -n "${SSH_AUTH_SOCK:-}" ]; then
  d=$(cd -P "$(dirname "$SSH_AUTH_SOCK")" 2>/dev/null && pwd -P) && agent_socks+=("$d/$(basename "$SSH_AUTH_SOCK")")
  r=$(resolve "$SSH_AUTH_SOCK") && [ -n "$r" ] && agent_socks+=("$r")
fi

if [ "${SURROGENT_CHECKS_NO_SANDBOX:-}" = "1" ]; then
  warn "SURROGENT_CHECKS_NO_SANDBOX=1: checks can read credential files under $sandbox_home and write anywhere you can"
elif [ -z "$sandbox_home" ]; then
  warn "no home folder known; checks run without the sandbox"
elif [ "$(uname -s)" = Darwin ]; then
  if [ -x /usr/bin/sandbox-exec ]; then
    # The profile text is built only from constant names and parameter names; every
    # path arrives as a -D parameter.
    #
    # Rule precedence, established by experiment with sandbox-exec on macOS 27 (the
    # report of the security wave has the probes):
    #   1. A rule that names a specific operation (file-write-create, file-write-unlink,
    #      file-link) wins over a rule that names the file-write* wildcard, whatever
    #      their order: "(deny file-write-create B)" then "(allow file-write* A)" still
    #      denies creating in B, and "(allow file-write-create A)" then
    #      "(deny file-write* B)" still allows it. So the ancestor and socket-folder
    #      denies below hold against the allows, and no specific-operation allow is
    #      ever used here.
    #   2. Between rules for the same operation that both have a filter, the last
    #      match wins: deny-all, allow A, deny A/B, allow A/B/C leaves A and A/B/C
    #      writable and A/B not.
    #   3. A rule without a filter is only the fallback: "(allow file-write* A)" then
    #      "(deny file-write*)" still allows A.
    # Hence the order: deny every write (fallback), allow devices and temp, deny the run
    # folder, allow the work tree and the checks' cache, then deny everything that must
    # never be written (a require-all of a subpath and a regex counts as a filter too). Every write rule uses
    # file-write*, which covers creating, writing, removing, renaming (both ends), hard
    # links, clones, chmod, utimes, xattrs, fifos and socket files (all probed).
    params=(-D "REAL_HOME=$sandbox_home")
    i=0
    pp() { # pp <prefix> <subpath|literal> <path>...: adds parameters, prints the filters
      local pre=$1 kind=$2 out="" p; shift 2
      for p in "$@"; do
        params+=(-D "${pre}_$i=$p"); out+=$'\n  ('"$kind"' (param "'"${pre}_$i"'"))'; i=$((i + 1))
      done
      filters=$out
    }
    profile='(version 1)
(allow default)
(deny file-write*)
(allow file-write*
  (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/ptmx")
  (literal "/dev/random") (literal "/dev/urandom") (literal "/dev/dtracehelper")
  (regex #"^/dev/fd/") (regex #"^/dev/ttys[0-9]+$")'
    pp TMP subpath ${tmp_dirs[@]+"${tmp_dirs[@]}"}; profile+="$filters)"
    if [ -n "$run_dir" ]; then pp RUN subpath "$run_dir"; profile+=$'\n(deny file-write*'"$filters)"; fi
    pp WORK subpath "${work_dirs[@]}"; profile+=$'\n(allow file-write*'"$filters)"
    if [ -n "$check_cache" ]; then pp CC subpath "$check_cache"; profile+=$'\n(allow file-write*'"$filters)"; fi
    nv=(${never[@]+"${never[@]}"} ${bins_plain[@]+"${bins_plain[@]}"} ${git_protect[@]+"${git_protect[@]}"})
    if [ -n "$marker" ]; then canon "$marker"; nv+=("$CANON"); fi
    [ -n "$state_dir" ] && nv+=("$state_dir")
    pp NEVER subpath "${nv[@]}"; profile+=$'\n(deny file-write*'"$filters"
    # Any path component named .git under the work tree: a submodule's sub/.git gitfile,
    # a nested repository's .git folder, or a new .git anywhere. Redirecting one to a
    # planted git dir would run its fsmonitor or hooks the next time git runs there.
    # (require-all of a subpath parameter and a constant regex: no path is ever spliced
    # into a regex. Probed: .gitignore, .github and x.git stay writable.) Only when <dir>
    # is a git work tree: verify-clean.sh clones into a plain temp folder.
    [ "$is_git" -eq 1 ] && for w in "${work_dirs[@]}"; do
      params+=(-D "GW_$i=$w"); profile+=$'\n  (require-all (subpath (param "GW_'"$i"'")) (regex #"/\.[gG][iI][tT](/|$)"))'; i=$((i + 1))
    done
    profile+=')'
    # Credential paths: no reading, writing or connecting.
    profile+=$'\n(deny file-read* file-write* network-outbound'
    for entry in "${cred_paths[@]}"; do
      case "$entry" in *'"'*|*\\*) continue ;; esac
      case "$entry" in
        */) profile+=$'\n  (subpath (string-append (param "REAL_HOME") "/'"${entry%/}"'"))' ;;
        *) profile+=$'\n  (literal (string-append (param "REAL_HOME") "/'"$entry"'"))' ;;
      esac
    done
    for r in ${resolved[@]+"${resolved[@]}"}; do
      case "$r" in d:*) pp CRED subpath "${r#d:}" ;; *) pp CRED literal "${r#f:}" ;; esac
      profile+=$filters
    done
    profile+=')'
    # No renaming or replacing a folder above a protected path (rename needs
    # file-write-unlink on its source, so that alone stops the move; file-write-create
    # stops something else being moved into the folder's place).
    # (A deny with no filter would deny everything, so it is only added with paths.)
    if [ ${#ancestors[@]} -gt 0 ]; then
      pp ANC literal "${ancestors[@]}"; profile+=$'\n(deny file-write-unlink file-write-create'"$filters)"
    fi
    if [ ${#missing_ancestors[@]} -gt 0 ]; then
      pp MANC literal "${missing_ancestors[@]}"; profile+=$'\n(deny file-write-unlink'"$filters)"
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
    if [ ${#agent_socks[@]} -gt 0 ]; then pp AGENT_SOCK literal "${agent_socks[@]}"; profile+=$filters; fi
    profile+=')'
    # Nothing in a socket folder can be created, removed, renamed or hard-linked, so a
    # socket (or the folder holding it) cannot be moved or linked out and connected to.
    profile+=$'\n(deny file-write-unlink file-write-create file-link'"$socks"')'
    # No inspecting other processes (pid info, paths, open files); own children are fine.
    profile+=$'\n(deny process-info*)\n(allow process-info* (target self))\n(allow process-info* (target children))'
    profile+=$'\n(deny mach-lookup (global-name "com.apple.SecurityServer"))'
    # No mounting or unmounting (hdiutil attach -mountpoint over a never-writable folder
    # succeeded without this; probed), and no writing preferences (cfprefsd).
    profile+=$'\n(deny file-mount)\n(deny file-unmount)\n(deny user-preference-write)'
    # No starting programs through LaunchServices (open) or Apple Events (osascript),
    # and no attaching disk images even without mounting them (probed: each fails).
    profile+=$'\n(deny mach-lookup (global-name "com.apple.coreservices.launchservicesd")'
    profile+=$'\n  (global-name "com.apple.lsd.mapdb") (global-name "com.apple.lsd.modifydb")'
    profile+=$'\n  (global-name "com.apple.coreservices.appleevents") (global-name "com.apple.coreservices.quarantine-resolver")'
    profile+=$'\n  (global-name-prefix "com.apple.DiskArbitration") (global-name-prefix "com.apple.diskimagescontroller")'
    profile+=$'\n  (global-name-prefix "com.apple.diskimages"))'
    # This script's private folder, last: no reading, writing or listing it at all.
    pp PRIV subpath "$priv"; profile+=$'\n(deny file-read* file-write*'"$filters)"
    # Except reading the log's metadata: tools fstat their stdout and stderr (cat fails
    # with "stdout: Operation not permitted" otherwise; probed). A specific operation
    # wins over the file-read* wildcard (rule 1 above).
    pp LOG literal "$log"; profile+=$'\n(allow file-read-metadata'"$filters)"
    sandbox=(/usr/bin/sandbox-exec "${params[@]}" -p "$profile")
  else
    warn "sandbox-exec not found; checks run without the sandbox"
  fi
elif command -v bwrap >/dev/null 2>&1; then
  # Read-only root, writable binds for the allowlist, read-only binds again for what is
  # never writable (later mounts win). Untested here.
  bw=(bwrap --ro-bind / / --dev-bind /dev /dev --die-with-parent)
  isolate=(--unshare-pid --proc /proc --unshare-ipc)
  if bwrap --ro-bind / / --dev-bind /dev /dev "${isolate[@]}" true >/dev/null 2>&1; then
    sandbox=("${bw[@]}" "${isolate[@]}"); procs_isolated=1
  elif bwrap --ro-bind / / --dev-bind /dev /dev true >/dev/null 2>&1; then
    warn "bwrap cannot create a pid namespace here; checks can see other processes"
    sandbox=("${bw[@]}")
  else
    warn "bwrap cannot start here; checks run without the sandbox"
  fi
  if [ ${#sandbox[@]} -gt 0 ]; then
    rw() { for p in "$@"; do [ -d "$p" ] && sandbox+=(--bind "$p" "$p"); done; return 0; }
    ro() { for p in "$@"; do if [ -e "$p" ] && [ ! -L "$p" ]; then sandbox+=(--ro-bind "$p" "$p"); fi; done; return 0; }
    rw ${tmp_dirs[@]+"${tmp_dirs[@]}"}
    [ -n "$run_dir" ] && ro "$run_dir"
    rw "${work_dirs[@]}"
    [ -n "$check_cache" ] && rw "$check_cache"
    ro ${never[@]+"${never[@]}"} ${bins_plain[@]+"${bins_plain[@]}"} ${git_protect[@]+"${git_protect[@]}"}
    # Every .git that exists in the work tree now (submodules, nested repositories;
    # node_modules skipped). bwrap has no pattern rules, so a new .git made by a check is
    # not covered here; the submodule fingerprint above still catches a changed one.
    [ "$is_git" -eq 1 ] && for w in "${work_dirs[@]}"; do
      while IFS= read -r -d '' g; do ro "$g"; done < <(find "$w" -name node_modules -prune -o -name .git -print0 2>/dev/null)
    done
    # The masks below and the read-only binds above only cover paths that exist. In the
    # default mode that is enough: the real home is never bound writable, so a missing
    # path there cannot be created. Real-HOME mode is refused on Linux for that reason.
    [ -n "$marker" ] && ro "$marker"
    [ -n "$state_dir" ] && ro "$state_dir"
    # The per-user runtime folder: agent sockets (gpg, gnome-keyring, gcr), the session
    # D-Bus (Secret Service), podman auth and rootless docker. Replaced whole by an
    # empty tmpfs, unless the checks folder or TMPDIR is inside it; then only the
    # known entries are masked. Any other mask under a replaced folder is skipped,
    # because bwrap would have to create its parent inside the empty tmpfs.
    rt=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    rt_whole=""
    if [ -d "$rt" ] && rt=$(resolve "$rt") && [ -n "$rt" ] && [ "$rt" != / ]; then
      tmp_abs=$(resolve "${TMPDIR:-/tmp}") || tmp_abs=""
      if inside "$work" "$rt" || { [ -n "$tmp_abs" ] && inside "$tmp_abs" "$rt"; }; then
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
    # This script's private folder: hidden (the log descriptor is already open).
    sandbox+=(--tmpfs "$priv")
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
  fi
else
  warn "bwrap not found; checks run without the sandbox"
fi

# --- credentials in the parent's environment ---
# They are already removed from the checks' environment, but this script inherited
# them, so the processes that started it (claude, a shell) hold them too. Where other
# processes are visible (macOS always: KERN_PROCARGS2 returns the environment of any
# same-user non-Apple binary, claude included; Linux without a pid namespace:
# /proc/<pid>/environ), a check can read them there. Names only, never values.
# Every exported name is checked with the scrub's own denied() test plus the usual key
# shapes. Paths to sockets and helper programs, and settings that only look like
# credentials (a region, a profile name, a user name, a token URL, a key id, an
# endpoint), are not secrets. AWS_ACCESS_KEY_ID is counted: with the secret key it is a
# credential pair. ${!name:+x} tests for a value without expanding it, so even
# "bash -x run-checks.sh" never traces one.
parent_creds=()
while IFS= read -r name; do
  case "$name" in
    SSH_AUTH_SOCK|GIT_ASKPASS|SSH_ASKPASS) continue ;;
    AWS_ACCESS_KEY_ID) ;;
    AWS_REGION|AWS_DEFAULT_REGION|AWS_PROFILE|AWS_SDK_LOAD_CONFIG|TOKENIZERS_PARALLELISM) continue ;;
    *_USERNAME|*_USER|*_TOKEN_URL|*_KEY_ID|*_ENDPOINT) continue ;;
    *API_KEY*|*_KEY|*TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*) ;;
    *) denied "$name" || continue ;;
  esac
  [ -n "${!name:+x}" ] && parent_creds+=("$name")
done < <(compgen -e)
if [ ${#parent_creds[@]} -gt 0 ] && [ "$procs_isolated" -eq 0 ]; then
  creds_msg="credential variables are set in the environment that started the checks: ${parent_creds[*]}. They are removed from the checks' own environment, but the parent processes (claude, your shell) still hold them, and on this system a check can read another process's environment. Keep keys out of the environment instead (README: \"Keep secrets out of the environment\"; with a subscription, /login and nothing exported; for an API key, the macOS Keychain plus Claude Code's apiKeyHelper; gh auth login)."
  if [ "${SURROGENT_REQUIRE_CLEAN_PARENT_ENV:-}" = "1" ]; then
    echo "run-checks.sh: refused: $creds_msg" >&2
    printf 'run-checks.sh: refused (SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1): credential variables in the parent environment: %s\n' \
      "${parent_creds[*]}" > "$log"
    emit 126 ""
    exit 1
  fi
  warn "$creds_msg Set SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1 to refuse instead."
fi

if [ "$real_mode" -eq 1 ]; then
  envargs+=("HOME=$real_home")
else
  envargs+=("HOME=$fakehome")
  # set_if_dir <name> <path>: pass a credential-free, read-only toolchain location by path.
  set_if_dir() { if [ -z "${!1:-}" ] && [ -n "$real_home" ] && [ -d "$2" ]; then envargs+=("$1=$2"); fi; }
  set_if_dir NVM_DIR "$real_home/.nvm"
  set_if_dir RUSTUP_HOME "$real_home/.rustup"
  set_if_dir PYENV_ROOT "$real_home/.pyenv"
fi
# Every tool cache goes to a subfolder of the checks' own cache, in both modes. pnpm 11
# reads the store from pnpm_config_store_dir, older pnpm from npm_config_store_dir (npm
# warns that it does not know that one; harmless). CARGO_HOME
# moves too (its registry and git checkouts are code); PATH is unchanged, so cargo and
# rustup still resolve, and RUSTUP_HOME stays the real (read-only) one.
envargs+=("TMPDIR=$ctmp")
if [ -n "$check_cache" ]; then
  envargs+=("XDG_CACHE_HOME=$check_cache/xdg" "npm_config_cache=$check_cache/npm"
    "pnpm_config_store_dir=$check_cache/pnpm-store" "npm_config_store_dir=$check_cache/pnpm-store"
    "PNPM_STORE_DIR=$check_cache/pnpm-store"
    "YARN_CACHE_FOLDER=$check_cache/yarn" "GOCACHE=$check_cache/go-build" "GOMODCACHE=$check_cache/go-mod"
    "CARGO_HOME=$check_cache/cargo" "GRADLE_USER_HOME=$check_cache/gradle" "MAVEN_OPTS=-Dmaven.repo.local=$check_cache/m2"
    "PIP_CACHE_DIR=$check_cache/pip" "UV_CACHE_DIR=$check_cache/uv" "PLAYWRIGHT_BROWSERS_PATH=$check_cache/ms-playwright"
    "BUN_INSTALL_CACHE_DIR=$check_cache/bun")
fi
# npm's user config is /dev/null: empty, and nothing for a check to swap.
# No update checks over the network by npm and the tools that use update-notifier.
envargs+=(NO_UPDATE_NOTIFIER=1 npm_config_update_notifier=false)
envargs+=(GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
  "NPM_CONFIG_USERCONFIG=/dev/null")

tracked() { gsafe -C "$dir" status --porcelain --untracked-files=no --ignore-submodules=all 2>/dev/null; }
before=""
[ "$is_git" -eq 1 ] && before=$(tracked)
fixed_before=""; work_before=""
if [ "$is_git" -eq 1 ]; then
  fixed_before=$(fp_fixed)
  [ -n "$work_hooks" ] && work_before=$(work_hooks_fp)
fi

# set -m starts the background job in a process group of its own (its leader's pid),
# so killgroup can stop everything the command started once it returns.
set -m
(cd "$dir" && exec env -i "${envargs[@]}" ${sandbox[@]+"${sandbox[@]}"} "$@") >"$log" 2>&1 </dev/null &
pgid=$!
# The watcher, in a process group of its own too (outside the checks' group and this
# script's): once a second it checks that this script is alive; when it is gone (killed
# with SIGKILL, so no trap ran), it stops the checks' group, TERM then KILL, removes the
# temp files and exits. killgroup stops it when this script ends normally. Its output
# goes nowhere, so it never holds this script's stdout open.
# "Alive" means the pid exists with the same start time, so a reused pid does not count.
self=$$
self_start=$(ps -o lstart= -p "$self" 2>/dev/null)
(
  set +m   # its own commands (sleep, kill) stay in its group, so killgroup stops them too
  while kill -0 "$self" 2>/dev/null && [ "$(ps -o lstart= -p "$self" 2>/dev/null)" = "$self_start" ]; do sleep 1; done
  kill -TERM -- "-$pgid" 2>/dev/null
  sleep 1
  kill -KILL -- "-$pgid" 2>/dev/null
  cleanup_files
) </dev/null >/dev/null 2>&1 &
watcher=$!
disown "$watcher" 2>/dev/null   # no job report when killgroup kills it
set +m
wait "$pgid"
code=$?
killgroup
# Without the sandbox a check could have replaced the log; a symlink is never followed.
if [ -L "$log" ] || [ ! -f "$log" ]; then
  rm -f "$log"; printf 'run-checks.sh: the log was replaced by the checks; it is not shown\n' > "$log"
fi

# Git, after the command: first resolve again where git looks. Only if nothing moved is
# any other git command run here (status, the fingerprint's hash-object); a redirected
# git dir is never touched.
git_msg=""
changed=""
if [ "$is_git" -eq 1 ]; then
  where_after=$(timed_git_where) || where_after="unresolved"
  if [ "$where_after" != "$where_before" ]; then
    git_msg="the git dir, common dir or hooks path changed while the checks ran (before: $(tr '\n' ' ' <<< "$where_before")after: $(tr '\n' ' ' <<< "$where_after"))"
  else
    fixed_after=$(fp_fixed)
    if grep -q '^capped' <<< "$fixed_before$fixed_after"; then
      git_msg="the .git and hooks fingerprint hit its cap (more than $fp_cap entries or $fp_secs seconds)"
    elif [ "$fixed_after" != "$fixed_before" ]; then
      git_msg="the git hooks, core.hooksPath or a .git in the work tree changed while the checks ran"
    elif [ -n "$work_hooks" ]; then
      work_after=$(work_hooks_fp)
      if [ "$work_after" = symlink ] || [ "$work_before" = symlink ]; then
        git_msg="the hooks folder $work_hooks, or a folder above it in the work tree, is a symlink"
      elif grep -q '^capped' <<< "$work_before$work_after"; then
        git_msg="the hooks folder fingerprint hit its cap (more than $fp_cap entries or $fp_secs seconds)"
      elif [ "$work_after" != "$work_before" ]; then
        if [ "$work_before" = absent ] && [ "${work_after%%$'\n'*}" != "not-a-folder" ]; then
          notes="checks created the hooks dir $work_hooks"
        else
          git_msg="the hooks folder $work_hooks changed while the checks ran"
        fi
      fi
    fi
  fi
  if [ "$where_after" = "$where_before" ]; then
    if ! after=$(tracked); then
      # Cut off by the time limit (a FIFO among the tracked files?): fail, since the
      # changed files cannot be listed.
      notes="${notes:+$notes$'\n'}git status did not finish within $fp_secs seconds; changedTracked may be incomplete"
      [ "$code" -eq 0 ] && code=1
    fi
    if [ "$after" != "$before" ]; then
      # Paths whose status line is new or different after the command.
      changed=$(comm -13 <(printf '%s\n' "$before" | LC_ALL=C sort) <(printf '%s\n' "$after" | LC_ALL=C sort) \
        | sed -E 's/^.. //; s/^.* -> //' | sed '/^$/d')
    fi
  fi
fi

# Changed hooks or a moved git dir would run code unsandboxed on the next git command:
# fail, write the needs-owner marker, and say that the owner must look before anything
# else runs git here.
if [ -n "$git_msg" ]; then
  hooks_msg="checks changed git hooks — needs owner"
  echo "run-checks.sh: $hooks_msg" >&2
  printf '\nrun-checks.sh: %s. Run no git commit or other git command in %s until the owner has looked.\nrun-checks.sh: %s\n' \
    "$git_msg" "$dir" "$hooks_msg" >> "$log"
  needs_owner "$hooks_msg" "$git_msg in $dir"
  emit 126 "$changed"
  exit 1
fi
# The no-checks script (the skill's checks.sh when nothing can run): exit 2, last line
# "no test command". No round can be verified, so the owner must add a test command.
if [ "$code" -eq 2 ] && [ "$(sed '/^[[:space:]]*$/d' "$log" | tail -n 1)" = "no test command" ]; then
  needs_owner "no test command" "checks.sh exits 2: no test command ($dir)"
fi

emit "$code" "$changed"
[ "$code" -eq 0 ] && exit 0
exit 1
