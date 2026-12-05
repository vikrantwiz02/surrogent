#!/usr/bin/env bash
# Installs Surrogent for the current user. Safe to run again.
#
#   ./install.sh                     public repo only
#   ./install.sh --overlay <path>    also link a private overlay (config.yaml, lessons/, profiles/)
#
# Creates:
#   ~/.surrogent/public           -> this repository
#   ~/.surrogent/personal         -> the overlay (only with an overlay)
#   ~/.surrogent/config.yaml      -> <overlay>/config.yaml, else <public>/config/config.yaml
#   ~/.surrogent/lessons          -> <overlay>/lessons, else a real folder
#   ~/.surrogent/bin/surrogent-brain   wrapper for the brain command-line tool
#   ~/.claude/skills/surrogent    -> <public>/skill/surrogent
#
# If ANTHROPIC_API_KEY is set, a notice explains once how to keep the key in the
# macOS Keychain instead (~/.surrogent/.notice-api-key-env-shown records that it was shown).
#
# Without --overlay, an overlay already linked at ~/.surrogent/personal is kept.
# Anything real (not a link) in the way is moved to <name>.bak-<timestamp>, never deleted.
# SURROGENT_SKIP_CLAUDE_CHECK=1 skips the Claude Code check (for tests only).
# Written for bash 3.2 (the macOS default).
set -euo pipefail

usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "install.sh: $*" >&2; exit 1; }

overlay=""
while [ $# -gt 0 ]; do
  case "$1" in
    --overlay)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "install.sh: --overlay needs a path" >&2; usage >&2; exit 2; }
      overlay=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "install.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

public=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
home_dir=${HOME:?HOME is not set}
sur="$home_dir/.surrogent"
skills="$home_dir/.claude/skills"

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

# --- one-time notice: an API key in the environment can be read by project checks ---
notice="$sur/.notice-api-key-env-shown"
if [ -n "${ANTHROPIC_API_KEY:-}" ] && [ ! -e "$notice" ]; then
  cat <<'EOF'

Notice (shown once): ANTHROPIC_API_KEY is set in your environment.
On macOS, any program running as you can read the environment of claude, including
the project checks Surrogent runs, so the key is exposed to code from the
repositories you work on. Keep it in the Keychain instead:
  security add-generic-password -a "$USER" -s claude-code-api-key -w
and add to ~/.claude/settings.json:
  "apiKeyHelper": "security find-generic-password -s claude-code-api-key -w"
Then remove the ANTHROPIC_API_KEY export from your shell startup files and open a
new terminal. See "Keep your API key out of the environment" in README.md.
EOF
  : > "$notice"
fi
