#!/usr/bin/env bash
# Installs Surrogent for the current user. Safe to run again.
#
#   ./install.sh                     public repo only
#   ./install.sh --overlay <path>    also link a private overlay (config.yaml, lessons/, profiles/)
#   ./install.sh --login-item        also add a login item that resumes waiting runs (macOS)
#   ./install.sh --remove-login-item remove that login item, and nothing else
#
# Creates:
#   ~/.surrogent/public           -> this repository
#   ~/.surrogent/personal         -> the overlay (only with an overlay)
#   ~/.surrogent/config.yaml      -> <overlay>/config.yaml, else <public>/config/config.yaml
#   ~/.surrogent/lessons          -> <overlay>/lessons, else a real folder
#   ~/.surrogent/bin/surrogent-brain   wrapper for the brain command-line tool
#   ~/.surrogent/bin/surrogent-run     -> <public>/skill/surrogent/scripts/surrogent-run
#   ~/.claude/skills/surrogent    -> <public>/skill/surrogent
# and, only with --login-item:
#   ~/Library/LaunchAgents/dev.surrogent.resume.plist   runs surrogent-run --resume-all at
#   login (output in ~/.surrogent/logs/resume-all.log). Never installed by default; a later
#   install without the flag keeps it; --remove-login-item deletes it.
#
# If credential-looking variables are exported (ANTHROPIC_API_KEY, GH_TOKEN,
# CLAUDE_CODE_OAUTH_TOKEN and the like), a notice names them, never their values, and points
# to "Keep secrets out of the environment" in README.md.
#
# Without --overlay, an overlay already linked at ~/.surrogent/personal is kept.
# Anything real (not a link) in the way is moved to <name>.bak-<timestamp>, never deleted.
# SURROGENT_SKIP_CLAUDE_CHECK=1 skips the Claude Code check (for tests only).
# Written for bash 3.2 (the macOS default).
set -euo pipefail

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "install.sh: $*" >&2; exit 1; }

overlay=""
login_item=0
remove_login_item=0
while [ $# -gt 0 ]; do
  case "$1" in
    --overlay)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "install.sh: --overlay needs a path" >&2; usage >&2; exit 2; }
      overlay=$2; shift 2 ;;
    --login-item) login_item=1; shift ;;
    --remove-login-item) remove_login_item=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "install.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

public=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
home_dir=${HOME:?HOME is not set}
sur="$home_dir/.surrogent"
skills="$home_dir/.claude/skills"
plist="$home_dir/Library/LaunchAgents/dev.surrogent.resume.plist"

# --- --remove-login-item: remove the login item and stop ---
if [ "$remove_login_item" -eq 1 ]; then
  [ "$login_item" -eq 0 ] && [ -z "$overlay" ] || { echo "install.sh: --remove-login-item takes no other argument" >&2; exit 2; }
  if [ -e "$plist" ] || [ -L "$plist" ]; then
    rm -f "$plist"
    echo "Removed $plist. A copy already loaded for this session ends at logout."
  else
    echo "No login item at $plist."
  fi
  exit 0
fi
if [ "$login_item" -eq 1 ] && [ "$(uname -s)" != Darwin ]; then
  die "--login-item writes a launchd login item and works on macOS only."
fi

# --- prerequisites: report every missing one, then stop ---
missing=0
if ! command -v node >/dev/null 2>&1; then
  echo "Missing: node 20 or later. Install it from https://nodejs.org" >&2; missing=1
else
  v=$(node --version 2>/dev/null || true); major=${v#v}; major=${major%%.*}
  case "$major" in ''|*[!0-9]*) major=0 ;; esac
  if [ "$major" -lt 20 ]; then
    echo "Too old: node ${v:-unknown}. Surrogent needs node 20 or later (https://nodejs.org)" >&2; missing=1
  fi
fi
if ! command -v pnpm >/dev/null 2>&1; then
  echo "Missing: pnpm. Install it with 'npm install -g pnpm' or 'corepack enable pnpm'" >&2; missing=1
fi
if [ "${SURROGENT_SKIP_CLAUDE_CHECK:-}" != "1" ] && ! command -v claude >/dev/null 2>&1; then
  echo "Missing: claude (Claude Code). Install it from https://docs.anthropic.com/en/docs/claude-code" >&2; missing=1
fi
[ "$missing" -eq 0 ] || die "install the missing tools above, then run install.sh again."

# --- overlay: explicit, else the one already linked ---
if [ -n "$overlay" ]; then
  [ -d "$overlay" ] || die "overlay folder not found: $overlay"
  overlay=$(cd "$overlay" && pwd -P)
elif [ -L "$sur/personal" ] && [ -d "$sur/personal" ]; then
  overlay=$(cd "$sur/personal" && pwd -P)
  echo "Keeping the linked overlay: $overlay"
fi
if [ -n "$overlay" ]; then
  [ -f "$overlay/config.yaml" ] || die "overlay has no config.yaml: $overlay"
  [ "$overlay" != "$public" ] || die "the overlay cannot be the public repository"
fi
[ -d "$public/skill/surrogent" ] || die "missing $public/skill/surrogent; is this a Surrogent checkout?"

