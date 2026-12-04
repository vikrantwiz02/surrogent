#!/usr/bin/env bash
# Installs a git pre-push hook that runs scripts/leak-check.sh.
set -euo pipefail
root=$(git rev-parse --show-toplevel)
hook="$root/.git/hooks/pre-push"
cat > "$hook" <<'HOOK'
#!/usr/bin/env bash
exec "$(git rev-parse --show-toplevel)/scripts/leak-check.sh"
HOOK
chmod +x "$hook"
echo "Installed $hook"