# --- build the brain command-line tool ---
echo "Building in $public"
(cd "$public" && pnpm install --frozen-lockfile && pnpm -r build) || die "build failed"
cli="$public/packages/brain/dist/cli.js"
[ -f "$cli" ] || die "build did not produce $cli"

# link <target> <dest>: make dest a symlink to target. Keeps a correct link,
# replaces any other link, and moves anything real aside.
link() {
  local target=$1 dest=$2
  mkdir -p "$(dirname "$dest")"
  if [ -L "$dest" ]; then
    [ "$(readlink "$dest")" = "$target" ] && return 0
    rm "$dest"
  elif [ -e "$dest" ]; then
    local bak
    bak="$dest.bak-$(date +%Y%m%d-%H%M%S)"
    mv "$dest" "$bak"
    echo "Moved existing $dest to $bak"
  fi
  ln -s "$target" "$dest"
  echo "Linked $dest -> $target"
}

mkdir -p "$sur/bin"
link "$public" "$sur/public"
link "$public/skill/surrogent" "$skills/surrogent"
link "$public/skill/surrogent/scripts/surrogent-run" "$sur/bin/surrogent-run"
if [ -n "$overlay" ]; then
  link "$overlay" "$sur/personal"
  link "$overlay/config.yaml" "$sur/config.yaml"
  mkdir -p "$overlay/lessons"
  link "$overlay/lessons" "$sur/lessons"
else
  link "$public/config/config.yaml" "$sur/config.yaml"
  if [ -L "$sur/lessons" ]; then rm "$sur/lessons"; fi
  mkdir -p "$sur/lessons"
fi

# --- wrapper: rewritten only when its content changes ---
wrapper="$sur/bin/surrogent-brain"
new=$(printf '#!/usr/bin/env bash\n# Written by Surrogent install.sh; run install.sh again to update.\nexport SURROGENT_HOME=%q\nexec node %q "$@"\n' \
  "$public" "$cli")
if [ ! -f "$wrapper" ] || [ "$(cat "$wrapper")" != "$new" ]; then
  printf '%s\n' "$new" > "$wrapper.tmp"
  chmod 755 "$wrapper.tmp"
  mv "$wrapper.tmp" "$wrapper"
  echo "Wrote $wrapper"
fi

"$wrapper" config >/dev/null || die "surrogent-brain config failed; check $sur/config.yaml"

echo
echo "Surrogent is installed."
echo "  skill:   $skills/surrogent"
echo "  config:  $sur/config.yaml -> $(readlink "$sur/config.yaml")"
echo "  overlay: ${overlay:-none}"
echo "In Claude Code, run: /surrogent <your task>"

# --- optional login item: resume waiting runs at login ---
# xml <text>: the text escaped for a plist string.
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
if [ "$login_item" -eq 1 ]; then
  # launchd starts it with a bare PATH: add the folders holding node and claude.
  lpath=/usr/bin:/bin:/usr/sbin:/sbin
  for t in claude node; do
    tp=$(command -v "$t" 2>/dev/null) || continue
    td=$(cd "$(dirname "$tp")" && pwd -P)
    case ":$lpath:" in *":$td:"*) ;; *) lpath="$td:$lpath" ;; esac
  done
  mkdir -p "$(dirname "$plist")" "$sur/logs"
  cat > "$plist.tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.surrogent.resume</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml "$sur/bin/surrogent-run")</string>
    <string>--resume-all</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$(xml "$lpath")</string>
  </dict>
  <key>StandardOutPath</key>
  <string>$(xml "$sur/logs/resume-all.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$sur/logs/resume-all.log")</string>
</dict>
</plist>
EOF
  mv "$plist.tmp" "$plist"
  echo "Wrote $plist: at each login it runs surrogent-run --resume-all (log: $sur/logs/resume-all.log)."
  echo "Remove it with: ./install.sh --remove-login-item"
fi

# --- notice: credentials in the environment can be read by project checks ---
# The same names run-checks.sh warns about: anything that looks like a key, token, secret,
# password or credential, without settings that only look like one. Names only, never values.
creds=()
while IFS= read -r name; do
  case "$name" in
    SSH_AUTH_SOCK|GIT_ASKPASS|SSH_ASKPASS) continue ;;
    AWS_ACCESS_KEY_ID) ;;
    AWS_REGION|AWS_DEFAULT_REGION|AWS_PROFILE|AWS_SDK_LOAD_CONFIG|TOKENIZERS_PARALLELISM) continue ;;
    *_USERNAME|*_USER|*_TOKEN_URL|*_KEY_ID|*_ENDPOINT) continue ;;
    *API_KEY*|*_KEY|*TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*|AWS_*|TWINE_*) ;;
    *) continue ;;
  esac
  [ -n "${!name:+x}" ] && creds+=("$name")
done < <(compgen -e)
if [ "${#creds[@]}" -gt 0 ]; then
  cat <<EOF

Notice: these credential variables are exported in your environment: ${creds[*]}
On macOS, any program running as you can read the environment of claude, including
the project checks Surrogent runs, so they are exposed to code from the repositories
you work on. Keep them out of the environment: with a Claude subscription just use
/login and export nothing; keep an API key in the Keychain with apiKeyHelper; use
gh auth login for GitHub. See "Keep secrets out of the environment" in README.md.
EOF
fi
