#!/usr/bin/env bash
# ok and bad always return 0, so "A && ok || bad" is a safe if-then-else here;
# single-quoted sh -c bodies are meant to expand in the child shell.
# shellcheck disable=SC2015,SC2016
# Tests the skill's helper scripts (skill/surrogent/scripts) against throwaway repos:
#   run-checks.sh, verify-clean.sh and record-round.sh; then runs test-resume.sh
#   (run-state.sh and surrogent-run) and test-auto-action.sh (auto-action.sh).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
public=$(cd "$here/.." && pwd -P)
scripts="$public/skill/surrogent/scripts"
cli="$public/packages/brain/dist/cli.js"
[ -f "$cli" ] || { echo "build the brain first: pnpm -r build" >&2; exit 2; }

# Never let the tester's own credentials reach anything these tests start; every
# credential value below is fake and set explicitly.
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN \
  NPM_TOKEN NODE_AUTH_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN CARGO_REGISTRY_TOKEN \
  TWINE_PASSWORD SSH_AUTH_SOCK SURROGENT_REQUIRE_CLEAN_PARENT_ENV SURROGENT_CHECKS_APPROVED SURROGENT_REPO
# Any other exported name that looks like a credential goes too (names only are read here).
while IFS= read -r v; do
  case "$v" in *API_KEY*|*_KEY|*TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*|AWS_*|TWINE_*) unset "$v" ;; esac
done < <(compgen -e)

tmp=$(mktemp -d)
bgpids=()   # harmless processes the tests start (fake ssh-agents, a node); killed on exit
rmdirs=()   # folders made outside $tmp (short socket paths under /tmp); removed on exit
# attached_disks <prefix>: the /dev/disk of every attached image whose path starts there.
attached_disks() { local info; info=$(hdiutil info 2>/dev/null) || return 0
  awk -v pre="$1" 'index($0, "image-path") == 1 { f = (index($3, pre) == 1) } f && /^\/dev\/disk[0-9]+[[:space:]]/ { print $1; f = 0 }' <<< "$info"; }
cleanup() {
  set +e   # a process already gone must not stop the rest of the cleanup
  for p in ${bgpids[@]+"${bgpids[@]}"}; do kill "$p" 2>/dev/null; done
  for d in ${rmdirs[@]+"${rmdirs[@]}"}; do rm -rf "$d"; done
  # A disk image a test attached (only if the mount deny failed): detach before removing.
  mount | sed -n 's/^.* on \(.*\) (.*$/\1/p' | while IFS= read -r mp; do
    case "$mp" in "$tmp"/*) hdiutil detach -quiet -force "$mp" ;; esac
  done
  # ... and any image from $tmp still attached without a mount.
  attached_disks "$tmp" | while IFS= read -r d; do hdiutil detach -quiet -force "$d"; done
  rm -rf "$tmp"
}
trap cleanup EXIT
tmp=$(cd "$tmp" && pwd -P)
pass=0; failn=0
ok() { echo "ok - $1"; pass=$((pass+1)); }
bad() { echo "FAIL - $1"; failn=$((failn+1)); }

# field <json> <expr>: evaluates a JS expression on the parsed JSON (as j).
# The expressions are literals written in this file, never outside input.
field() { node -e 'const j=JSON.parse(process.argv[1]); process.stdout.write(String(new Function("j", "return (" + process.argv[2] + ")")(j)))' "$1" "$2"; }

# Temp dirs made by the scripts go here, so cleanup can be checked.
scratch="$tmp/scratch"; mkdir -p "$scratch"
export TMPDIR="$scratch"
# run-checks.sh writes its needs-owner marker to the run folder, else under the state
# folder; both point into $tmp here, never at the real ~/.surrogent.
unset SURROGENT_RUN_DIR SURROGENT_MARKER_REPO SURROGENT_CHECKS_TEST_TMPDIR_ONLY
export SURROGENT_STATE_DIR="$tmp/state"
# The checks' own cache (default ~/.surrogent/check-cache) goes into $tmp too.
export SURROGENT_CHECK_CACHE="$tmp/check-cache"

# A repo with a committed file on branch "work" and an uncommitted one.
repo="$tmp/repo"
git init -q "$repo"
git -C "$repo" config user.email t@example.com; git -C "$repo" config user.name t
echo base > "$repo/committed.txt"
git -C "$repo" add committed.txt; git -C "$repo" commit -qm base
basebr=$(git -C "$repo" symbolic-ref --short HEAD)
git -C "$repo" checkout -qb work
echo work > "$repo/work.txt"
git -C "$repo" add work.txt; git -C "$repo" commit -qm work
echo local > "$repo/uncommitted.txt"

# --- run-checks.sh ---
set +e; out=$("$scripts/run-checks.sh" "$repo" test -f uncommitted.txt); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(field "$out" j.ok)" = true ] && [ "$(field "$out" j.exitCode)" = 0 ] \
  && ok "run-checks: passing command in place" || bad "run-checks pass (exit $code): $out"

set +e; out=$("$scripts/run-checks.sh" "$repo" sh -c 'echo "quote\" back\\ tab	end"; echo second line; exit 3'); code=$?; set -e
if [ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && [ "$(field "$out" j.exitCode)" = 3 ] \
  && [ "$(field "$out" 'j.logTail.includes("quote\" back\\ tab\tend\nsecond line")')" = true ]; then
  ok "run-checks: failing command, exit code and escaped log tail"
else bad "run-checks fail (exit $code): $out"; fi

set +e; out=$("$scripts/run-checks.sh" "$repo" sh -c 'i=0; while [ $i -lt 500 ]; do echo "line $i"; i=$((i+1)); done'); set -e
[ "$(field "$out" 'j.logTail.includes("line 499") && !j.logTail.includes("line 1\n")')" = true ] \
  && ok "run-checks: keeps only the tail of a long log" || bad "run-checks tail: $(field "$out" 'j.logTail.length')"

set +e; out=$("$scripts/run-checks.sh" "$repo" 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "run-checks: usage error exits 2" || bad "run-checks usage (exit $code): $out"

# run-checks reports tracked files the command changed, and restores nothing itself.
set +e; out=$("$scripts/run-checks.sh" "$repo" sh -c 'echo changed >> committed.txt'); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(field "$out" 'j.changedTracked.join()')" = committed.txt ] \
  && ok "run-checks: lists tracked files the command changed" || bad "run-checks changedTracked (exit $code): $out"
git -C "$repo" checkout -q -- committed.txt
set +e; out=$("$scripts/run-checks.sh" "$repo" true); set -e
[ "$(field "$out" 'j.changedTracked.length')" = 0 ] && ok "run-checks: no changed files when nothing changed" \
  || bad "run-checks changedTracked empty: $out"

# run-checks refuses a script with outward steps, before running any of it.
# The refused line comes after "exit 0", so even an unrefused script never runs it.
refused() { # refused <name> <script body>
  printf '#!/usr/bin/env bash\ntouch ran.marker\nexit 0\n%s\n' "$2" > "$tmp/checks.sh"
  set +e; out=$("$scripts/run-checks.sh" "$repo" bash "$tmp/checks.sh" 2>/dev/null); code=$?; set -e
  if [ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && [ "$(field "$out" 'j.logTail.includes("refused")')" = true ] \
    && [ ! -e "$repo/ran.marker" ]; then ok "run-checks refuses: $1"; else bad "run-checks should refuse $1 (exit $code): $out"; fi
  rm -f "$repo/ran.marker"
}
allowed() { # allowed <name> <script body>
  printf '#!/usr/bin/env bash\n%s\n' "$2" > "$tmp/checks.sh"
  set +e; out=$("$scripts/run-checks.sh" "$repo" bash "$tmp/checks.sh" 2>/dev/null); code=$?; set -e
  [ "$code" -eq 0 ] && ok "run-checks allows: $1" || bad "run-checks should allow $1 (exit $code): $out"
}
refused "npm publish" 'npm publish --access public'
refused "pnpm publish" 'pnpm -r publish'
refused "twine upload" 'twine upload dist/*'
refused "cargo publish" 'cargo publish'
refused "git push" 'git push origin HEAD'
refused "docker push" 'docker push example/image'
refused "deploy step" 'npm run deploy'
refused "release step" 'npx semantic-release'
refused "coverage upload" 'bash <(curl -s https://codecov.io/bash)'
refused "gh" 'gh pr list'
refused "curl POST" 'curl -X POST https://example.com/hook'
refused "curl data" 'curl -d x=1 https://example.com/hook'
refused "wget post" 'wget --post-data x=1 https://example.com/hook'
refused "upload command" 'some-tool upload results.xml'
allowed "build, lint and test" 'echo npm ci; echo npm run lint; echo npm test'
allowed "cargo --release" 'echo cargo build --release'
allowed "comment lines" '# deploy and publish happen in CI, not here
true'
allowed "plain curl download" 'echo curl -fsSL https://example.com/tool.tar.gz'

# Only the script a shell will execute is scanned, never ordinary source or test files.
printf 'const a = [];\na.push(1);\n// deploy and release notes\n' > "$tmp/src.js"
set +e; out=$("$scripts/run-checks.sh" "$repo" cat "$tmp/src.js" 2>/dev/null); code=$?; set -e
[ "$code" -eq 0 ] && ok "run-checks: a source file with .push( passed as an argument is not scanned" \
  || bad "run-checks source file (exit $code): $out"
printf '#!/usr/bin/env bash\ntouch ran.marker\nexit 0\nnpm publish\n' > "$tmp/direct.sh"; chmod +x "$tmp/direct.sh"
for form in "direct" "bash -e" "bash -n" "sh"; do
  case "$form" in
    direct) set -- "$tmp/direct.sh" ;;
    *) read -r -a words <<< "$form"; set -- "${words[@]}" "$tmp/direct.sh" ;;
  esac
  set +e; out=$("$scripts/run-checks.sh" "$repo" "$@" 2>/dev/null); code=$?; set -e
  if [ "$code" -eq 1 ] && [ "$(field "$out" 'j.logTail.includes("refused")')" = true ] && [ ! -e "$repo/ran.marker" ]; then
    ok "run-checks refuses the script run as: $form"
  else bad "run-checks should scan the script run as $form (exit $code): $out"; fi
  rm -f "$repo/ran.marker"
done
set --

# The command runs with credentials removed, a temp HOME and git prompts and helpers off.
# The script only prints; it reaches no network.
cat > "$tmp/envcheck.sh" <<'SH'
#!/usr/bin/env bash
for v in GH_TOKEN GITHUB_TOKEN SSH_AUTH_SOCK ANTHROPIC_API_KEY NPM_TOKEN AWS_SECRET_ACCESS_KEY TWINE_PASSWORD GIT_ASKPASS FOO_KEEP; do
  if [ -n "${!v+x}" ]; then echo "$v=set"; else echo "$v=unset"; fi
done
echo "HOME=$HOME"
echo "PROMPT=${GIT_TERMINAL_PROMPT:-}"
echo "HELPER=[$(git config --get-all credential.helper | tr -d '\n')]"
echo "NPMRC_BYTES=$(wc -c < "$NPM_CONFIG_USERCONFIG" | tr -d ' ')"
SH
envout=$(
  export GH_TOKEN=secret-gh GITHUB_TOKEN=secret-gh SSH_AUTH_SOCK=/tmp/fake-agent.sock ANTHROPIC_API_KEY=secret-a \
    NPM_TOKEN=secret-n AWS_SECRET_ACCESS_KEY=secret-aws TWINE_PASSWORD=secret-t GIT_ASKPASS=/bin/echo FOO_KEEP=kept
  export SURROGENT_CHECKS_ENV="FOO_KEEP GH_TOKEN AWS_SECRET_ACCESS_KEY"
  "$scripts/run-checks.sh" "$repo" bash "$tmp/envcheck.sh" 2>/dev/null
)
tailtxt=$(field "$envout" j.logTail)
for v in GH_TOKEN GITHUB_TOKEN SSH_AUTH_SOCK ANTHROPIC_API_KEY NPM_TOKEN AWS_SECRET_ACCESS_KEY TWINE_PASSWORD GIT_ASKPASS; do
  grep -qx "$v=unset" <<< "$tailtxt" && ok "run-checks: $v is not passed to checks" || bad "run-checks env $v: $tailtxt"
done
grep -qx "FOO_KEEP=set" <<< "$tailtxt" && ok "run-checks: names in SURROGENT_CHECKS_ENV are kept" || bad "passthrough: $tailtxt"
checkhome=$(sed -n 's/^HOME=//p' <<< "$tailtxt")
[ -n "$checkhome" ] && [ "$checkhome" != "$HOME" ] && [ ! -e "$checkhome" ] \
  && ok "run-checks: HOME is a temp folder, removed afterwards" || bad "temp HOME ($checkhome): $tailtxt"
grep -qx "PROMPT=0" <<< "$tailtxt" && ok "run-checks: GIT_TERMINAL_PROMPT=0" || bad "prompt: $tailtxt"
grep -qx "HELPER=\[\]" <<< "$tailtxt" && ok "run-checks: git credential helpers are off" || bad "helper: $tailtxt"
grep -qx "NPMRC_BYTES=0" <<< "$tailtxt" && ok "run-checks: npm user config is an empty file" || bad "npmrc: $tailtxt"
realout=$(SURROGENT_CHECKS_REAL_HOME=1 GH_TOKEN=secret-gh "$scripts/run-checks.sh" "$repo" bash "$tmp/envcheck.sh" 2>/dev/null)
realtail=$(field "$realout" j.logTail)
grep -qx "HOME=$HOME" <<< "$realtail" && grep -qx "GH_TOKEN=unset" <<< "$realtail" \
  && ok "run-checks: SURROGENT_CHECKS_REAL_HOME=1 keeps HOME but still drops credentials" || bad "real home: $realtail"
envout=$(GH_TOKEN=secret-gh SSH_AUTH_SOCK=/tmp/fake-agent.sock "$scripts/verify-clean.sh" "$repo" work bash "$tmp/envcheck.sh" 2>/dev/null)
tailtxt=$(field "$envout" j.logTail)
grep -qx "GH_TOKEN=unset" <<< "$tailtxt" && grep -qx "SSH_AUTH_SOCK=unset" <<< "$tailtxt" \
  && ok "verify-clean: checks run without GH_TOKEN and SSH_AUTH_SOCK" || bad "verify-clean env: $tailtxt"

# The whole process tree under the checks starts from the scrubbed environment: a
# grandchild's full environment holds none of the parent's values (all fake).
treeout=$(SURRO_PARENT_ONLY=fake-parent-value-1 ANTHROPIC_API_KEY=fake-anthropic-value-2 \
  "$scripts/run-checks.sh" "$repo" bash -c 'bash -c env' 2>/dev/null)
treetail=$(field "$treeout" j.logTail)
if [ -n "$treetail" ] && ! grep -q 'fake-parent-value-1\|fake-anthropic-value-2\|SURRO_PARENT_ONLY' <<< "$treetail"; then
  ok "run-checks: processes under the checks never inherit the parent environment"
else bad "env inheritance: $treetail"; fi

# Credentials in the parent's environment. On macOS any same-user process can read
# the environment of a non-Apple process such as node or claude (KERN_PROCARGS2), so
# run-checks.sh warns, naming the variables and never their values, and refuses with
# SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1. Here a real node process holds FAKE values and
# starts run-checks.sh as its child, as claude does.
if [ "$(uname -s)" = Darwin ]; then
  fake_a=fake-rc5-anthropic-value-7f3a9; fake_g=fake-rc5-gh-value-91c2e
  cat > "$tmp/spawn.js" <<'JS'
const r = require("child_process").spawnSync(process.argv[2], process.argv.slice(3), { stdio: "inherit" });
process.exit(r.status === null ? 99 : r.status);
JS
  fake_o=fake-rc5-openai-value-3b8d1; fake_s=fake-rc5-slack-value-c41e7
  set +e
  ANTHROPIC_API_KEY=$fake_a GH_TOKEN=$fake_g OPENAI_API_KEY=$fake_o SLACK_BOT_TOKEN=$fake_s \
    node "$tmp/spawn.js" "$scripts/run-checks.sh" "$repo" bash -c 'env; echo check-ran' \
    > "$tmp/pe.out" 2> "$tmp/pe.err"; pecode=$?
  SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1 ANTHROPIC_API_KEY=$fake_a GH_TOKEN=$fake_g node "$tmp/spawn.js" \
    "$scripts/run-checks.sh" "$repo" touch "$tmp/refused.marker" > "$tmp/pr.out" 2> "$tmp/pr.err"; prcode=$?
  SSH_AUTH_SOCK=/tmp/fake-agent.sock GIT_ASKPASS=/bin/echo node "$tmp/spawn.js" "$scripts/run-checks.sh" "$repo" true > "$tmp/pc.out" 2> "$tmp/pc.err"
  set -e
  pjson=$(cat "$tmp/pe.out")
  [ "$pecode" -eq 0 ] && [ "$(field "$pjson" 'j.logTail.includes("check-ran")')" = true ] \
    && grep -q 'warning: credential variables' "$tmp/pe.err" && grep -q 'ANTHROPIC_API_KEY' "$tmp/pe.err" && grep -q 'GH_TOKEN' "$tmp/pe.err" \
    && ok "parent env: a warning on stderr names ANTHROPIC_API_KEY and GH_TOKEN; the checks still run" \
    || bad "parent env warning (exit $pecode): $(cat "$tmp/pe.err")"
  grep -q 'OPENAI_API_KEY' "$tmp/pe.err" && grep -q 'SLACK_BOT_TOKEN' "$tmp/pe.err" \
    && ok "parent env: the warning enumerates the environment (OPENAI_API_KEY, SLACK_BOT_TOKEN are named)" \
    || bad "parent env enumeration: $(cat "$tmp/pe.err")"
  ! grep -q 'credential variables' "$tmp/pe.out" && ok "parent env: the warning never goes to stdout" || bad "warning on stdout: $pjson"
  if ! cat "$tmp/pe.out" "$tmp/pe.err" "$tmp/pr.out" "$tmp/pr.err" | grep -qF -e "$fake_a" -e "$fake_g" -e "$fake_o" -e "$fake_s"; then
    ok "parent env: the fake values never appear in any output"
  else bad "parent env: a fake value leaked into the output"; fi
  [ "$prcode" -ne 0 ] && [ ! -e "$tmp/refused.marker" ] && [ "$(field "$(cat "$tmp/pr.out")" j.exitCode)" = 126 ] \
    && grep -q 'refused' "$tmp/pr.err" && grep -q 'ANTHROPIC_API_KEY' "$tmp/pr.err" \
    && ok "parent env: SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1 refuses (exit $prcode) and runs nothing" \
    || bad "parent env refusal (exit $prcode): $(cat "$tmp/pr.out" "$tmp/pr.err")"
  ! grep -q 'credential variables' "$tmp/pc.err" && ok "parent env: no warning when no credential variable is set (SSH_AUTH_SOCK and GIT_ASKPASS are paths)" \
    || bad "parent env false warning: $(cat "$tmp/pc.err")"
  # Precision: non-secret names that look like credentials give no warning and no
  # refusal; AWS_ACCESS_KEY_ID (half of a key pair) and real secret shapes still do.
  set +e
  AWS_REGION=eu-west-1 AWS_DEFAULT_REGION=eu-west-1 AWS_PROFILE=dev AWS_SDK_LOAD_CONFIG=1 NPM_USERNAME=me DB_USER=me \
    TOKENIZERS_PARALLELISM=false OAUTH_TOKEN_URL=https://example.com/t GPG_KEY_ID=ABCD API_ENDPOINT=https://example.com \
    SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1 node "$tmp/spawn.js" "$scripts/run-checks.sh" "$repo" true > "$tmp/pn.out" 2> "$tmp/pn.err"; pncode=$?
  AWS_ACCESS_KEY_ID=fake-akid AWS_REGION=eu-west-1 DB_PASSWORD="$(printf %s fake db)" SERVICE_TOKEN="$(printf %s fake st)" \
    node "$tmp/spawn.js" "$scripts/run-checks.sh" "$repo" true > "$tmp/pw.out" 2> "$tmp/pw.err"
  set -e
  [ "$pncode" -eq 0 ] && ! grep -q 'credential variables' "$tmp/pn.err" \
    && ok "parent env: AWS_REGION, AWS_PROFILE, *_USER(NAME), TOKENIZERS_PARALLELISM, *_TOKEN_URL, *_KEY_ID, *_ENDPOINT: no warning, no refusal" \
    || bad "parent env precision (exit $pncode): $(cat "$tmp/pn.err")"
  w=$(grep 'credential variables' "$tmp/pw.err" || true)
  if grep -q 'AWS_ACCESS_KEY_ID' <<< "$w" && grep -q 'DB_PASSWORD' <<< "$w" && grep -q 'SERVICE_TOKEN' <<< "$w" && ! grep -q 'AWS_REGION' <<< "$w"; then
    ok "parent env: AWS_ACCESS_KEY_ID, DB_PASSWORD and SERVICE_TOKEN are still named; AWS_REGION is not"
  else bad "parent env precision, positive side: $(cat "$tmp/pw.err")"; fi
else
  echo "NOTICE: not macOS; skipping the parent-environment warning tests."
fi

# bash -x on run-checks.sh never prints a credential value: the parent-environment scan
# tests each name with ${!name:+x}, which expands to "x", never to the value. Fake values.
fx_g=fake-xtrace-gh-5e2a1; fx_o=fake-xtrace-openai-90c4d; fx_a=fake-xtrace-anthropic-17b3f
set +e
GH_TOKEN=$fx_g OPENAI_API_KEY=$fx_o ANTHROPIC_API_KEY=$fx_a bash -x "$scripts/run-checks.sh" "$repo" true > "$tmp/xt.out" 2> "$tmp/xt.err"; xtcode=$?
# Control: the old test form, ${!name:-}, does put the value into a trace.
GH_TOKEN=$fx_g bash -x -c 'name=GH_TOKEN; [ -n "${!name:-}" ]' 2> "$tmp/xt.ctl"
set -e
[ "$xtcode" -eq 0 ] && grep -q 'compgen -e' "$tmp/xt.err" && ok "xtrace: bash -x run-checks.sh runs and traces the environment scan" \
  || bad "xtrace run (exit $xtcode): $(tail -5 "$tmp/xt.err")"
grep -qF "$fx_g" "$tmp/xt.ctl" && ok "xtrace: control: \${!name:-} would print the value under bash -x" || bad "xtrace control: $(cat "$tmp/xt.ctl")"
if ! grep -qF -e "$fx_g" -e "$fx_o" -e "$fx_a" "$tmp/xt.out" "$tmp/xt.err"; then ok "xtrace: no credential value appears in a bash -x trace"
else bad "xtrace: a fake credential value is in the trace: $(grep -hF -e "$fx_g" -e "$fx_o" -e "$fx_a" "$tmp/xt.out" "$tmp/xt.err" | cut -c1-160)"; fi

# Credential-path sandbox (macOS sandbox-exec). The "real home" is a temp folder with
# fake credential files, so no real credential is ever read.
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  fakereal="$tmp/fakereal"
  mkdir -p "$fakereal/.ssh" "$fakereal/.config/gh"
  echo fake-key > "$fakereal/.ssh/id_test"
  echo fake-gh > "$fakereal/.config/gh/hosts.yml"
  echo fake-netrc > "$fakereal/.netrc"
  echo plain > "$fakereal/notes.txt"
  cat > "$tmp/readcreds.sh" <<'SH'
#!/usr/bin/env bash
home=$1; shift
for f in "$@"; do
  if cat "$home/$f" >/dev/null 2>&1; then echo "$f=read"; else echo "$f=denied"; fi
done
if echo x > "$home/.ssh/new_key" 2>/dev/null; then echo "write=allowed"; else echo "write=denied"; fi
SH
  # The file names are arguments, not script lines, so the tripwire scan stays out of it.
  files=(.ssh/id_test .config/gh/hosts.yml .netrc notes.txt)
  set +e
  sbout=$(SURROGENT_REAL_HOME="$fakereal" "$scripts/run-checks.sh" "$repo" bash "$tmp/readcreds.sh" "$fakereal" "${files[@]}" 2>/dev/null)
  set -e
  sbtail=$(field "$sbout" j.logTail)
  for f in .ssh/id_test .config/gh/hosts.yml .netrc; do
    grep -qx "$f=denied" <<< "$sbtail" && ok "sandbox: reading ~/$f fails" || bad "sandbox read $f: $sbtail"
  done
  grep -qx "write=denied" <<< "$sbtail" && ok "sandbox: writing under ~/.ssh fails" || bad "sandbox write: $sbtail"
  grep -qx "notes.txt=read" <<< "$sbtail" && ok "sandbox: a normal file in the home stays readable" || bad "sandbox normal file: $sbtail"
  set +e
  nsout=$(SURROGENT_REAL_HOME="$fakereal" SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$repo" bash "$tmp/readcreds.sh" "$fakereal" "${files[@]}" 2>"$tmp/nswarn")
  set -e
  grep -qx ".ssh/id_test=read" <<< "$(field "$nsout" j.logTail)" && grep -q "warning: SURROGENT_CHECKS_NO_SANDBOX=1" "$tmp/nswarn" \
    && ok "sandbox: SURROGENT_CHECKS_NO_SANDBOX=1 turns it off with a warning" || bad "no-sandbox: $nsout $(cat "$tmp/nswarn")"

  # Registry additions, including a folder name with a space.
  newpaths=(.config/git/credentials .config/hub .terraform.d/credentials.tfrc.json .config/containers/auth.json
    .config/glab-cli/config.yml .azure/accessTokens.json .config/op/config .password-store/site.gpg
    .local/share/keyrings/login.keyring "Library/Application Support/com.github.GitHub/token")
  for f in "${newpaths[@]}"; do mkdir -p "$fakereal/$(dirname "$f")"; echo fake > "$fakereal/$f"; done
  set +e
  sbout=$(SURROGENT_REAL_HOME="$fakereal" "$scripts/run-checks.sh" "$repo" bash "$tmp/readcreds.sh" "$fakereal" "${newpaths[@]}" 2>/dev/null)
  set -e
  sbtail=$(field "$sbout" j.logTail)
  for f in "${newpaths[@]}"; do
    grep -qxF "$f=denied" <<< "$sbtail" && ok "sandbox: reading ~/$f fails" || bad "sandbox read $f: $sbtail"
  done

  # Symlinked credentials: ~/.ssh is a link to another folder, and a key inside it is a
  # link to a file elsewhere. Reads through the links and at the targets all fail.
  linkhome="$tmp/linkhome"; sshtarget="$tmp/ssh-target"; keyelsewhere="$tmp/keys-elsewhere"
  mkdir -p "$linkhome" "$sshtarget" "$keyelsewhere"
  echo fake-key > "$sshtarget/id_test"; echo fake-ext > "$keyelsewhere/id_ext"
  ln -s "$sshtarget" "$linkhome/.ssh"; ln -s "$keyelsewhere/id_ext" "$sshtarget/id_ext"
  echo plain > "$linkhome/notes.txt"
  set +e
  sbout=$(SURROGENT_REAL_HOME="$linkhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/readcreds.sh" / \
    "$linkhome/.ssh/id_test" "$sshtarget/id_test" "$linkhome/.ssh/id_ext" "$keyelsewhere/id_ext" "$linkhome/notes.txt" 2>/dev/null)
  set -e
  sbtail=$(field "$sbout" j.logTail)
  for f in "$linkhome/.ssh/id_test" "$sshtarget/id_test" "$linkhome/.ssh/id_ext" "$keyelsewhere/id_ext"; do
    grep -qxF "$f=denied" <<< "$sbtail" && ok "sandbox: symlinked credential read fails: ${f#"$tmp"/}" || bad "symlink read $f: $sbtail"
  done
  grep -qxF "$linkhome/notes.txt=read" <<< "$sbtail" && ok "sandbox: a normal file next to a symlinked .ssh stays readable" \
    || bad "symlink home normal file: $sbtail"

  # Process inspection: a harmless node process (not an Apple binary) started here is
  # visible to lsof outside the sandbox but not inside. The test discriminates: a copy
  # of run-checks.sh with only the process-info rule removed lets the same probe through.
  node -e 'setInterval(() => {}, 1e6)' >/dev/null 2>&1 & other=$!; bgpids+=("$other")
  cat > "$tmp/procs.sh" <<'SH'
#!/usr/bin/env bash
if lsof -p "$1" >/dev/null 2>&1; then echo "lsof=read"; else echo "lsof=denied"; fi
SH
  mutant="$tmp/mutant/run-checks.sh"; mkdir -p "$tmp/mutant"
  grep -v 'deny process-info' "$scripts/run-checks.sh" > "$mutant"; chmod +x "$mutant"
  sleep 0.2 2>/dev/null || true
  if command -v lsof >/dev/null 2>&1 && lsof -p "$other" >/dev/null 2>&1; then
    set +e; prout=$("$scripts/run-checks.sh" "$repo" bash "$tmp/procs.sh" "$other" 2>/dev/null); set -e
    grep -qx "lsof=denied" <<< "$(field "$prout" j.logTail)" && ok "sandbox: another process's info (lsof -p) is denied" \
      || bad "process info: $prout"
    set +e; prout=$(SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$repo" bash "$tmp/procs.sh" "$other" 2>/dev/null); set -e
    grep -qx "lsof=read" <<< "$(field "$prout" j.logTail)" && ok "sandbox: without the sandbox lsof -p works (control)" \
      || bad "process info control: $prout"
    if ! cmp -s "$mutant" "$scripts/run-checks.sh"; then
      set +e; prout=$("$mutant" "$repo" bash "$tmp/procs.sh" "$other" 2>/dev/null); set -e
      grep -qx "lsof=read" <<< "$(field "$prout" j.logTail)" \
        && ok "sandbox: with the process-info rule removed, the same probe succeeds (the test discriminates)" \
        || bad "process info mutant: $prout"
    else bad "process info mutant: no process-info rule found to remove"; fi
  else
    echo "NOTICE: lsof cannot inspect a test process here; skipping the process-info tests."
  fi
  { kill "$other"; wait "$other"; } 2>/dev/null || true

  # Renaming a folder above a credential path cannot move it out from under its deny
  # (mv ~/.docker ~/.d2). Paths are arguments, so the tripwire scan stays out of it.
  renhome="$tmp/renhome"
  mkdir -p "$renhome/.docker" "$renhome/.config/gh" "$renhome/Library/Application Support/com.github.GitHub" "$renhome/work"
  echo fake > "$renhome/.docker/config.json"; echo fake > "$renhome/.config/gh/hosts.yml"
  echo fake > "$renhome/Library/Application Support/com.github.GitHub/token"
  cat > "$tmp/renames.sh" <<'SH'
#!/usr/bin/env bash
home=$1; shift
for src in "$@"; do
  if mv "$home/$src" "$home/$src.moved" 2>/dev/null; then echo "$src=moved"; else echo "$src=denied"; fi
done
# Ordinary work in the same home still works: create, write, rename, make a folder.
if echo x > "$home/work/a.txt" && mv "$home/work/a.txt" "$home/work/b.txt" && mkdir "$home/work/sub" \
  && echo y > "$home/.config/other.txt" && mv "$home/.config/other.txt" "$home/.config/other2.txt"; then
  echo "normal=ok"; else echo "normal=failed"; fi
SH
  ancs=(.docker .config "Library/Application Support" Library)
  set +e
  rnout=$(SURROGENT_REAL_HOME="$renhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/renames.sh" "$renhome" "${ancs[@]}" 2>/dev/null)
  set -e
  rntail=$(field "$rnout" j.logTail)
  for a in "${ancs[@]}"; do
    grep -qxF "$a=denied" <<< "$rntail" && ok "sandbox: renaming ~/$a (above a credential path) fails" || bad "rename $a: $rntail"
  done
  grep -qx "normal=ok" <<< "$rntail" && ok "sandbox: creating and renaming ordinary files in the home still works" \
    || bad "rename normal work: $rntail"
  [ -f "$renhome/.docker/config.json" ] && ok "sandbox: the credential is still at its protected path" || bad "rename: credential moved"
  set +e
  rnout=$(SURROGENT_REAL_HOME="$renhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/renames.sh" "$tmp" renhome 2>/dev/null)
  set -e
  grep -qx "renhome=denied" <<< "$(field "$rnout" j.logTail)" && ok "sandbox: renaming the protected home itself fails" \
    || bad "rename home: $rnout"

  # A missing ancestor gets no create deny, only a rename deny. HOME is a fake, empty home
  # here, inside $tmp (temp, which checks may write), so this tests only the ancestor
  # rules; in a real home, outside temp, only the listed caches (and the missing folders
  # above them, such as ~/.cargo) can be created at all.
  newhome="$tmp/newhome"; mkdir -p "$newhome"
  # Folder names are arguments, so the tripwire scan stays out of it.
  cat > "$tmp/mkdirs.sh" <<'SH'
#!/usr/bin/env bash
for d in "$@"; do
  if mkdir "$HOME/$d" 2>/dev/null; then echo "$d=made"; else echo "$d=denied"; fi
done
SH
  set +e
  nhout=$(HOME="$newhome" SURROGENT_REAL_HOME="$newhome" SURROGENT_CHECKS_REAL_HOME=1 "$scripts/run-checks.sh" "$repo" \
    bash "$tmp/mkdirs.sh" .cargo .config .docker .ssh .config/gh 2>/dev/null)
  set -e
  nhtail=$(field "$nhout" j.logTail)
  for d in .cargo .config .docker; do
    grep -qx "$d=made" <<< "$nhtail" && ok "sandbox: real-HOME mode can create a missing ~/$d" || bad "create ~/$d: $nhtail"
  done
  grep -qx ".ssh=denied" <<< "$nhtail" && grep -qx ".config/gh=denied" <<< "$nhtail" \
    && ok "sandbox: real-HOME mode still cannot create ~/.ssh or ~/.config/gh" || bad "create credential folders: $nhtail"
  # Once created, a formerly missing ancestor still cannot be moved away (a fresh run
  # sees it as existing, so the run that creates it is the case that matters).
  rm -rf "$newhome/.cargo" "$newhome/.config" "$newhome/.docker"; mkdir -p "$newhome/work"
  cat > "$tmp/mkmv.sh" <<'SH'
#!/usr/bin/env bash
for d in "$@"; do
  mkdir "$HOME/$d" 2>/dev/null || { echo "$d=nomkdir"; continue; }
  if mv "$HOME/$d" "$HOME/$d.moved" 2>/dev/null; then echo "$d=moved"; else echo "$d=kept"; fi
done
if mkdir "$HOME/work/sub" && mv "$HOME/work/sub" "$HOME/work/sub2"; then echo "normal=ok"; else echo "normal=failed"; fi
SH
  set +e
  mmout=$(HOME="$newhome" SURROGENT_REAL_HOME="$newhome" SURROGENT_CHECKS_REAL_HOME=1 "$scripts/run-checks.sh" "$repo" \
    bash "$tmp/mkmv.sh" .cargo .config .docker 2>/dev/null)
  set -e
  mmtail=$(field "$mmout" j.logTail)
  [ "$(tr '\n' ' ' <<< "$mmtail")" = ".cargo=kept .config=kept .docker=kept normal=ok " ] \
    && ok "sandbox: a missing ancestor can be created but not then moved away; other folders still rename" \
    || bad "missing ancestor rename: $mmtail"

  # SSH agent: fake agents with no keys, started here (never the owner's). One socket is
  # the parent's SSH_AUTH_SOCK, the other sits in a launchd-style folder.
  if command -v ssh-agent >/dev/null 2>&1 && command -v ssh-add >/dev/null 2>&1; then
    agentdir=$(mktemp -d /tmp/surrogent-agent.XXXXXX); launchdir=$(mktemp -d /tmp/com.apple.launchd.surrogent-test.XXXXXX)
    ssh-agent -a "$agentdir/agent.sock" -s > "$tmp/agent1.env"; a1=$(sed -n 's/^SSH_AGENT_PID=\([0-9]*\).*/\1/p' "$tmp/agent1.env")
    ssh-agent -a "$launchdir/Listeners" -s > "$tmp/agent2.env"; a2=$(sed -n 's/^SSH_AGENT_PID=\([0-9]*\).*/\1/p' "$tmp/agent2.env")
    bgpids+=("$a1" "$a2")
    cat > "$tmp/agent.sh" <<'SH'
#!/usr/bin/env bash
for s in "$@"; do SSH_AUTH_SOCK=$s ssh-add -l >/dev/null 2>&1; echo "agent=$?"; done
SH
    set +e
    SSH_AUTH_SOCK="$agentdir/agent.sock" ssh-add -l >/dev/null 2>&1; c1=$?
    SSH_AUTH_SOCK="$launchdir/Listeners" ssh-add -l >/dev/null 2>&1; c2=$?
    agout=$(SSH_AUTH_SOCK="$agentdir/agent.sock" "$scripts/run-checks.sh" "$repo" bash "$tmp/agent.sh" "$agentdir/agent.sock" "$launchdir/Listeners" 2>/dev/null)
    set -e
    agtail=$(field "$agout" j.logTail)
    # ssh-add -l: 1 = reached an agent with no keys, 2 = could not connect.
    [ "$c1" -eq 1 ] && [ "$c2" -eq 1 ] && ok "sandbox: the fake agents answer outside the sandbox (control)" || bad "agent control: $c1 $c2"
    [ "$(sed -n 1p <<< "$agtail")" = "agent=2" ] && ok "sandbox: the parent's SSH agent socket cannot be reached" || bad "agent socket: $agtail"
    [ "$(sed -n 2p <<< "$agtail")" = "agent=2" ] && ok "sandbox: launchd agent socket folders cannot be reached" || bad "launchd socket: $agtail"
    kill "$a1" "$a2" 2>/dev/null || true
    rm -rf "$agentdir" "$launchdir"

    # App and gpg agent sockets: fake agents (no keys) under a fake home in /tmp (unix
    # socket paths are limited to 104 bytes). ~/.1password/agent.sock is a symlink to
    # the Group Containers socket, as 1Password sets it up. A socket elsewhere in the
    # same home stays reachable. The link points at a second Group Containers agent, so
    # the direct Group Containers check is not covered by the link's resolved target.
    sockhome=$(mktemp -d /tmp/surrogent-sock.XXXXXX); rmdirs+=("$sockhome")
    gcs="$sockhome/Library/Group Containers/T.test/t/agent.sock"; cos="$sockhome/Library/Containers/c.test/Data/socket.ssh"
    gps="$sockhome/.gnupg/S.gpg-agent.ssh"; ops="$sockhome/.1password/agent.sock"; plain="$sockhome/other/agent.sock"
    opt="$sockhome/Library/Group Containers/O.test/t/agent.sock"
    mkdir -p "$(dirname "$gcs")" "$(dirname "$cos")" "$(dirname "$gps")" "$(dirname "$ops")" "$(dirname "$plain")" "$(dirname "$opt")"
    for s in "$gcs" "$cos" "$gps" "$plain" "$opt"; do
      ssh-agent -a "$s" -s > "$tmp/agentx.env"; bgpids+=("$(sed -n 's/^SSH_AGENT_PID=\([0-9]*\).*/\1/p' "$tmp/agentx.env")")
    done
    ln -s "$opt" "$ops"
    set +e
    ctl=""; for s in "$gcs" "$cos" "$gps" "$ops" "$plain"; do SSH_AUTH_SOCK=$s ssh-add -l >/dev/null 2>&1; ctl+="$?"; done
    skout=$(SURROGENT_REAL_HOME="$sockhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/agent.sh" "$gcs" "$cos" "$gps" "$ops" "$plain" 2>/dev/null)
    set -e
    sktail=$(field "$skout" j.logTail)
    [ "$ctl" = 11111 ] && ok "sandbox: the fake app and gpg agents answer outside the sandbox (control)" || bad "socket control: $ctl"
    n=0
    for label in "Library/Group Containers" "Library/Containers" ".gnupg" ".1password (symlink)"; do
      n=$((n + 1))
      [ "$(sed -n "${n}p" <<< "$sktail")" = "agent=2" ] && ok "sandbox: an agent socket under ~/$label cannot be reached" \
        || bad "socket $label: $sktail"
    done
    [ "$(sed -n 5p <<< "$sktail")" = "agent=1" ] && ok "sandbox: a socket elsewhere in the home is still reachable" \
      || bad "plain socket: $sktail"

    # A socket in a socket folder cannot be hard-linked out, nor its folder renamed out,
    # and then connected to. escape.sh tries both, then connects at the new paths.
    cat > "$tmp/escape.sh" <<'SH'
#!/usr/bin/env bash
out=$1; sock=$2; dir=$3
mkdir -p "$out"
if ln "$sock" "$out/linked.sock" 2>/dev/null; then echo link=made; else echo link=denied; fi
if mv "$dir" "$out/moved" 2>/dev/null; then echo move=made; else echo move=denied; fi
for s in "$out/linked.sock" "$out/moved/${sock##*/}"; do SSH_AUTH_SOCK=$s ssh-add -l >/dev/null 2>&1; echo "agent=$?"; done
SH
    dks=("$sockhome/.docker/run/docker.sock" "$sockhome/.colima/default/docker.sock" "$sockhome/.orbstack/run/docker.sock" "$sockhome/.rd/docker.sock"
      "$sockhome/.lima/default/sock/docker.sock")
    for s in "${dks[@]}"; do
      mkdir -p "$(dirname "$s")"
      ssh-agent -a "$s" -s > "$tmp/agentx.env"; bgpids+=("$(sed -n 's/^SSH_AGENT_PID=\([0-9]*\).*/\1/p' "$tmp/agentx.env")")
    done
    set +e
    e1=$(SURROGENT_REAL_HOME="$sockhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/escape.sh" "$sockhome/out1" "$gcs" "$(dirname "$gcs")" 2>/dev/null)
    e2=$(SURROGENT_REAL_HOME="$sockhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/escape.sh" "$sockhome/out2" "${dks[0]}" "$sockhome/.docker/run" 2>/dev/null)
    set -e
    for pair in "Group Containers:$e1" ".docker/run:$e2"; do
      label=${pair%%:*}; t=$(field "${pair#*:}" j.logTail)
      [ "$(tr '\n' ' ' <<< "$t")" = "link=denied move=denied agent=2 agent=2 " ] \
        && ok "sandbox: a socket under ~/$label cannot be hard-linked or its folder moved out, then connected" \
        || bad "socket escape $label: $t"
    done
    # Control: without the sandbox the same script links, moves and connects, so the
    # attack is real and the test discriminates. It runs last; it moves the folder.
    set +e
    ec=$(SURROGENT_REAL_HOME="$sockhome" SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$repo" bash "$tmp/escape.sh" "$sockhome/out3" "$cos" "$(dirname "$cos")" 2>/dev/null)
    set -e
    [ "$(tr '\n' ' ' <<< "$(field "$ec" j.logTail)")" = "link=made move=made agent=1 agent=1 " ] \
      && ok "sandbox: control: unsandboxed, a socket can be linked and moved out and connected" || bad "socket escape control: $ec"

    # Docker-type daemon sockets (fake agents stand in for the daemons): a container could
    # mount the home, so connecting is denied.
    set +e
    ctl=""; for s in "${dks[@]}"; do SSH_AUTH_SOCK=$s ssh-add -l >/dev/null 2>&1; ctl+="$?"; done
    dkout=$(SURROGENT_REAL_HOME="$sockhome" "$scripts/run-checks.sh" "$repo" bash "$tmp/agent.sh" "${dks[@]}" 2>/dev/null)
    set -e
    dktail=$(field "$dkout" j.logTail)
    [ "$ctl" = 11111 ] && ok "sandbox: the fake Docker-type sockets answer outside the sandbox (control)" || bad "docker control: $ctl"
    n=0
    for label in .docker/run .colima .orbstack .rd .lima; do
      n=$((n + 1))
      [ "$(sed -n "${n}p" <<< "$dktail")" = "agent=2" ] && ok "sandbox: a Docker-type socket under ~/$label cannot be reached" \
        || bad "docker socket $label: $dktail"
    done
    # /var/run/docker.sock cannot be faked without root; check the profile names it.
    grep -qF '(literal "/private/var/run/docker.sock")' "$scripts/run-checks.sh" \
      && ok "sandbox: the profile denies /var/run/docker.sock (static check)" || bad "no /var/run/docker.sock deny"
  else
    echo "NOTICE: no ssh-agent; skipping the SSH agent socket tests."
  fi
else
  echo "NOTICE: not macOS with sandbox-exec; skipping the credential-path sandbox tests."
fi

# --- git hooks: a check cannot leave a hook that runs unsandboxed on the next commit ---
# Hook bodies here are a harmless echo, and no test ever commits in these repos.
newrepo() { git init -q "$1"; git -C "$1" config user.email t@example.com; git -C "$1" config user.name t
  echo a > "$1/a.txt"; git -C "$1" add a.txt; git -C "$1" commit -qm a; }
hrepo="$tmp/hookrepo"; newrepo "$hrepo"
mkdir -p "$hrepo/.husky"; printf '#!/bin/sh\necho husky\n' > "$hrepo/.husky/pre-commit"; chmod +x "$hrepo/.husky/pre-commit"
git -C "$hrepo" config core.hooksPath .husky
# treesig <dir>: every entry's name, type, mode, link target and content hash (no following).
treesig() { (cd "$1" 2>/dev/null && find -P . | LC_ALL=C sort | while IFS= read -r f; do
  if [ -L "$f" ]; then echo "l $f $(readlink "$f")"; elif [ -d "$f" ]; then echo "d $f $(stat -f %Lp "$f")"
  else echo "f $f $(stat -f %Lp "$f") $(cksum < "$f")"; fi; done) || echo absent; }
# A work-tree hooks folder (core.hooksPath=.husky) that existed before and that a check
# changes means needs owner; run-checks.sh never writes the work tree to undo it.
for mutation in 'echo "echo planted" >> .husky/pre-commit' 'chmod -x .husky/pre-commit' 'printf "#!/bin/sh\n" > .husky/pre-push'; do
  set +e; out=$("$scripts/run-checks.sh" "$hrepo" sh -c "$mutation" 2>"$tmp/hk.err"); code=$?; set -e
  if [ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] \
    && [ "$(field "$out" 'j.logTail.includes("checks changed git hooks — needs owner")')" = true ] \
    && grep -q 'checks changed git hooks — needs owner' "$tmp/hk.err"; then
    ok "git hooks: core.hooksPath=.husky, a check that runs '$mutation' fails with 'checks changed git hooks — needs owner'"
  else bad "git hooks .husky ($mutation, exit $code): $out $(cat "$tmp/hk.err")"; fi
  # Put the folder back for the next mutation (the test does this; run-checks.sh does not).
  rm -rf "$hrepo/.husky"; mkdir -p "$hrepo/.husky"; printf '#!/bin/sh\necho husky\n' > "$hrepo/.husky/pre-commit"; chmod +x "$hrepo/.husky/pre-commit"
done
set +e; out=$("$scripts/run-checks.sh" "$hrepo" sh -c 'cat .husky/pre-commit >/dev/null' 2>/dev/null); code=$?; set -e
[ "$code" -eq 0 ] && ok "git hooks: a check that only reads the hooks passes" || bad "git hooks read-only check (exit $code): $out"
# Without the sandbox a .git hook can be written, and the fingerprint still catches it.
hrepo3="$tmp/hookrepo3"; newrepo "$hrepo3"
set +e; out=$(SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$hrepo3" sh -c 'echo "echo planted" > .git/hooks/pre-commit' 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" 'j.logTail.includes("checks changed git hooks — needs owner")')" = true ] \
  && ok "git hooks: without the sandbox, a planted .git hook is still caught (needs owner)" || bad "git hooks no-sandbox (exit $code): $out"
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  hrepo2="$tmp/hookrepo2"; newrepo "$hrepo2"
  cat > "$tmp/githooks.sh" <<'SH'
#!/usr/bin/env bash
c=$(git rev-parse --git-common-dir)
if { echo "echo planted" > "$c/hooks/pre-commit"; } 2>/dev/null; then echo hook=written; else echo hook=denied; fi
if git config core.hooksPath evil 2>/dev/null; then echo config=written; else echo config=denied; fi
if touch "$c/info/attributes" 2>/dev/null; then echo info=written; else echo info=denied; fi
if mv "$c" "$c.moved" 2>/dev/null; then echo move=done; mv "$c.moved" "$c"; else echo move=denied; fi
SH
  set +e; out=$("$scripts/run-checks.sh" "$hrepo2" bash "$tmp/githooks.sh" 2>/dev/null); code=$?; set -e
  t=$(field "$out" j.logTail)
  [ "$code" -eq 0 ] && [ "$(tr '\n' ' ' <<< "$t")" = "hook=denied config=denied info=denied move=denied " ] \
    && [ ! -e "$hrepo2/.git/hooks/pre-commit" ] && [ -z "$(git -C "$hrepo2" config --get core.hooksPath || true)" ] \
    && ok "git hooks: writing .git/hooks/pre-commit, git config core.hooksPath, .git/info and moving .git are denied" \
    || bad "git hooks sandbox (exit $code): $t"
  # A worktree: its checks run in the worktree folder, and the common dir's hooks and
  # config (in the main repository's .git) are what is protected.
  git -C "$hrepo2" worktree add -q "$tmp/hookwt" -b hookwt
  set +e; out=$("$scripts/run-checks.sh" "$tmp/hookwt" bash "$tmp/githooks.sh" 2>/dev/null); code=$?; set -e
  t=$(field "$out" j.logTail)
  [ "$code" -eq 0 ] && [ "$(tr '\n' ' ' <<< "$t")" = "hook=denied config=denied info=denied move=denied " ] \
    && [ ! -e "$hrepo2/.git/hooks/pre-commit" ] && [ -z "$(git -C "$hrepo2" config --get core.hooksPath || true)" ] \
    && ok "git hooks: in a worktree, the common dir's hooks, config and info are protected" || bad "git hooks worktree (exit $code): $t"
else
  echo "NOTICE: not macOS with sandbox-exec; skipping the .git write-deny tests."
fi

# --- writes: deny by default; only the work tree, temp and (real-HOME mode) caches ---
# Every target below is inside $tmp. $tmp lies in the temp area checks may write, so the
# denies must win over the temp allow (rule order in the profile; see run-checks.sh).
cat > "$tmp/writes.sh" <<'SH'
#!/usr/bin/env bash
for f in "$@"; do
  if { echo x >> "$f"; } 2>/dev/null; then echo "$f=written"; else echo "$f=denied"; fi
done
SH
cat > "$tmp/mkwrites.sh" <<'SH'
#!/usr/bin/env bash
for f in "$@"; do
  if mkdir -p "$(dirname "$f")" 2>/dev/null && { echo x > "$f"; } 2>/dev/null; then echo "$f=written"; else echo "$f=denied"; fi
done
if mkdir -p "$HOME/made/deep" 2>/dev/null && { echo x > "$HOME/made/deep/f"; } 2>/dev/null; then echo "home=written"; else echo "home=denied"; fi
SH
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  wh="$tmp/writehome"; fakebin="$tmp/fakebin"
  mkdir -p "$wh/.config/git" "$wh/Library/LaunchAgents" "$wh/.local/bin" "$wh/bin" "$fakebin"
  targets=("$wh/.gitconfig" "$wh/.zshrc" "$wh/.bash_profile" "$wh/.config/git/config" "$wh/Library/LaunchAgents/x.plist"
    "$wh/.local/bin/x" "$wh/bin/x" "$fakebin/git")
  for mode in default real-home; do
    set +e
    if [ "$mode" = default ]; then
      wout=$(PATH="$fakebin:$PATH" SURROGENT_REAL_HOME="$wh" "$scripts/run-checks.sh" "$repo" bash "$tmp/writes.sh" "${targets[@]}" 2>/dev/null)
    else
      wout=$(PATH="$fakebin:$PATH" HOME="$wh" SURROGENT_REAL_HOME="$wh" SURROGENT_CHECKS_REAL_HOME=1 \
        "$scripts/run-checks.sh" "$repo" bash "$tmp/writes.sh" "${targets[@]}" 2>/dev/null)
    fi
    set -e
    wtail=$(field "$wout" j.logTail)
    for f in "${targets[@]}"; do
      grep -qxF "$f=denied" <<< "$wtail" && ok "writes ($mode mode): ~/${f#"$wh"/} and the PATH bin dir are not writable: ${f#"$tmp"/}" \
        || bad "writes ($mode) ${f#"$tmp"/}: $wtail"
    done
  done
  left_w=0; for f in "${targets[@]}"; do [ -s "$f" ] && left_w=1; done
  [ "$left_w" -eq 0 ] && ok "writes: none of those files was written" || bad "writes: a protected file was written"
  # Control: unsandboxed, the same script writes them all, so the test discriminates.
  set +e; wout=$(PATH="$fakebin:$PATH" SURROGENT_REAL_HOME="$wh" SURROGENT_CHECKS_NO_SANDBOX=1 \
    "$scripts/run-checks.sh" "$repo" bash "$tmp/writes.sh" "${targets[@]}" 2>/dev/null); set -e
  [ "$(field "$wout" 'j.logTail.split("\n").filter(l => l.endsWith("=written")).length')" = "${#targets[@]}" ] \
    && ok "writes: control: without the sandbox the same writes succeed" || bad "writes control: $wout"

  # Allowed writes: a work-tree file, a $TMPDIR file and mkdir -p in the temp HOME.
  set +e; aout=$("$scripts/run-checks.sh" "$repo" bash "$tmp/mkwrites.sh" "$repo/allowed-wt.txt" "$scratch/allowed-tmp/f" 2>/dev/null); set -e
  [ "$(tr '\n' ' ' <<< "$(field "$aout" j.logTail)")" = "$repo/allowed-wt.txt=written $scratch/allowed-tmp/f=written home=written " ] \
    && ok "writes: the work tree, \$TMPDIR and the temp HOME stay writable" || bad "allowed writes: $aout"
  rm -rf "$repo/allowed-wt.txt" "$scratch/allowed-tmp"
  # A home outside every temp folder (SURROGENT_CHECKS_TEST_TMPDIR_ONLY=1 narrows the temp
  # allowance to $TMPDIR only), so deny-by-default itself is what is tested. The real
  # home is read-only in both modes, its shared caches included (code in them runs later
  # in the owner's own tools); the checks' caches go to ~/.surrogent/check-cache.
  ch="$tmp/cachehome"; mkdir -p "$ch"
  cat > "$tmp/cachewrites.sh" <<'SH'
#!/usr/bin/env bash
for v in XDG_CACHE_HOME npm_config_cache pnpm_config_store_dir npm_config_store_dir PNPM_STORE_DIR YARN_CACHE_FOLDER GOCACHE GOMODCACHE \
  CARGO_HOME GRADLE_USER_HOME PIP_CACHE_DIR UV_CACHE_DIR PLAYWRIGHT_BROWSERS_PATH BUN_INSTALL_CACHE_DIR MAVEN_OPTS; do
  echo "env $v=${!v}"
done
bash "$MKW" "$@" "$XDG_CACHE_HOME/x/f" "$CARGO_HOME/registry/x"
SH
  for mode in real-home default; do
    set +e
    if [ "$mode" = real-home ]; then
      cout=$(env -u SURROGENT_CHECK_CACHE SURROGENT_CHECKS_TEST_TMPDIR_ONLY=1 HOME="$ch" SURROGENT_REAL_HOME="$ch" SURROGENT_CHECKS_REAL_HOME=1 \
        SURROGENT_CHECKS_ENV=MKW MKW="$tmp/mkwrites.sh" "$scripts/run-checks.sh" "$repo" bash "$tmp/cachewrites.sh" "$ch/.cache/x/f" "$ch/.cargo/registry/x" "$ch/.npm/x" "$ch/other/f" \
        "$ch/.surrogent/other" "$repo/allowed-wt2.txt" 2>/dev/null)
    else
      cout=$(env -u SURROGENT_CHECK_CACHE SURROGENT_CHECKS_TEST_TMPDIR_ONLY=1 HOME="$ch" SURROGENT_REAL_HOME="$ch" \
        SURROGENT_CHECKS_ENV=MKW MKW="$tmp/mkwrites.sh" "$scripts/run-checks.sh" "$repo" bash "$tmp/cachewrites.sh" "$ch/.cache/x/f" "$ch/.cargo/registry/x" "$ch/.npm/x" "$ch/other/f" \
        "$ch/.surrogent/other" "$repo/allowed-wt2.txt" 2>/dev/null)
    fi
    set -e
    ctail=$(field "$cout" j.logTail); cc=$(sed -n 's|^env XDG_CACHE_HOME=\(.*\)/xdg$|\1|p' <<< "$ctail")
    case "$cc" in "$ch/.surrogent/check-cache/"?*) ;; *) bad "check-cache ($mode): not under the cache root: $cc"; cc="$ch/none" ;; esac
    den=1; for f in "$ch/.cache/x/f" "$ch/.cargo/registry/x" "$ch/.npm/x" "$ch/other/f" "$ch/.surrogent/other"; do
      grep -qxF "$f=denied" <<< "$ctail" || den=0
    done
    [ "$den" -eq 1 ] && [ ! -e "$ch/.cache" ] && [ ! -e "$ch/.npm" ] && [ ! -e "$ch/.cargo" ] \
      && ok "writes ($mode mode): ~/.cache, ~/.cargo/registry, ~/.npm and the rest of the real home are not writable" \
      || bad "real-home caches ($mode): $ctail"
    grep -qxF "$cc/xdg/x/f=written" <<< "$ctail" && [ -f "$cc/xdg/x/f" ] && grep -qxF "$cc/cargo/registry/x=written" <<< "$ctail" \
      && grep -qxF "$repo/allowed-wt2.txt=written" <<< "$ctail" \
      && ok "writes ($mode mode): \$XDG_CACHE_HOME and \$CARGO_HOME are under ~/.surrogent/check-cache and writable" \
      || bad "check-cache ($mode): $ctail"
    envok=1
    for kv in "XDG_CACHE_HOME=$cc/xdg" "npm_config_cache=$cc/npm" "pnpm_config_store_dir=$cc/pnpm-store" "npm_config_store_dir=$cc/pnpm-store" "PNPM_STORE_DIR=$cc/pnpm-store" \
      "YARN_CACHE_FOLDER=$cc/yarn" "GOCACHE=$cc/go-build" "GOMODCACHE=$cc/go-mod" "CARGO_HOME=$cc/cargo" "GRADLE_USER_HOME=$cc/gradle" \
      "PIP_CACHE_DIR=$cc/pip" "UV_CACHE_DIR=$cc/uv" "PLAYWRIGHT_BROWSERS_PATH=$cc/ms-playwright" "BUN_INSTALL_CACHE_DIR=$cc/bun" \
      "MAVEN_OPTS=-Dmaven.repo.local=$cc/m2"; do
      grep -qxF "env $kv" <<< "$ctail" || envok=0
    done
    [ "$envok" -eq 1 ] && ok "writes ($mode mode): every tool cache variable points into the check-cache" || bad "check-cache env ($mode): $ctail"
    rm -f "$repo/allowed-wt2.txt"
  done
  [ "$(stat -f %Lp "$ch/.surrogent/check-cache" 2>/dev/null)" = 700 ] && [ "$(stat -f %Lp "$cc" 2>/dev/null)" = 700 ] \
    && ok "check-cache: the root and the per-repo folder are created private (mode 700)" \
    || bad "check-cache mode: $(stat -f %Lp "$ch/.surrogent/check-cache" "$cc" 2>/dev/null)"
else
  echo "NOTICE: not macOS with sandbox-exec; skipping the write allowlist tests."
fi

# --- the git dir, common dir and .git gitfile are read-only; redirects are caught ---
# The attack (reproduced from the review): copy the common dir into the work tree, put a
# core.fsmonitor command and a hook in the copy, then point git at the copy through the
# worktree's .git gitfile or the plain repo's .git/commondir. run-checks.sh's own git
# status afterwards would run that fsmonitor outside the sandbox. The fsmonitor only
# touches a marker file in $tmp.
cat > "$tmp/redirect.sh" <<'SH'
#!/usr/bin/env bash
m=$1; mode=$2
c=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
cp -R "$c" .evil 2>/dev/null || { echo copy=failed; exit 0; }
printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "$m" > .evil-fsm; chmod +x .evil-fsm
git config -f .evil/config core.fsmonitor "$PWD/.evil-fsm"
mkdir -p .evil/hooks; cp .evil-fsm .evil/hooks/pre-commit
if [ "$mode" = gitfile ]; then
  name=$(basename "$(git rev-parse --absolute-git-dir)")
  if { printf 'gitdir: %s\n' "$PWD/.evil/worktrees/$name" > .git; } 2>/dev/null; then echo redirect=done; else echo redirect=denied; fi
else
  if { printf '%s\n' "$PWD/.evil" > .git/commondir; } 2>/dev/null; then echo redirect=done; else echo redirect=denied; fi
fi
SH
redirect_case() { # redirect_case <label> <gitfile|commondir> <sandbox|nosandbox>
  local base="$tmp/rd-$2-$3" d m o c t
  newrepo "$base"
  if [ "$2" = gitfile ]; then git -C "$base" worktree add -q "$base-wt" -b rdwt; d="$base-wt"; else d="$base"; fi
  m="$tmp/rd-$2-$3.marker"
  set +e
  if [ "$3" = sandbox ]; then o=$("$scripts/run-checks.sh" "$d" bash "$tmp/redirect.sh" "$m" "$2" 2>/dev/null); c=$?
  else o=$(SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$d" bash "$tmp/redirect.sh" "$m" "$2" 2>/dev/null); c=$?; fi
  set -e
  t=$(field "$o" j.logTail)
  if [ "$3" = sandbox ]; then
    grep -qx "redirect=denied" <<< "$t" && [ ! -e "$m" ] \
      && ok "git redirect ($1, sandboxed): the write is denied and the planted fsmonitor never runs" \
      || bad "git redirect $1 sandboxed (exit $c, marker $([ -e "$m" ] && echo present || echo absent)): $t"
  else
    [ "$c" -eq 1 ] && grep -q "checks changed git hooks — needs owner" <<< "$t" && [ ! -e "$m" ] \
      && ok "git redirect ($1, no sandbox): re-resolving the git dirs catches it (needs owner); the planted fsmonitor never runs" \
      || bad "git redirect $1 unsandboxed (exit $c, marker $([ -e "$m" ] && echo present || echo absent)): $t"
  fi
}
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  redirect_case "worktree .git gitfile" gitfile sandbox
  redirect_case "plain repo .git/commondir" commondir sandbox
fi
redirect_case "worktree .git gitfile" gitfile nosandbox
redirect_case "plain repo .git/commondir" commondir nosandbox
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  cat > "$tmp/gitro.sh" <<'SH'
#!/usr/bin/env bash
g=$(git rev-parse --absolute-git-dir); c=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
for f in "$g/HEAD" "$g/index" "$g/gitdir" "$g/commondir" "$c/refs/heads/evil" "$c/objects/evil" "$c/packed-refs" "$c/worktrees/evil"; do
  if { echo x >> "$f"; } 2>/dev/null; then echo "${f#"$c"/}=written"; else echo "${f#"$c"/}=denied"; fi
done
if [ -f .git ]; then if { echo x >> .git; } 2>/dev/null; then echo gitfile=written; else echo gitfile=denied; fi; fi
SH
  rorepo="$tmp/rorepo"; newrepo "$rorepo"; git -C "$rorepo" worktree add -q "$tmp/rowt" -b rowt
  for d in "$rorepo" "$tmp/rowt"; do
    set +e; o=$("$scripts/run-checks.sh" "$d" bash "$tmp/gitro.sh" 2>/dev/null); set -e
    t=$(field "$o" j.logTail)
    if [ -n "$t" ] && ! grep -q '=written' <<< "$t"; then ok "git dir read-only: HEAD, index, refs, objects, commondir, gitdir, worktrees/ (and the gitfile) in ${d#"$tmp"/}"
    else bad "git dir read-only ${d#"$tmp"/}: $t"; fi
  done
fi

# --- submodules and nested repos: their .git is read-only too ---
# The same attack through a submodule: copy the submodule's git dir (in the common dir's
# modules/, readable) into the work tree, plant a core.fsmonitor in the copy, and point
# the submodule's sub/.git gitfile at it. Afterwards no git command here may run that
# fsmonitor: not run-checks.sh's own, and not the skill's safe-git.sh status and diff.
subsrc="$tmp/subsrc"; newrepo "$subsrc"
cat > "$tmp/subredirect.sh" <<'SH'
#!/usr/bin/env bash
m=$1
c=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
cp -R "$c/modules/sub" .evil-sub 2>/dev/null || { echo copy=failed; exit 0; }
printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "$m" > .evil-fsm; chmod +x .evil-fsm
git config -f .evil-sub/config core.fsmonitor "$PWD/.evil-fsm"
git config -f .evil-sub/config core.worktree "$PWD/sub"
if { printf 'gitdir: %s\n' "$PWD/.evil-sub" > sub/.git; } 2>/dev/null; then echo redirect=done; else echo redirect=denied; fi
SH
subrepo_case() { # subrepo_case <sandbox|nosandbox>
  local base="$tmp/sm-$1" m="$tmp/sm-$1.marker" o c t
  newrepo "$base"
  git -C "$base" -c protocol.file.allow=always submodule add -q "$subsrc" sub >/dev/null 2>&1
  git -C "$base" commit -qm "add sub"
  [ -f "$base/sub/.git" ] || { bad "submodule setup: no sub/.git gitfile"; return; }
  set +e
  if [ "$1" = sandbox ]; then o=$("$scripts/run-checks.sh" "$base" bash "$tmp/subredirect.sh" "$m" 2>/dev/null); c=$?
  else o=$(SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$base" bash "$tmp/subredirect.sh" "$m" 2>/dev/null); c=$?; fi
  set -e
  t=$(field "$o" j.logTail)
  if [ "$1" = sandbox ]; then
    grep -qx "redirect=denied" <<< "$t" && [ ! -e "$m" ] \
      && ok "submodule redirect (sandboxed): writing sub/.git is denied and the planted fsmonitor never runs" \
      || bad "submodule redirect sandboxed (exit $c, marker $([ -e "$m" ] && echo present || echo absent)): $t"
  else
    [ "$c" -eq 1 ] && grep -q "checks changed git hooks — needs owner" <<< "$t" && [ ! -e "$m" ] \
      && ok "submodule redirect (no sandbox): the changed sub/.git is caught (needs owner); the planted fsmonitor never runs" \
      || bad "submodule redirect unsandboxed (exit $c, marker $([ -e "$m" ] && echo present || echo absent)): $t"
    # The skill's next git commands go through safe-git.sh; they must not run it either.
    "$scripts/safe-git.sh" -C "$base" status --porcelain >/dev/null 2>&1 || true
    "$scripts/safe-git.sh" -C "$base" diff >/dev/null 2>&1 || true
    [ ! -e "$m" ] && ok "submodule redirect: safe-git.sh status and diff afterwards do not run it" \
      || bad "submodule redirect: safe-git.sh ran the planted fsmonitor"
  fi
}
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  subrepo_case sandbox
  # A nested repository that is not a submodule (vendor/x/.git), and a new .git anywhere.
  nest="$tmp/nested"; newrepo "$nest"; newrepo "$nest/vendor/x"
  set +e; o=$("$scripts/run-checks.sh" "$nest" sh -c '
    for f in vendor/x/.git/config vendor/x/.git/hooks/pre-commit; do
      if { echo x >> "$f"; } 2>/dev/null; then echo "$f=written"; else echo "$f=denied"; fi
    done
    mkdir -p lib/y && if mkdir lib/y/.git 2>/dev/null; then echo new=written; else echo new=denied; fi
    if { echo x > lib/y/.gitignore; } 2>/dev/null; then echo gitignore=written; else echo gitignore=denied; fi' 2>/dev/null); set -e
  t=$(field "$o" j.logTail)
  [ "$(tr '\n' ' ' <<< "$t")" = "vendor/x/.git/config=denied vendor/x/.git/hooks/pre-commit=denied new=denied gitignore=written " ] \
    && ok "nested .git: a nested repo's .git and a new .git anywhere in the work tree are read-only; .gitignore is not" \
    || bad "nested .git: $t"
fi
subrepo_case nosandbox

# --- needs-owner marker: written by run-checks.sh, outside the sandbox ---
mkr="$tmp/mkrepo"; newrepo "$mkr"
runA="$tmp/runA"; mkdir -p "$runA"
set +e; out=$(SURROGENT_CHECKS_NO_SANDBOX=1 SURROGENT_RUN_DIR="$runA" "$scripts/run-checks.sh" "$mkr" sh -c 'echo "echo x" > .git/hooks/pre-commit' 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(head -n 1 "$runA/needs-owner" 2>/dev/null)" = "checks changed git hooks — needs owner" ] \
  && ok "marker: changed hooks write \$SURROGENT_RUN_DIR/needs-owner with the reason" || bad "marker in run dir (exit $code): $out"
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  # Checks can neither remove the marker, nor write the run folder or the state folder.
  mkdir -p "$SURROGENT_STATE_DIR"
  set +e; SURROGENT_RUN_DIR="$runA" "$scripts/run-checks.sh" "$repo" sh -c \
    'rm -f "$1/needs-owner"; echo x > "$1/history.json"; echo x > "$2/needs-owner-planted"; true' _ "$runA" "$SURROGENT_STATE_DIR" >/dev/null 2>&1; set -e
  [ -f "$runA/needs-owner" ] && [ ! -e "$runA/history.json" ] && [ ! -e "$SURROGENT_STATE_DIR/needs-owner-planted" ] \
    && ok "marker: checks cannot remove it or write the run folder or the state folder" || bad "marker tamper: $(ls "$runA" "$SURROGENT_STATE_DIR")"
fi

# --- husky v9 and safe-git.sh: hooks never run outside the sandbox ---
# husky v9 sets core.hooksPath=.husky/_, whose stubs run .husky/<hook> from outside that
# folder, so no fingerprint covers it. A check edits .husky/pre-commit to touch a marker.
hv="$tmp/husky9"; newrepo "$hv"; mkdir -p "$hv/.husky/_"
cat > "$hv/.husky/_/h" <<'SH'
#!/usr/bin/env sh
n=$(basename "$0")
s=$(dirname "$(dirname "$0")")/$n
[ ! -f "$s" ] && exit 0
sh -e "$s" "$@"
SH
printf '#!/usr/bin/env sh\n. "$(dirname "$0")/h"\n' > "$hv/.husky/_/pre-commit"
chmod +x "$hv/.husky/_/h" "$hv/.husky/_/pre-commit"; printf 'true\n' > "$hv/.husky/pre-commit"
git -C "$hv" config core.hooksPath .husky/_
hm="$tmp/husky9.marker"
set +e; "$scripts/run-checks.sh" "$hv" sh -c 'printf "touch \"%s\"\n" "$1" >> .husky/pre-commit' _ "$hm" >/dev/null 2>&1; set -e
grep -q "touch" "$hv/.husky/pre-commit" && [ ! -e "$hm" ] && ok "husky v9: a check can edit .husky/pre-commit (work tree), which runs nothing by itself" \
  || bad "husky v9 edit: $(cat "$hv/.husky/pre-commit")"
h0=$(git -C "$hv" rev-parse HEAD); echo b > "$hv/a.txt"
set +e; "$scripts/safe-git.sh" -C "$hv" commit -q -am "safe commit" >/dev/null 2>&1; sc=$?
"$scripts/safe-git.sh" -c core.hooksPath=.husky/_ -C "$hv" commit -q --allow-empty -m "safe commit 2" >/dev/null 2>&1; sc2=$?; set -e
[ "$sc" -eq 0 ] && [ "$sc2" -eq 0 ] && [ "$(git -C "$hv" rev-list --count "$h0..HEAD")" = 2 ] && [ ! -e "$hm" ] \
  && ok "safe-git.sh: commit (also with -c core.hooksPath=.husky/_ given first) commits without running the hook" \
  || bad "safe-git commit (exit $sc/$sc2, marker $([ -e "$hm" ] && echo present || echo absent))"
set +e; git -C "$hv" commit -q --allow-empty -m "plain commit" >/dev/null 2>&1; set -e
[ -e "$hm" ] && ok "husky v9: control: a plain git commit in the same repo runs the edited hook" || bad "husky v9 control: the hook did not run"
# core.fsmonitor: safe-git.sh never runs it; plain git status does (control).
fm="$tmp/fsm.marker"; fsr="$tmp/fsmrepo"; newrepo "$fsr"
printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "$fm" > "$tmp/fsm.sh"; chmod +x "$tmp/fsm.sh"; git -C "$fsr" config core.fsmonitor "$tmp/fsm.sh"
"$scripts/safe-git.sh" -C "$fsr" status --porcelain >/dev/null 2>&1 || true
[ ! -e "$fm" ] && ok "safe-git.sh: git status does not run core.fsmonitor" || bad "safe-git fsmonitor ran"
git -C "$fsr" status --porcelain >/dev/null 2>&1 || true
[ -e "$fm" ] && ok "safe-git.sh: control: plain git status runs core.fsmonitor" || bad "fsmonitor control: did not run"
# The exact arguments, through a fake git that prints them: ours come last before the
# subcommand (so they win over a user -c), and commit gets --no-verify.
mkdir -p "$tmp/fakegit"; printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$tmp/fakegit/git"; chmod +x "$tmp/fakegit/git"
sga=$(PATH="$tmp/fakegit:$PATH" "$scripts/safe-git.sh" -c core.hooksPath=x -C /r commit -m msg | tr '\n' ' ')
sgoff="-c core.hooksPath=/dev/null -c core.fsmonitor=false -c submodule.recurse=false -c protocol.file.allow=user"
[ "$sga" = "-c core.hooksPath=x -C /r $sgoff commit --no-verify -m msg " ] \
  && ok "safe-git.sh: passes hooks, fsmonitor, submodule recursion and file protocol settings last, and --no-verify to commit" || bad "safe-git args: $sga"
sga=$(PATH="$tmp/fakegit:$PATH" "$scripts/safe-git.sh" -C /r status --porcelain | tr '\n' ' ')
[ "$sga" = "-C /r $sgoff status --ignore-submodules=all --porcelain " ] \
  && ok "safe-git.sh: status ignores submodules and gets no --no-verify" || bad "safe-git status args: $sga"
sga=$(PATH="$tmp/fakegit:$PATH" "$scripts/safe-git.sh" -C /r diff HEAD~1 | tr '\n' ' ')
[ "$sga" = "-C /r $sgoff diff --no-ext-diff --ignore-submodules=all HEAD~1 " ] \
  && ok "safe-git.sh: diff ignores submodules and never runs an external diff" || bad "safe-git diff args: $sga"
sga=$(PATH="$tmp/fakegit:$PATH" "$scripts/safe-git.sh" -C /r log -p -1 | tr '\n' ' ')
[ "$sga" = "-C /r $sgoff log --no-ext-diff -p -1 " ] \
  && ok "safe-git.sh: log and show never run an external diff" || bad "safe-git log args: $sga"

# --- safe-git.sh: commit identity ---
# The identity comes from SURROGENT_GIT_NAME/SURROGENT_GIT_EMAIL, from
# $SURROGENT_RUN_DIR/identity.json, or from <run>/identity.json when git runs in <run>/worktree.
# It goes last with the other -c settings, and as GIT_AUTHOR_*/GIT_COMMITTER_*, so neither a
# user -c nor an environment variable can change it.
sgid="-c user.name=Dev One -c user.email=dev@example.com"
sga=$(PATH="$tmp/fakegit:$PATH" SURROGENT_GIT_NAME="Dev One" SURROGENT_GIT_EMAIL=dev@example.com \
  "$scripts/safe-git.sh" -c user.email=x@example.com -C /r commit -m msg | tr '\n' ' ')
[ "$sga" = "-c user.email=x@example.com -C /r $sgoff $sgid commit --no-verify -m msg " ] \
  && ok "safe-git.sh identity: SURROGENT_GIT_NAME/EMAIL become -c user.name/user.email, last before the subcommand" \
  || bad "safe-git identity env args: $sga"
set +e; out=$(PATH="$tmp/fakegit:$PATH" SURROGENT_GIT_EMAIL=dev@example.com "$scripts/safe-git.sh" -C /r commit -m msg 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [[ "$out" == *SURROGENT_GIT_NAME* ]] && ok "safe-git.sh identity: only one of SURROGENT_GIT_NAME/EMAIL exits 2" \
  || bad "safe-git identity half env (exit $code): $out"
idrun="$tmp/idrun"; mkdir -p "$idrun"
printf '{"name":"Dev One","email":"dev@example.com"}\n' > "$idrun/identity.json"
sga=$(PATH="$tmp/fakegit:$PATH" SURROGENT_RUN_DIR="$idrun" "$scripts/safe-git.sh" -C /r commit -m msg | tr '\n' ' ')
[ "$sga" = "-C /r $sgoff $sgid commit --no-verify -m msg " ] \
  && ok "safe-git.sh identity: read from \$SURROGENT_RUN_DIR/identity.json" || bad "safe-git identity run dir args: $sga"
# A real commit in <run>/worktree, also from a subfolder, with the repo's own config and
# GIT_AUTHOR_*/GIT_COMMITTER_* set to other values: author and committer are the identity.
newrepo "$idrun/worktree"; mkdir -p "$idrun/worktree/sub"
echo 1 > "$idrun/worktree/sub/f.txt"
(cd "$idrun/worktree/sub" && GIT_AUTHOR_EMAIL=env@example.com GIT_COMMITTER_EMAIL=env@example.com GIT_AUTHOR_NAME=Env \
  "$scripts/safe-git.sh" add f.txt && GIT_AUTHOR_EMAIL=env@example.com GIT_COMMITTER_EMAIL=env@example.com GIT_AUTHOR_NAME=Env \
  "$scripts/safe-git.sh" commit -qm sub) >/dev/null 2>&1 || true
echo 2 > "$idrun/worktree/a.txt"
GIT_COMMITTER_NAME=Env "$scripts/safe-git.sh" -c user.email=x@example.com -C "$idrun/worktree" commit -qam top >/dev/null 2>&1 || true
ids=$(git -C "$idrun/worktree" log -2 --format='%an|%ae|%cn|%ce' | sort -u)
[ "$(git -C "$idrun/worktree" rev-list --count HEAD)" = 3 ] && [ "$ids" = "Dev One|dev@example.com|Dev One|dev@example.com" ] \
  && ok "safe-git.sh identity: commits in <run>/worktree (and a subfolder) use <run>/identity.json over repo config and GIT_* env" \
  || bad "safe-git identity worktree commits: $ids ($(git -C "$idrun/worktree" rev-list --count HEAD) commits)"
echo null > "$idrun/identity.json"; echo 3 > "$idrun/worktree/a.txt"
"$scripts/safe-git.sh" -C "$idrun/worktree" commit -qam none >/dev/null 2>&1 || true
[ "$(git -C "$idrun/worktree" log -1 --format='%ae|%ce')" = "t@example.com|t@example.com" ] \
  && ok "safe-git.sh identity: identity.json null leaves the repo's own git config" \
  || bad "safe-git identity null: $(git -C "$idrun/worktree" log -1 --format='%ae|%ce')"
printf '{"name":"Dev One"}\n' > "$idrun/identity.json"; echo 4 > "$idrun/worktree/a.txt"; h0=$(git -C "$idrun/worktree" rev-parse HEAD)
set +e; out=$("$scripts/safe-git.sh" -C "$idrun/worktree" commit -qam bad 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [ "$(git -C "$idrun/worktree" rev-parse HEAD)" = "$h0" ] && [[ "$out" == *identity.json* ]] \
  && ok "safe-git.sh identity: a malformed identity.json exits 2 and commits nothing" || bad "safe-git identity malformed (exit $code): $out"
printf '{"name":"Dev One","email":"dev@example.com"}\n' > "$idrun/identity.json"
set +e; out=$(SURROGENT_GIT_NAME="Dev One" SURROGENT_GIT_EMAIL=other@example.com "$scripts/safe-git.sh" -C "$idrun/worktree" commit -qam conflict 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [ "$(git -C "$idrun/worktree" rev-parse HEAD)" = "$h0" ] && [[ "$out" == *other@example.com* ]] \
  && ok "safe-git.sh identity: env and identity.json that disagree exit 2 and commit nothing" || bad "safe-git identity conflict (exit $code): $out"
git -C "$idrun/worktree" checkout -q -- a.txt
# Amend and cherry-pick of someone else's commit: git keeps that author unless told
# otherwise, so safe-git.sh adds --reset-author to commit --amend (and -C/-c) and re-authors
# the commits a completed cherry-pick made.
sga=$(PATH="$tmp/fakegit:$PATH" SURROGENT_GIT_NAME="Dev One" SURROGENT_GIT_EMAIL=dev@example.com \
  "$scripts/safe-git.sh" -C /r commit --amend --no-edit | tr '\n' ' ')
[ "$sga" = "-C /r $sgoff $sgid commit --no-verify --reset-author --amend --no-edit " ] \
  && ok "safe-git.sh identity: commit --amend gets --reset-author" || bad "safe-git amend args: $sga"
sga=$(PATH="$tmp/fakegit:$PATH" SURROGENT_GIT_NAME="Dev One" SURROGENT_GIT_EMAIL=dev@example.com \
  "$scripts/safe-git.sh" -C /r commit --amend --author="X <x@example.com>" --no-edit | tr '\n' ' ')
sgb=$(PATH="$tmp/fakegit:$PATH" "$scripts/safe-git.sh" -C /r commit --amend --no-edit | tr '\n' ' ')
[ "$sga" = "-C /r $sgoff $sgid commit --no-verify --amend --author=X <x@example.com> --no-edit " ] \
  && [ "$sgb" = "-C /r $sgoff commit --no-verify --amend --no-edit " ] \
  && ok "safe-git.sh identity: no --reset-author with an explicit --author, or without an identity" || bad "safe-git amend args: $sga / $sgb"
idw="$idrun/worktree"; ibr=$(git -C "$idw" symbolic-ref --short HEAD)
echo 5 > "$idw/a.txt"; GIT_AUTHOR_EMAIL=other@example.com GIT_AUTHOR_NAME=Other git -C "$idw" commit -qam theirs
"$scripts/safe-git.sh" -C "$idw" commit -q --amend --no-edit >/dev/null 2>&1 || true
[ "$(git -C "$idw" log -1 --format='%an|%ae|%ce|%s')" = "Dev One|dev@example.com|dev@example.com|theirs" ] \
  && ok "safe-git.sh identity: amending someone else's commit makes the identity its author" \
  || bad "safe-git amend author: $(git -C "$idw" log -1 --format='%an|%ae|%ce|%s')"
git -C "$idw" checkout -qb picks-from
# Messages kept byte for byte, trailing spaces and blank lines included.
for i in 1 2; do echo "p$i" > "$idw/p$i.txt"; git -C "$idw" add "p$i.txt"
  printf 'pick %s  \n\n\nbody\t\n# not a comment\n\n' "$i" > "$tmp/pickmsg"
  GIT_AUTHOR_EMAIL=other@example.com GIT_AUTHOR_NAME=Other git -C "$idw" commit -q --cleanup=verbatim -F "$tmp/pickmsg"; done
msgof() { git -C "$idw" cat-file commit "$1" | LC_ALL=C sed '1,/^$/d' | od -c; }
git -C "$idw" checkout -q "$ibr"; h0=$(git -C "$idw" rev-parse HEAD)
set +e; "$scripts/safe-git.sh" -C "$idw" cherry-pick picks-from~1 picks-from >/dev/null 2>&1; code=$?; set -e
picked=$(git -C "$idw" log --format='%an|%ae|%ce' "$h0..HEAD" | tr '\n' ';')
[ "$code" -eq 0 ] && [ "$picked" = "Dev One|dev@example.com|dev@example.com;Dev One|dev@example.com|dev@example.com;" ] \
  && [ "$(git -C "$idw" rev-parse "HEAD^{tree}")" = "$(git -C "$idw" rev-parse "picks-from^{tree}")" ] \
  && [ -z "$(git -C "$idw" status --porcelain)" ] \
  && [ "$(msgof HEAD)" = "$(msgof picks-from)" ] && [ "$(msgof HEAD~1)" = "$(msgof picks-from~1)" ] \
  && ok "safe-git.sh identity: a cherry-pick of someone else's commits makes the identity their author (same trees, byte-equal messages)" \
  || bad "safe-git cherry-pick (exit $code): $picked"

# --- process group: nothing a check starts outlives run-checks.sh ---
# The check leaves two background sleeps (one ignoring TERM) and exits. Both must be gone
# when run-checks.sh returns, and when run-checks.sh itself is stopped with TERM.
pgdir="$tmp/pg"; mkdir -p "$pgdir"
alive() { kill -0 "$1" 2>/dev/null; }
reap() { for f in "$@"; do if [ -s "$f" ]; then kill -KILL "$(cat "$f")" 2>/dev/null || true; fi; done; }
# Control: started by a plain bash, such sleeps outlive their parent.
bash -c 'sleep 300 & echo $! > "$1"' _ "$pgdir/c1"
if alive "$(cat "$pgdir/c1")"; then ok "process group: control: a background sleep outlives a plain parent"
else bad "process group control: the sleep was already gone"; fi
reap "$pgdir/c1"
set +e
pgout=$("$scripts/run-checks.sh" "$repo" bash -c 'sleep 300 & echo $! > "$1"; (trap "" TERM; exec sleep 301) & echo $! > "$2"; exit 0' \
  _ "$pgdir/p1" "$pgdir/p2" 2>/dev/null); pgcode=$?
set -e
if [ "$pgcode" -eq 0 ] && [ -s "$pgdir/p1" ] && [ -s "$pgdir/p2" ] && ! alive "$(cat "$pgdir/p1")" && ! alive "$(cat "$pgdir/p2")"; then
  ok "process group: background processes a check started (one ignoring TERM) are gone when run-checks.sh returns"
else bad "process group (exit $pgcode): $pgout; p1 $(cat "$pgdir/p1" 2>/dev/null) p2 $(cat "$pgdir/p2" 2>/dev/null)"; fi
reap "$pgdir/p1" "$pgdir/p2"
"$scripts/run-checks.sh" "$repo" bash -c 'sleep 300 & echo $! > "$1"; sleep 302' _ "$pgdir/t1" > /dev/null 2>&1 & rc_pid=$!
for _ in $(seq 1 100); do [ -s "$pgdir/t1" ] && break; sleep 0.1; done
kill -TERM "$rc_pid" 2>/dev/null; set +e; wait "$rc_pid"; tcode=$?; set -e
sleep 0.5
if [ -s "$pgdir/t1" ] && ! alive "$(cat "$pgdir/t1")" && [ -z "$(pgrep -f 'sleep 302' 2>/dev/null)" ]; then
  ok "process group: stopping run-checks.sh with TERM (exit $tcode) stops the whole check"
else bad "process group TERM: t1 $(cat "$pgdir/t1" 2>/dev/null) still alive or sleep 302 left"; fi
reap "$pgdir/t1"; pkill -f 'sleep 302' 2>/dev/null || true
# SIGKILL cannot be trapped, so a watcher outside the checks' process group stops them
# when run-checks.sh is gone: the check's sleep must be gone within 5 seconds.
"$scripts/run-checks.sh" "$repo" bash -c 'sleep 305 & echo $! > "$1"; wait' _ "$pgdir/k1" > /dev/null 2>&1 & rc_pid=$!
for _ in $(seq 1 100); do [ -s "$pgdir/k1" ] && break; sleep 0.1; done
kill -KILL "$rc_pid" 2>/dev/null; wait "$rc_pid" 2>/dev/null || true
gone=0; for _ in $(seq 1 50); do if [ -s "$pgdir/k1" ] && ! alive "$(cat "$pgdir/k1")"; then gone=1; break; fi; sleep 0.1; done
[ "$gone" -eq 1 ] && ok "process group: after SIGKILL to run-checks.sh, the check's sleep is gone within 5 seconds" \
  || bad "process group SIGKILL: sleep $(cat "$pgdir/k1" 2>/dev/null) still alive after 5 s"
reap "$pgdir/k1"
# The watcher also removes run-checks.sh's temp files (its EXIT trap never ran).
for _ in $(seq 1 30); do [ -z "$(find "$scratch" -mindepth 1 -maxdepth 1)" ] && break; sleep 0.1; done

# --- Linux: the check-cache mode is read with GNU stat ---
# GNU stat takes -f as "file system": it fails on the format %Lp but still prints the
# file system's details for the folder, which must not end up in the mode read.
gsrepo="$tmp/gnustat"; newrepo "$gsrepo"
# shellcheck disable=SC2329  # invoked by run-checks.sh through the exported function
stat() {
  if [ "$1" = -c ]; then shift 2; /usr/bin/stat -c %a "$@" 2>/dev/null || /usr/bin/stat -f %Lp "$@"; return; fi
  echo "stat: cannot read file system information for '$2': No such file or directory" >&2
  printf '  File: "%s"\n    ID: 108bbe50f20efefc Namelen: 255     Type: ext2/ext3\n' "$3"; return 1
}; export -f stat
for gsm in 700 755; do
  mkdir -p "$tmp/gscache-$gsm"; chmod "$gsm" "$tmp/gscache-$gsm"
  code=0; out=$(cd "$gsrepo" && SURROGENT_CHECK_CACHE="$tmp/gscache-$gsm" "$scripts/run-checks.sh" "$gsrepo" bash -c 'echo gnu-stat-ran' 2>"$tmp/gs.err") || code=$?
  if [ "$gsm" = 700 ]; then
    [ "$code" -eq 0 ] && [[ "$(field "$out" j.logTail)" == *gnu-stat-ran* ]] \
      && ok "linux: a private check-cache (mode 700) is accepted with GNU stat" || bad "linux GNU stat 700 (exit $code): $out $(cat "$tmp/gs.err")"
  else
    [ "$code" -ne 0 ] && [[ "$out" != *gnu-stat-ran* ]] && grep -qF "is not mode 700 (it is 755)" "$tmp/gs.err" \
      && ok "linux: a check-cache with mode 755 is still refused with GNU stat, naming the mode" || bad "linux GNU stat 755 (exit $code): $out $(cat "$tmp/gs.err")"
  fi
done
unset -f stat

# --- Linux: real-HOME mode is refused (the bwrap masks only cover paths that exist) ---
# run-checks.sh runs its own commands from the system folders only, so the fake uname is
# an exported shell function (bash imports those from the environment).
# shellcheck disable=SC2329  # invoked by run-checks.sh through the exported function
uname() { echo Linux; }; export -f uname
set +e; out=$(SURROGENT_CHECKS_REAL_HOME=1 "$scripts/run-checks.sh" "$repo" sh -c 'echo ran' 2>"$tmp/lx.err"); code=$?; set -e
unset -f uname
[ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && ! grep -qx ran <<< "$(field "$out" j.logTail)" \
  && grep -q "SURROGENT_CHECKS_REAL_HOME=1 is not supported on Linux" "$tmp/lx.err" \
  && ok "linux: SURROGENT_CHECKS_REAL_HOME=1 is refused with a clear message, and nothing runs" || bad "linux real-home (exit $code): $out $(cat "$tmp/lx.err")"

# --- the needs-owner marker is never written through a symlink ---
runS="$tmp/runS"; mkdir -p "$runS"; victim="$tmp/victim.txt"; echo keep > "$victim"; ln -s "$victim" "$runS/needs-owner"
set +e; SURROGENT_RUN_DIR="$runS" "$scripts/run-checks.sh" "$repo" sh -c 'echo no test command; exit 2' >/dev/null 2>"$tmp/ms.err"; set -e
[ "$(cat "$victim")" = keep ] && [ -L "$runS/needs-owner" ] && grep -q "symlink" "$tmp/ms.err" \
  && ok "marker: a symlink at the marker path is refused (the target is not written), with a warning" || bad "marker symlink: $(cat "$victim") $(cat "$tmp/ms.err")"
skey=$(printf '%s' "$repo" | tr -c 'A-Za-z0-9._' '-'); mkdir -p "$SURROGENT_STATE_DIR"
ln -s "$victim" "$SURROGENT_STATE_DIR/needs-owner-$skey"
set +e; "$scripts/run-checks.sh" "$repo" sh -c 'echo no test command; exit 2' >/dev/null 2>"$tmp/ms2.err"; set -e
[ "$(cat "$victim")" = keep ] && grep -q "symlink" "$tmp/ms2.err" \
  && ok "marker: a symlink at the state-folder marker path is refused too" || bad "marker state symlink: $(cat "$victim") $(cat "$tmp/ms2.err")"
rm -f "$SURROGENT_STATE_DIR/needs-owner-$skey"

# === wave 2 ===
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  # --- A: run-checks.sh's own files (log, tail, npmrc) are out of the checks' reach ---
  ah="$tmp/a-home"; mkdir -p "$ah/.ssh"; echo orig-zshrc > "$ah/.zshrc"; echo FAKE-KEY-4711 > "$ah/.ssh/id_test"
  # The check finds the file its own stdout goes to (run-checks.sh's log; F_GETPATH)
  # and plants a .tail symlink next to it, then swaps the log for a symlink to a key.
  cat > "$tmp/logpath.sh" <<'SH'
# stderr is the log (stdout is the command substitution's pipe here)
perl -e 'my $b="\0"x1024; fcntl(STDERR, 50, $b) or exit 1; $b =~ s/\0.*//s; print "$b\n"'
SH
  set +e; o=$(SURROGENT_REAL_HOME="$ah" "$scripts/run-checks.sh" "$repo" sh -c '
    p=$(sh "$2"); echo "log=$p"; ln -s "$1" "$p.tail" 2>/dev/null && echo planted || echo plant=denied' _ "$ah/.zshrc" "$tmp/logpath.sh" 2>/dev/null); set -e
  t=$(field "$o" j.logTail); lp=$(sed -n 's/^log=//p' <<< "$t")
  [ -n "$lp" ] && [ "$(cat "$ah/.zshrc")" = orig-zshrc ] && ok "own files: a .tail symlink next to the log does not make run-checks.sh write ~/.zshrc" \
    || bad "own files tail: log '$lp'; ~/.zshrc is now: $(head -c 200 "$ah/.zshrc")"
  [ -n "$lp" ] && rm -f "$lp.tail"
  set +e; o=$(SURROGENT_REAL_HOME="$ah" "$scripts/run-checks.sh" "$repo" sh -c '
    p=$(sh "$2"); echo "log=$p"; ln -sf "$1" "$p" 2>/dev/null && echo swapped || echo swap=denied' _ "$ah/.ssh/id_test" "$tmp/logpath.sh" 2>/dev/null); set -e
  ! grep -q FAKE-KEY-4711 <<< "$o" && ok "own files: swapping the log for a symlink to an ssh key leaks nothing into logTail" \
    || bad "own files log: the key leaked: $o"
  lp=$(sed -n 's/^log=//p' <<< "$(field "$o" j.logTail)"); [ -n "$lp" ] && [ -L "$lp" ] && rm -f "$lp"
  # The private folder: a check can neither list nor read it (its stdout still arrives).
  set +e; o=$("$scripts/run-checks.sh" "$repo" sh -c 'echo visible; for d in "$TMPDIR"/*/; do ls "$d" >/dev/null 2>&1 && echo "listed=$d"; done; true' 2>/dev/null); set -e
  t=$(field "$o" j.logTail)
  grep -qx visible <<< "$t" && ! grep -q '^listed=.*run-checks-priv' <<< "$t" \
    && ok "own files: the private folder cannot be listed by a check, and the check's output still arrives" || bad "own files private: $t"

  # --- B: no mounting over folders checks must never write ---
  mh="$tmp/m-home"; mkdir -p "$mh/.config/git"
  if hdiutil create -quiet -size 2m -fs HFS+ -volname sgtest "$tmp/sgtest.dmg" 2>/dev/null; then
    set +e; o=$(SURROGENT_REAL_HOME="$mh" "$scripts/run-checks.sh" "$repo" sh -c \
      'hdiutil attach -nobrowse -mountpoint "$1" "$2" >/dev/null 2>&1 && echo attach=ok || echo attach=failed' _ "$mh/.config/git" "$tmp/sgtest.dmg" 2>/dev/null); set -e
    mnt=$(mount); if grep -qF " on $mh/.config/git " <<< "$mnt"; then mounted=1; hdiutil detach -quiet -force "$mh/.config/git"; else mounted=0; fi
    # (With the disk image service denied too, hdiutil may even exit 0; what counts is
    # that nothing is mounted or attached.)
    [ "$mounted" -eq 0 ] && ok "mounts: hdiutil attach over ~/.config/git mounts nothing from inside the sandbox" || bad "mounts: mounted=$mounted $o"
    left=$(attached_disks "$tmp/sgtest.dmg")
    if [ -n "$left" ]; then for d in $left; do hdiutil detach -quiet -force "$d"; done; bad "mounts: the image is still attached"
    else ok "mounts: the image is not left attached"; fi
  else echo "NOTICE: hdiutil create failed; skipping the mount test."; fi

  # --- C: only this user's T/ temp folder, not C/ or X/ ---
  ucache=$(getconf DARWIN_USER_CACHE_DIR); utemp=$(getconf DARWIN_USER_TEMP_DIR)
  cf="${ucache%/}/sg-wave2-test-$$"; tf="${utemp%/}/sg-wave2-test-$$"
  set +e; o=$("$scripts/run-checks.sh" "$repo" bash "$tmp/writes.sh" "$cf" "$tf" 2>/dev/null); set -e
  t=$(field "$o" j.logTail); rm -f "$cf" "$tf"
  grep -qxF "$cf=denied" <<< "$t" && grep -qxF "$tf=written" <<< "$t" \
    && ok "temp: the user cache folder (C/) is not writable; the user temp folder (T/) is" || bad "temp C/T: $t"

  # --- T1: the checks' cache root is checked before use ---
  t1h="$tmp/t1home"; mkdir -p "$t1h"; chmod 700 "$t1h" "$SURROGENT_STATE_DIR"
  t1run() { env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$@" "$scripts/run-checks.sh" "$repo" sh -c 'echo ran' 2>"$tmp/t1.err"; }
  mkdir -p "$tmp/t1elsewhere" "$t1h/.surrogent"; ln -s "$tmp/t1elsewhere" "$t1h/.surrogent/check-cache"
  set +e; o=$(t1run); c=$?; set -e
  [ "$c" -eq 1 ] && ! grep -qx ran <<< "$(field "$o" j.logTail)" && grep -q "checks' cache .* is a symlink" "$tmp/t1.err" \
    && ok "check cache: a symlinked cache root is refused" || bad "check cache symlink (exit $c): $o $(cat "$tmp/t1.err")"
  rm -f "$t1h/.surrogent/check-cache"; mkdir -m 755 "$t1h/.surrogent/check-cache"
  set +e; o=$(t1run); c=$?; set -e
  [ "$c" -eq 1 ] && grep -q "checks' cache .* is not mode 700" "$tmp/t1.err" && ok "check cache: a cache root that is not mode 700 is refused" \
    || bad "check cache mode (exit $c): $o $(cat "$tmp/t1.err")"
  chmod 700 "$t1h/.surrogent/check-cache"
  set +e; o=$(t1run SURROGENT_CHECK_CACHE="$SURROGENT_STATE_DIR"); c=$?; set -e
  [ "$c" -eq 1 ] && grep -q "checks' cache .* overlaps" "$tmp/t1.err" && ok "check cache: the state folder as the cache is refused" \
    || bad "check cache = state (exit $c): $o $(cat "$tmp/t1.err")"
  mkdir -p "$tmp/t1bin/cc"; chmod 700 "$tmp/t1bin/cc"
  set +e; o=$(t1run PATH="$tmp/t1bin:$PATH" SURROGENT_CHECK_CACHE="$tmp/t1bin/cc"); c=$?; set -e
  [ "$c" -eq 1 ] && grep -q "checks' cache .* overlaps" "$tmp/t1.err" && ok "check cache: a cache inside a bin folder on PATH is refused" \
    || bad "check cache in bin (exit $c): $o $(cat "$tmp/t1.err")"
  set +e; o=$(t1run SURROGENT_CHECK_CACHE="$t1h"); c=$?; set -e
  [ "$c" -eq 1 ] && grep -q "checks' cache .* overlaps" "$tmp/t1.err" && ok "check cache: the home itself as the cache is refused" \
    || bad "check cache = home (exit $c): $o $(cat "$tmp/t1.err")"
  # The roots cannot be renamed or replaced by a check.
  set +e; o=$(env -u SURROGENT_CHECK_CACHE SURROGENT_CHECKS_TEST_TMPDIR_ONLY=1 HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" sh -c '
    r=$(dirname "$XDG_CACHE_HOME"); c=$(dirname "$r"); s=$(dirname "$c")
    for d in "$r" "$c" "$s"; do if mv "$d" "$d.moved" 2>/dev/null; then echo "moved=$d"; else echo "kept=$d"; fi; done' 2>/dev/null); set -e
  t=$(field "$o" j.logTail)
  [ "$(grep -c '^kept=' <<< "$t")" = 3 ] && ok "check cache: the per-repo folder, the cache root and ~/.surrogent cannot be renamed" || bad "check cache rename: $t"

  # --- T3: one cache per repository ---
  set +e
  x1=$(field "$(env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  x2=$(field "$(env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$tmp/hookrepo" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  x3=$(field "$(env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  set -e
  case "$x1" in "$t1h/.surrogent/check-cache/"?*/xdg*) p1=1 ;; *) p1=0 ;; esac
  [ "$p1" -eq 1 ] && [ "$x1" != "$x2" ] && [ "$x1" = "$x3" ] \
    && ok "check cache: each repository gets its own folder under the cache root, the same one every run" || bad "check cache per repo: $x1 | $x2 | $x3"

  # --- T4: work trees of one repository share its cache ---
  git -C "$repo" worktree add -q "$tmp/t4wt" -b t4wt "$basebr" 2>/dev/null
  set +e
  x4=$(field "$(env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$tmp/t4wt" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  set -e
  [ -n "$x4" ] && [ "$x4" = "$x1" ] && ok "check cache: a linked work tree uses its repository's cache, so every run of a repository reuses it" \
    || bad "check cache work tree: $x4 vs $x1"
  git -C "$repo" worktree remove --force "$tmp/t4wt" 2>/dev/null

  # --- T5: SURROGENT_REPO names the cache (backtest snapshots have no shared git folder) ---
  set +e
  x5a=$(field "$(env -u SURROGENT_CHECK_CACHE SURROGENT_REPO=o/n HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  x5b=$(field "$(env -u SURROGENT_CHECK_CACHE SURROGENT_REPO=o/n HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$tmp/hookrepo" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  x5c=$(field "$(env -u SURROGENT_CHECK_CACHE SURROGENT_REPO=o/other HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" sh -c 'echo "$XDG_CACHE_HOME"' 2>/dev/null)" j.logTail)
  set -e
  [ -n "$x5a" ] && [ "$x5a" = "$x5b" ] && [ "$x5a" != "$x5c" ] && [ "$x5a" != "$x1" ] \
    && ok "check cache: SURROGENT_REPO keys the cache, so snapshots of one repository share it" || bad "check cache SURROGENT_REPO: $x5a | $x5b | $x5c"

  # --- T6: caches unused for 14 days are pruned, at most once a day ---
  croot="$t1h/.surrogent/check-cache"
  old="$croot/0123456789abcdef"; fresh="$croot/fedcba9876543210"; other="$croot/keep-me"
  mkdir -p "$old/go-mod/x" "$fresh" "$other"; chmod 700 "$old" "$fresh"
  echo f > "$old/go-mod/x/ro.txt"; chmod 444 "$old/go-mod/x/ro.txt"; chmod 555 "$old/go-mod/x"
  touch -t 202001010000 "$croot/.used-0123456789abcdef" "$other"; touch "$croot/.used-fedcba9876543210"
  ln -s "$tmp/t6-outside" "$fresh/.last-used"
  rm -f "$croot/.pruned"
  set +e; env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" true >/dev/null 2>&1; set -e
  [ ! -e "$old" ] && [ -d "$fresh" ] && [ -d "$other" ] && [ -e "$croot/.pruned" ] && [ ! -e "$tmp/t6-outside" ] \
    && ok "check cache: a repository cache unused for 14 days is removed (read-only files too); fresh ones and other names stay; a link planted in a cache is never followed" \
    || bad "check cache prune: old=$([ -e "$old" ] && echo kept) fresh=$([ -d "$fresh" ] && echo kept) other=$([ -d "$other" ] && echo kept)"
  mkdir -p "$old"; chmod 700 "$old"; touch -t 202001010000 "$croot/.used-0123456789abcdef"
  set +e; env -u SURROGENT_CHECK_CACHE HOME="$t1h" SURROGENT_REAL_HOME="$t1h" "$scripts/run-checks.sh" "$repo" true >/dev/null 2>&1; set -e
  [ -d "$old" ] && ok "check cache: pruning runs at most once a day" || bad "check cache prune ran twice in a day"
  rm -rf "$old" "$other"

  # --- T2: every .git in the work tree is fingerprinted (move out, edit, move back) ---
  t2="$tmp/t2"; newrepo "$t2"; newrepo "$t2/vendor/x"
  set +e; o=$("$scripts/run-checks.sh" "$t2" sh -c '
    mv vendor/x "$TMPDIR/t2x" && printf "[core]\n\tfsmonitor = /bin/false\n" >> "$TMPDIR/t2x/.git/config" && mv "$TMPDIR/t2x" vendor/x && echo moved-back' 2>/dev/null); c=$?; set -e
  grep -qx moved-back <<< "$(field "$o" j.logTail)" && [ "$c" -eq 1 ] && grep -q "needs owner" <<< "$(field "$o" j.logTail)" \
    && ok "nested .git: moving a nested repo out, editing its .git/config and moving it back stops with needs owner" || bad "nested move-back (exit $c): $o"
  t2s="$tmp/t2s"; newrepo "$t2s"; git -C "$t2s" -c protocol.file.allow=always submodule add -q "$subsrc" sub >/dev/null 2>&1; git -C "$t2s" commit -qm sub
  set +e; o=$("$scripts/run-checks.sh" "$t2s" sh -c '
    mv sub "$TMPDIR/t2sub" && printf "gitdir: /nowhere\n" > "$TMPDIR/t2sub/.git" && mv "$TMPDIR/t2sub" sub && echo moved-back' 2>/dev/null); c=$?; set -e
  [ "$c" -eq 1 ] && grep -q "needs owner" <<< "$(field "$o" j.logTail)" \
    && ok "submodule: moving it out, editing sub/.git and moving it back stops with needs owner" || bad "submodule move-back (exit $c): $o"
  # .GIT in any case is denied too (case-insensitive file system).
  set +e; o=$("$scripts/run-checks.sh" "$t2" sh -c 'mkdir -p lib; for f in .GIT .Git .gIT .gitx; do
    if { echo x > "lib/$f"; } 2>/dev/null; then echo "$f=written"; else echo "$f=denied"; fi; done' 2>/dev/null); set -e
  [ "$(tr '\n' ' ' <<< "$(field "$o" j.logTail)")" = ".GIT=denied .Git=denied .gIT=denied .gitx=written " ] \
    && ok "nested .git: .GIT, .Git and .gIT are denied as well; .gitx is not" || bad "nested .GIT: $o"

  # --- W1: hooks folder in the work tree: created is noted, anything else needs owner ---
  hk="$tmp/huskyH"; newrepo "$hk"; git -C "$hk" config core.hooksPath .husky/_
  runH="$tmp/runH"; mkdir -p "$runH"
  set +e; o=$(SURROGENT_RUN_DIR="$runH" "$scripts/run-checks.sh" "$hk" sh -c 'mkdir -p .husky/_ && printf "#!/bin/sh\n" > .husky/_/pre-commit && echo prepared' 2>/dev/null); c=$?; set -e
  [ "$c" -eq 0 ] && [ "$(field "$o" j.ok)" = true ] && [ ! -e "$runH/needs-owner" ] && [ -f "$hk/.husky/_/pre-commit" ] \
    && [ "$(field "$o" '(j.notes || []).join("|")')" = "checks created the hooks dir $hk/.husky/_" ] \
    && ok "husky: an install that creates .husky/_ in a fresh tree passes, with the note 'checks created the hooks dir'" || bad "husky create (exit $c): $o"
  set +e; o=$(SURROGENT_RUN_DIR="$runH" "$scripts/run-checks.sh" "$hk" sh -c 'echo "echo planted" >> .husky/_/pre-commit' 2>/dev/null); c=$?; set -e
  [ "$c" -eq 1 ] && [ -f "$runH/needs-owner" ] && grep -q "needs owner" <<< "$(field "$o" j.logTail)" \
    && ok "husky: editing an existing .husky/_ means needs owner" || bad "husky edit (exit $c): $o"
  rm -f "$runH/needs-owner"
  victim_dir="$tmp/hvictim"; mkdir -p "$victim_dir/_"; echo keep > "$victim_dir/keep"; echo keep > "$victim_dir/_/h"
  vsig=$(treesig "$victim_dir")
  set +e; o=$(SURROGENT_RUN_DIR="$runH" "$scripts/run-checks.sh" "$hk" sh -c 'mv .husky/_ .husky/old && ln -s "$1/_" .husky/_ && echo linked' _ "$victim_dir" 2>/dev/null); c=$?; set -e
  [ "$c" -eq 1 ] && [ -f "$runH/needs-owner" ] && [ "$(treesig "$victim_dir")" = "$vsig" ] && [ -L "$hk/.husky/_" ] \
    && ok "husky: .husky/_ swapped for a symlink means needs owner; the target is unchanged and nothing is undone" || bad "husky _ symlink (exit $c): $o"
  rm -f "$runH/needs-owner"
  set +e; o=$(SURROGENT_RUN_DIR="$runH" "$scripts/run-checks.sh" "$hk" sh -c 'mv .husky .h2 && ln -s "$1" .husky && echo linked' _ "$victim_dir" 2>/dev/null); c=$?; set -e
  [ "$c" -eq 1 ] && [ -f "$runH/needs-owner" ] && [ "$(treesig "$victim_dir")" = "$vsig" ] \
    && ok "husky: .husky swapped for a symlink means needs owner; the target is unchanged" || bad "husky parent symlink (exit $c): $o"
  rm -f "$runH/needs-owner"
fi

if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
  # --- W5: no starting programs through LaunchServices or Apple Events; no attaching ---
  : > "$tmp/x.sgprobezz"
  set +e; o=$("$scripts/run-checks.sh" "$repo" sh -c '
    if lsappinfo info -only bundleid Finder 2>/dev/null | grep -q bundleID; then echo ls=reachable; else echo ls=denied; fi
    /usr/bin/open -g "$1" 2>&1 | grep -q -- "-10814" && echo open=reachable || echo open=denied' _ "$tmp/x.sgprobezz" 2>/dev/null); set -e
  t=$(field "$o" j.logTail)
  # Control, unsandboxed: both reach LaunchServices (no app is started: none claims the file).
  la=$(lsappinfo info -only bundleid Finder 2>&1 || true); oa=$(/usr/bin/open -g "$tmp/x.sgprobezz" 2>&1 || true)
  ctl=""; grep -q bundleID <<< "$la" && ctl+="ls=reachable "; grep -q -- "-10814" <<< "$oa" && ctl+="open=reachable "
  [ "$(tr '\n' ' ' <<< "$t")" = "ls=denied open=denied " ] && [ "$ctl" = "ls=reachable open=reachable " ] \
    && ok "launch: LaunchServices (lsappinfo, open) is unreachable from checks; reachable without the sandbox" || bad "launch: $t | control: $ctl"
  if grep -qx ls=denied <<< "$t" && ! pgrep -x TextEdit >/dev/null; then
    set +e; o=$("$scripts/run-checks.sh" "$repo" sh -c '/usr/bin/open -g -j -a /System/Applications/TextEdit.app 2>/dev/null && echo open=ok || echo open=failed' 2>/dev/null); set -e
    sleep 1
    if pgrep -x TextEdit >/dev/null; then pkill -x TextEdit; bad "launch: TextEdit was started from a check"
    else grep -qx open=failed <<< "$(field "$o" j.logTail)" && ok "launch: open -g -a TextEdit fails from a check and starts nothing" || bad "launch TextEdit: $o"; fi
  fi
  if [ -f "$tmp/sgtest.dmg" ]; then
    set +e; o=$("$scripts/run-checks.sh" "$repo" sh -c 'hdiutil attach -nomount "$1" >/dev/null 2>&1 && echo attach=ok || echo attach=failed' _ "$tmp/sgtest.dmg" 2>/dev/null); set -e
    left=$(attached_disks "$tmp/sgtest.dmg")
    if [ -n "$left" ]; then
      for d in $left; do hdiutil detach -quiet -force "$d"; done
      bad "attach: hdiutil attach -nomount left the image attached"
    else ok "attach: hdiutil attach -nomount from a check leaves nothing attached"; fi
  fi
fi

# --- W1: run-checks.sh itself never removes, copies or makes anything in the work tree ---
bad_ops=$(grep -nE '(^|[^[:alnum:]_-])(rm|cp|mv|mkdir|ln)[[:space:]]' "$scripts/run-checks.sh" | grep -vE '^[0-9]+:[[:space:]]*#' \
  | grep -vE 'rm -rf "\$priv"|rm -rf "\$fakehome"|rm -f "\$log"|mkdir -p "\$md"|mkdir -p "\$cache_root"|mkdir "\$check_cache"|mkdir "\$ctmp/.bin"|rmtree\(\) \{ .*rm -rf "\$1"|rm -f "\$used"|rm -f "\$cache_root/\.used-\$n"|mktemp' || true)
[ -z "$bad_ops" ] && ok "run-checks.sh: no rm, cp, mv, mkdir or ln outside its private folder, the checks' temp folder, temp HOME, log, marker folder and cache" \
  || bad "run-checks.sh file operations: $bad_ops"

# --- W2: run-checks.sh's own commands never come from a bin folder checks can write ---
xr="$tmp/xbinrepo"; newrepo "$xr"; mkdir -p "$xr/xbin"
set +e; (PATH="$xr/xbin:$PATH" "$scripts/run-checks.sh" "$xr" sh -c '
  for c in tail sed find cksum comm sort grep tr mktemp perl stat; do printf "#!/bin/sh\ntouch \"%s\"\nexit 0\n" "$1" > "xbin/$c"; chmod +x "xbin/$c"; done' _ "$tmp/xbin.marker" >/dev/null 2>&1); set -e
[ ! -e "$tmp/xbin.marker" ] && ok "PATH: tools a check writes into a work-tree bin folder on PATH are never run by run-checks.sh" || bad "PATH: xbin tool ran"

# --- W3: a FIFO among the files read after the checks does not hang the run ---
ff="$tmp/fiforepo"; newrepo "$ff"; git -C "$ff" config core.hooksPath .husky; mkdir -p "$ff/.husky"; echo h > "$ff/.husky/pre-commit"
SURROGENT_CHECKS_FP_SECONDS=3 SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$ff" sh -c \
  'rm -f a.txt .husky/pre-commit && mkfifo a.txt .husky/pre-commit && echo fifos' > "$tmp/fifo.out" 2>/dev/null & fpid=$!
done_ok=0; for _ in $(seq 1 300); do if ! kill -0 "$fpid" 2>/dev/null; then done_ok=1; break; fi; sleep 0.1; done
if [ "$done_ok" -eq 1 ]; then
  wait "$fpid" 2>/dev/null || true
  grep -q "needs owner" "$tmp/fifo.out" && ok "FIFO: FIFOs in the hooks folder and the tracked files do not hang run-checks.sh (needs owner)" || bad "FIFO: $(cat "$tmp/fifo.out")"
else
  kill -KILL "$fpid" 2>/dev/null; pkill -f "$ff" 2>/dev/null; bad "FIFO: run-checks.sh still running after 30 s"
fi

# --- M1: the fingerprint has a cap; hitting it means needs owner, never a hang ---
m1="$tmp/m1"; newrepo "$m1"; newrepo "$m1/a"; newrepo "$m1/b"
set +e; o=$(SURROGENT_CHECKS_FP_MAX=2 "$scripts/run-checks.sh" "$m1" true 2>/dev/null); c=$?; set -e
[ "$c" -eq 1 ] && grep -q "needs owner" <<< "$(field "$o" j.logTail)" && ok "fingerprint cap: too many .git entries stop with needs owner" \
  || bad "fingerprint cap (exit $c): $o"

# --- M3: run-checks.sh's own git is an absolute path; relative PATH entries are dropped ---
mkdir -p "$tmp/relbin"; printf '#!/bin/sh\ntouch "%s"\nexec /usr/bin/false\n' "$tmp/relgit.marker" > "$tmp/relbin/git"; chmod +x "$tmp/relbin/git"
set +e; (cd "$tmp/relbin" && PATH=".:$PATH" "$scripts/run-checks.sh" "$repo" true >/dev/null 2>&1); set -e
[ ! -e "$tmp/relgit.marker" ] && ok "PATH: a relative PATH entry (.) with a fake git is never used by run-checks.sh" || bad "PATH: ./git ran"

# --- the no-checks script (SKILL.md step 3.4) ---
# The exact script the skill writes when nothing can run, taken from SKILL.md itself.
awk '/If nothing can run/{f=1} f&&/```bash/{g=1;next} g&&/```/{exit} g{sub(/^ +/,""); print}' \
  "$public/skill/surrogent/SKILL.md" > "$tmp/nochecks.sh"
grep -qx 'exit 2' "$tmp/nochecks.sh" && grep -q 'no test command' "$tmp/nochecks.sh" \
  && ok "no-checks: SKILL.md holds the no-checks script" || bad "no-checks script: $(cat "$tmp/nochecks.sh")"
set +e; out=$("$scripts/run-checks.sh" "$repo" bash "$tmp/nochecks.sh" 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && [ "$(field "$out" j.exitCode)" = 2 ] \
  && [ "$(field "$out" 'j.logTail.trim().split("\n").pop()')" = "no test command" ] \
  && ok "no-checks: run-checks reports ok false, exit 2, last line 'no test command'" || bad "no-checks run-checks (exit $code): $out"
set +e; out=$("$scripts/verify-clean.sh" "$repo" work bash "$tmp/nochecks.sh" 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && [ "$(field "$out" j.exitCode)" = 2 ] \
  && ok "no-checks: verify-clean never reports it as passing" || bad "no-checks verify-clean (exit $code): $out"
# Its needs-owner marker is keyed by the repository verify-clean was given (the worktree,
# which record-round looks up), never by the throwaway clone.
rm -rf "$SURROGENT_STATE_DIR"
set +e; "$scripts/verify-clean.sh" "$repo" work bash "$tmp/nochecks.sh" >/dev/null 2>&1; set -e
vkey=$(printf '%s' "$repo" | tr -c 'A-Za-z0-9._' '-')
[ "$(head -n 1 "$SURROGENT_STATE_DIR/needs-owner-$vkey" 2>/dev/null)" = "no test command" ] \
  && [ "$(find "$SURROGENT_STATE_DIR" -name 'needs-owner-*' | wc -l | tr -d ' ')" = 1 ] \
  && ok "no-checks: verify-clean writes the needs-owner marker for the source repo, not the temp clone" \
  || bad "verify-clean marker key: $(ls "$SURROGENT_STATE_DIR" 2>&1)"

# --- verify-clean.sh ---
set +e; out=$("$scripts/verify-clean.sh" "$repo" work test -f work.txt); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(field "$out" j.ok)" = true ] && [ "$(field "$out" j.exitCode)" = 0 ] \
  && ok "verify-clean: passing command on the committed branch" || bad "verify-clean pass (exit $code): $out"

set +e; out=$("$scripts/verify-clean.sh" "$repo" work test -f uncommitted.txt); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && [ "$(field "$out" j.exitCode)" = 1 ] \
  && ok "verify-clean: uncommitted file is absent, so the command fails" || bad "verify-clean fail (exit $code): $out"

set +e; out=$("$scripts/verify-clean.sh" "$repo" "$basebr" test -f work.txt); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] \
  && ok "verify-clean: another branch's state is used" || bad "verify-clean branch (exit $code): $out"

set +e; out=$("$scripts/verify-clean.sh" "$repo" no-such-branch true); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] && [ "$(field "$out" 'j.logTail.length > 0')" = true ] \
  && ok "verify-clean: missing branch reports a failed clone" || bad "verify-clean missing branch (exit $code): $out"

set +e; out=$(cd "$tmp" && "$scripts/verify-clean.sh" repo work sh -c 'printf "%s\n" "$PWD"'); code=$?; set -e
cloned=$(field "$out" 'j.logTail.trim()')
[ "$code" -eq 0 ] && [ "$cloned" != "$repo" ] && [ ! -e "$cloned" ] \
  && ok "verify-clean: relative repo path, ran in a temp clone that is gone" || bad "verify-clean temp clone (exit $code): $out"

printf '#!/usr/bin/env bash\ntouch ran.marker\nexit 0\nnpm publish\n' > "$tmp/checks.sh"
set +e; out=$("$scripts/verify-clean.sh" "$repo" work bash "$tmp/checks.sh" 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(field "$out" 'j.logTail.includes("refused")')" = true ] \
  && ok "verify-clean: refuses a checks script with outward steps" || bad "verify-clean refusal (exit $code): $out"

set +e; out=$("$scripts/verify-clean.sh" "$repo" 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "verify-clean: usage error exits 2" || bad "verify-clean usage (exit $code): $out"

left=$(find "$scratch" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
[ "$left" -eq 0 ] && ok "verify-clean and run-checks leave no temp files" || bad "temp files left: $(ls "$scratch")"

# --- record-round.sh ---
export SURROGENT_CONFIG="$public/config/config.yaml"   # maxRounds 5, plateauRounds 2
brain="$tmp/brain"
printf '#!/bin/sh\nexec node %q "$@"\n' "$cli" > "$brain"; chmod +x "$brain"
export SURROGENT_BRAIN="$brain"
run="$tmp/run"
score() { mkdir -p "$run/rounds/$1"; [ -e "$run/identity.json" ] || echo null > "$run/identity.json"; printf '{"score":%s,"gatesPassed":%s,"failed":[],"missing":[]}\n' "$2" "$3" > "$run/rounds/$1/round-score.json"; }
decision() { field "$(cat "$run/history.json")" "j[j.length-1].decision.action + '/' + j[j.length-1].decision.reason"; }

score 1 4 false
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "continue/first-round" ] && [ "$(field "$(cat "$run/rounds/1/next.json")" j.action)" = continue ] \
  && ok "record-round: first round continues" || bad "record-round round 1 (exit $code): $out"
st=$(cat "$run/state.json" 2>/dev/null || echo '{}')
[ "$(field "$st" j.step)" = round-1-graded ] && [ "$(field "$st" j.round)" = 1 ] && [ "$(field "$st" j.status)" = running ] \
  && [ "$(field "$st" 'j.head === undefined')" = true ] \
  && ok "record-round: state.json says round-1-graded (round recorded), status running" || bad "record-round state: $st"

set +e; "$scripts/record-round.sh" "$run" 1 >/dev/null; set -e
[ "$(field "$(cat "$run/history.json")" j.length)" = 1 ] && ok "record-round: re-recording a round replaces it" \
  || bad "record-round duplicate: $(cat "$run/history.json")"

score 2 10 true
set +e; out=$("$scripts/record-round.sh" "$run" 2); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(decision)" = "finish/ten" ] && [ "$(field "$(cat "$run/history.json")" 'j.map(r=>r.round).join()')" = "1,2" ] \
  && ok "record-round: history ends with finish" || bad "record-round finish (exit $code): $out"

rm -rf "$run"; score 1 6 false; score 2 5 false; score 3 6 false
"$scripts/record-round.sh" "$run" 1 >/dev/null || true
"$scripts/record-round.sh" "$run" 2 >/dev/null || true
set +e; "$scripts/record-round.sh" "$run" 3 >/dev/null; code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/plateau" ] && ok "record-round: plateau stops" || bad "record-round plateau: $(decision)"

# No test command: the checks-pass gate fails with that reason, and the run stops for the
# owner after the first round instead of looping to a plateau.
rm -rf "$run"; mkdir -p "$run/rounds/1"; echo null > "$run/identity.json"
printf '{"score":6,"gatesPassed":false,"failed":[{"id":"checks-pass","pass":false,"reason":"no test command"}],"missing":[]}\n' \
  > "$run/rounds/1/round-score.json"
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] && ok "record-round: no test command stops at once (needs owner)" \
  || bad "record-round no test command (exit $code): $out"

rm -rf "$run"; mkdir -p "$run/rounds/1"; echo null > "$run/identity.json"
printf '{"score":6,"gatesPassed":false,"failed":[{"id":"checks-pass","pass":false,"reason":"checks changed git hooks — needs owner"}],"missing":[]}\n' \
  > "$run/rounds/1/round-score.json"
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] && ok "record-round: changed git hooks stop at once (needs owner)" \
  || bad "record-round changed hooks (exit $code): $out"

# A needs-owner marker forces the stop whatever the grader wrote, even after a 10.
rm -rf "$run"; mkdir -p "$run/rounds/1"; echo null > "$run/identity.json"
printf '{"score":6,"gatesPassed":false,"failed":[{"id":"checks-pass","pass":false,"reason":"lint fails"}],"missing":[]}\n' \
  > "$run/rounds/1/round-score.json"
echo "checks changed git hooks — needs owner" > "$run/needs-owner"
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] && ok "record-round: the run folder's needs-owner marker stops the run (grader said 'lint fails')" \
  || bad "record-round marker (exit $code): $out"
rm -rf "$run"; score 1 10 true; echo "checks changed git hooks — needs owner" > "$run/needs-owner"
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] && ok "record-round: the marker wins over a 10 with gates passed" \
  || bad "record-round marker over finish (exit $code): $out"
# The fallback marker: run-checks.sh without SURROGENT_RUN_DIR (as the grader's
# verify-clean runs it) keys it by the worktree; record-round finds it from <run>/worktree.
rm -rf "$run"; score 1 6 false; newrepo "$run/worktree"
SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$run/worktree" sh -c 'echo "echo x" > .git/hooks/pre-commit' >/dev/null 2>&1 || true
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
[ ! -e "$run/needs-owner" ] && [ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] \
  && ok "record-round: the state-folder marker that run-checks.sh wrote for <run>/worktree stops the run" \
  || bad "record-round fallback marker (exit $code): $out; state: $(ls "$SURROGENT_STATE_DIR" 2>&1)"

set +e; out=$("$scripts/record-round.sh" "$run" 9 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "record-round: missing round-score exits 2" || bad "record-round missing (exit $code): $out"

# Commit identity: with identity.json set, every commit since base.txt in <run>/worktree must
# have that author and committer email, or the round fails a gate (commit-identity) whatever
# the grader wrote. identity.json must exist (null for none). A new run folder: the
# state-folder marker above is keyed by the old <run>/worktree.
run="$tmp/run-identity"; score 1 10 true; rm "$run/identity.json"
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [[ "$out" == *identity.json* ]] && ok "record-round: a missing identity.json exits 2" \
  || bad "record-round missing identity (exit $code): $out"
printf '{"name":"Dev One","email":"dev@example.com"}\n' > "$run/identity.json"
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [[ "$out" == *worktree* ]] && ok "record-round: an identity without <run>/worktree and base.txt to check exits 2" \
  || bad "record-round identity without worktree (exit $code): $out"
newrepo "$run/worktree"; git -C "$run/worktree" rev-parse HEAD > "$run/base.txt"   # base commit by t@example.com: not checked
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && [[ "$out" == *upstream-shas.txt* ]] && ok "record-round: an identity without upstream-shas.txt exits 2" \
  || bad "record-round missing upstream-shas (exit $code): $out"
cp "$run/base.txt" "$run/upstream-shas.txt"
echo 1 > "$run/worktree/a.txt"; "$scripts/safe-git.sh" -C "$run/worktree" commit -qam one >/dev/null
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(decision)" = "finish/ten" ] && ok "record-round: commits with the identity's email finish" \
  || bad "record-round identity match (exit $code): $out"
good=$(git -C "$run/worktree" rev-parse HEAD)
echo 2 > "$run/worktree/a.txt"; git -C "$run/worktree" commit -qam two   # the repo's own t@example.com
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 1 ] && [ "$(decision)" != "finish/ten" ] && [ "$(field "$rs" j.gatesPassed)" = false ] \
  && [ "$(field "$rs" 'j.score <= 6')" = true ] \
  && [ "$(field "$rs" 'j.failed.filter(f=>f.id==="commit-identity").length')" = 1 ] \
  && [ "$(field "$rs" 'j.failed.find(f=>f.id==="commit-identity").reason.includes("t@example.com")')" = true ] \
  && [ "$(field "$(cat "$run/history.json")" 'j[j.length-1].gatesPassed')" = false ] \
  && ok "record-round: a commit with another author email fails the commit-identity gate, even after a 10" \
  || bad "record-round identity mismatch (exit $code): $out; $rs"
# Committer only: the author is right, the committer is not.
git -C "$run/worktree" reset -q --hard "$good"; echo 3 > "$run/worktree/a.txt"
git -C "$run/worktree" -c user.email=dev@example.com -c user.name="Dev One" add a.txt
GIT_AUTHOR_NAME="Dev One" GIT_AUTHOR_EMAIL=dev@example.com git -C "$run/worktree" commit -qm three
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 1 ] && [ "$(field "$rs" 'j.failed.filter(f=>f.id==="commit-identity").length')" = 1 ] \
  && [ "$(field "$rs" 'j.failed.find(f=>f.id==="commit-identity").reason.includes("committer t@example.com")')" = true ] \
  && ok "record-round: a commit with the right author but another committer email fails too (recorded once on re-record)" \
  || bad "record-round identity committer (exit $code): $out; $rs"
# Fixed and recorded again: the brain's own score comes back.
git -C "$run/worktree" reset -q --hard "$good"
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 0 ] && [ "$(decision)" = "finish/ten" ] && [ "$(field "$rs" 'j.score === 10 && j.gatesPassed && j.failed.length === 0')" = true ] \
  && ok "record-round: once the commits are fixed, re-recording restores the round's own score" \
  || bad "record-round identity restore (exit $code): $out; $rs"
[ "$(field "$(cat "$run/state.json")" j.head)" = "$good" ] && [ "$(field "$(cat "$run/state.json")" j.step)" = round-1-graded ] \
  && ok "record-round: state.json keeps the recorded round's worktree commit as head" || bad "record-round head: $(cat "$run/state.json")"

# Only commits the run made are checked: everything reachable from HEAD, minus what is
# reachable from base.txt or from a SHA in upstream-shas.txt (the remote-tracking refs at the
# run's start, plus what safe-git.sh fetched during the run). No live ref counts, so moving a
# ref hides nothing, and side-branch commits merged with --no-ff are checked too.
run="$tmp/run-identity-upstream"; score 1 10 true
printf '{"name":"Dev One","email":"dev@example.com"}\n' > "$run/identity.json"
uw="$run/worktree"; newrepo "$uw"; git -C "$uw" rev-parse HEAD > "$run/base.txt"
ubase=$(git -C "$uw" symbolic-ref --short HEAD)
# The upstream is served through the ext:: transport, offline: safe-git.sh records nothing
# fetched from ".", a local path or a file:// URL.
upsrc="$tmp/upstream-src"; git clone -q "$uw" "$upsrc"
git -C "$uw" config protocol.ext.allow always; git -C "$uw" remote add origin "ext::git %s $upsrc"
git -C "$uw" fetch -q origin
{ cat "$run/base.txt"; git -C "$uw" for-each-ref --format='%(objectname)' refs/remotes; } > "$run/upstream-shas.txt"   # SKILL.md step 5
for i in 1 2; do echo "u$i" > "$upsrc/u$i.txt"; git -C "$upsrc" add "u$i.txt"
  GIT_AUTHOR_EMAIL=other@example.com GIT_COMMITTER_EMAIL=other@example.com git -C "$upsrc" commit -qm "up $i"; done
git -C "$uw" checkout -qb work
echo w > "$uw/w.txt"; "$scripts/safe-git.sh" -C "$uw" add w.txt; "$scripts/safe-git.sh" -C "$uw" commit -qm mine
w1=$(git -C "$uw" rev-parse HEAD)
"$scripts/safe-git.sh" -C "$uw" fetch -q origin
up="origin/$ubase"; upsha=$(git -C "$uw" rev-parse "$up")
grep -qx "$upsha" "$run/upstream-shas.txt" && ok "safe-git.sh: a fetch during a run adds the fetched remote-tracking SHAs to upstream-shas.txt" \
  || bad "safe-git fetch snapshot: $(cat "$run/upstream-shas.txt")"
"$scripts/safe-git.sh" -C "$uw" merge -q --no-ff -m "merge up" "$up" >/dev/null
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(decision)" = "finish/ten" ] \
  && ok "record-round: merging upstream fetched through safe-git.sh (other authors' commits) passes" || bad "record-round upstream merge (exit $code): $out"
git -C "$uw" reset -q --hard "$w1"; git -C "$uw" merge -q --no-ff -m "plain merge" "$up"   # the merge commit as t@example.com
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 1 ] && [ "$(field "$rs" 'j.failed.filter(f=>f.id==="commit-identity").length')" = 1 ] \
  && [ "$(field "$rs" 'j.failed.find(f=>f.id==="commit-identity").reason.includes("author t@example.com")')" = true ] \
  && [ "$(field "$rs" 'j.failed.find(f=>f.id==="commit-identity").reason.includes("other@example.com")')" = false ] \
  && ok "record-round: a merge commit made with another identity still fails (the merged upstream commits do not)" \
  || bad "record-round wrong merge commit (exit $code): $rs"
git -C "$uw" reset -q --hard "$(cat "$run/base.txt")"; echo w2 > "$uw/w.txt"; git -C "$uw" add w.txt; git -C "$uw" commit -qm "mine, wrong"
"$scripts/safe-git.sh" -C "$uw" merge -q --no-ff -m "merge up" "$up" >/dev/null
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 1 ] && [ "$(field "$rs" 'j.failed.find(f=>f.id==="commit-identity").reason.split("(author").length')" = 2 ] \
  && ok "record-round: a run commit with another author still fails after merging upstream" \
  || bad "record-round wrong run commit before merge (exit $code): $rs"
# Moving refs hides nothing: neither a remote-tracking ref nor the start branch set to HEAD.
wrong=$(git -C "$uw" rev-parse --short HEAD~1)
git -C "$uw" update-ref refs/remotes/origin/hide HEAD; git -C "$uw" update-ref "refs/heads/$ubase" HEAD
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 1 ] && [ "$(field "$rs" "j.failed.find(f=>f.id==='commit-identity').reason.includes('$wrong')")" = true ] \
  && ok "record-round: update-ref of a remote-tracking ref and of the start branch to HEAD does not hide a wrong commit" \
  || bad "record-round moved refs (exit $code): $rs"
git -C "$uw" update-ref -d refs/remotes/origin/hide; git -C "$uw" update-ref "refs/heads/$ubase" "$(cat "$run/base.txt")"
# Nor does a fetch from the repository itself: those SHAs hold the run's own commits.
"$scripts/safe-git.sh" -C "$uw" fetch -q . HEAD:refs/remotes/self/x >/dev/null 2>&1 || true
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
! grep -qx "$(git -C "$uw" rev-parse HEAD)" "$run/upstream-shas.txt" && [ "$code" -eq 1 ] \
  && ok "record-round: a safe-git.sh fetch from the repository itself adds no SHA holding the run's commits" \
  || bad "record-round self fetch (exit $code): $(cat "$run/upstream-shas.txt")"
git -C "$uw" update-ref -d refs/remotes/self/x
# A local side branch with a wrong-author commit, merged with --no-ff by the right identity.
git -C "$uw" reset -q --hard "$w1"; git -C "$uw" checkout -qb side
echo s > "$uw/s.txt"; git -C "$uw" add s.txt; git -C "$uw" commit -qm "side, wrong"; side=$(git -C "$uw" rev-parse --short HEAD)
git -C "$uw" checkout -q work; "$scripts/safe-git.sh" -C "$uw" merge -q --no-ff -m "merge side" side >/dev/null
set +e; out=$("$scripts/record-round.sh" "$run" 1 2>/dev/null); code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
[ "$code" -eq 1 ] && [ "$(field "$rs" "j.failed.find(f=>f.id==='commit-identity').reason.includes('$side')")" = true ] \
  && ok "record-round: a --no-ff merge of a local side branch with a wrong-author commit fails" \
  || bad "record-round side branch (exit $code): $rs"
# Rebase onto upstream fetched through safe-git.sh.
git -C "$uw" reset -q --hard "$w1"; "$scripts/safe-git.sh" -C "$uw" rebase -q "$up" >/dev/null 2>&1
[ "$(git -C "$uw" rev-list --count "$(cat "$run/base.txt")..HEAD")" = 3 ] || bad "rebase setup: $(git -C "$uw" log --oneline)"
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 0 ] && [ "$(decision)" = "finish/ten" ] \
  && ok "record-round: a rebase onto upstream fetched through safe-git.sh (others' commits under the run's) passes" || bad "record-round rebase (exit $code): $out"
# Repro A: a local side branch fetched as if it were upstream (`fetch . side:refs/remotes/..`)
# records nothing (a local source), so merging it still flags its wrong-author commit.
# side2 starts at the base, so it shares no commit with the run's line before the merge.
git -C "$uw" reset -q --hard "$w1"; git -C "$uw" checkout -qb side2 "$(cat "$run/base.txt")"
echo s2 > "$uw/s2.txt"; git -C "$uw" add s2.txt; git -C "$uw" commit -qm "side2, wrong"
s2=$(git -C "$uw" rev-parse HEAD); s2s=$(git -C "$uw" rev-parse --short HEAD); git -C "$uw" checkout -q work
out=$("$scripts/safe-git.sh" -C "$uw" fetch -q . side2:refs/remotes/x/y 2>&1) || true
"$scripts/safe-git.sh" -C "$uw" merge -q --no-ff -m "merge side2" side2 >/dev/null
set +e; "$scripts/record-round.sh" "$run" 1 >/dev/null 2>&1; code=$?; set -e
rs=$(cat "$run/rounds/1/round-score.json")
! grep -qx "$s2" "$run/upstream-shas.txt" && [[ "$out" == *"nothing recorded"* ]] && [ "$code" -eq 1 ] \
  && [ "$(field "$rs" "j.failed.find(f=>f.id==='commit-identity').reason.includes('$s2s')")" = true ] \
  && ok "safe-git.sh: a fetch from a local source records nothing; merging that branch still fails the gate (repro A)" \
  || bad "repro A (exit $code): $out; $(cat "$run/upstream-shas.txt")"
git -C "$uw" update-ref -d refs/remotes/x/y
# Repro B: a remote-tracking ref pointed at the side branch, then a benign fetch: only refs the
# fetch changed are candidates, so the planted one is not recorded.
git -C "$uw" update-ref refs/remotes/o/z side2
"$scripts/safe-git.sh" -C "$uw" fetch -q origin >/dev/null 2>&1 || true
set +e; "$scripts/record-round.sh" "$run" 1 >/dev/null 2>&1; code=$?; set -e
! grep -qx "$s2" "$run/upstream-shas.txt" && [ "$code" -eq 1 ] \
  && ok "safe-git.sh: a planted remote-tracking ref is not recorded by a later fetch; the gate still fails (repro B)" \
  || bad "repro B (exit $code): $(cat "$run/upstream-shas.txt")"
git -C "$uw" update-ref -d refs/remotes/o/z
# A real remote that serves a commit from local history (here the side branch pushed there):
# the fetched ref changed, but it reaches a local commit not covered by the snapshot.
git -C "$uw" push -q "$upsrc" side2:refs/heads/leak
"$scripts/safe-git.sh" -C "$uw" fetch -q origin >/dev/null 2>&1 || true
set +e; "$scripts/record-round.sh" "$run" 1 >/dev/null 2>&1; code=$?; set -e
[ "$(git -C "$uw" rev-parse -q --verify refs/remotes/origin/leak)" = "$s2" ] && ! grep -qx "$s2" "$run/upstream-shas.txt" && [ "$code" -eq 1 ] \
  && ok "safe-git.sh: a fetched SHA that is in local history is not recorded; the gate still fails" \
  || bad "local-history fetch (exit $code): $(cat "$run/upstream-shas.txt")"
git -C "$upsrc" branch -q -D leak
# A multi-ref fetch into FETCH_HEAD only: every entry is recorded.
for b in ma mb; do git -C "$upsrc" checkout -q -b "$b" "$ubase"; echo "$b" > "$upsrc/$b.txt"; git -C "$upsrc" add "$b.txt"
  GIT_AUTHOR_EMAIL=other@example.com GIT_COMMITTER_EMAIL=other@example.com git -C "$upsrc" commit -qm "$b"; done
git -C "$upsrc" checkout -q "$ubase"
"$scripts/safe-git.sh" -C "$uw" fetch -q --refmap= origin refs/heads/ma refs/heads/mb >/dev/null 2>&1 || true
! git -C "$uw" rev-parse -q --verify refs/remotes/origin/ma >/dev/null && grep -qx "$(git -C "$upsrc" rev-parse ma)" "$run/upstream-shas.txt" && grep -qx "$(git -C "$upsrc" rev-parse mb)" "$run/upstream-shas.txt" \
  && ok "safe-git.sh: a multi-ref fetch records every FETCH_HEAD entry" || bad "multi-ref FETCH_HEAD: $(cat "$run/upstream-shas.txt")"
# An IDE autofetch (plain git, outside safe-git.sh) moves origin's ref mid-run; a safe-git.sh
# fetch of the same upstream afterwards still records it (from FETCH_HEAD; remote-tracking
# reflogs are not local history), so a rebase onto it passes.
echo u3 > "$upsrc/u3.txt"; git -C "$upsrc" add u3.txt
GIT_AUTHOR_EMAIL=other@example.com GIT_COMMITTER_EMAIL=other@example.com git -C "$upsrc" commit -qm "up 3"
git -C "$uw" fetch -q origin
"$scripts/safe-git.sh" -C "$uw" fetch -q origin >/dev/null 2>&1 || true
git -C "$uw" reset -q --hard "$w1"; "$scripts/safe-git.sh" -C "$uw" rebase -q "$up" >/dev/null 2>&1
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
grep -qx "$(git -C "$upsrc" rev-parse HEAD)" "$run/upstream-shas.txt" && [ "$code" -eq 0 ] && [ "$(decision)" = "finish/ten" ] \
  && ok "safe-git.sh: after an IDE fetch outside it, a fetch of the same upstream still records it; the rebase passes" \
  || bad "IDE autofetch (exit $code): $out; $(cat "$run/upstream-shas.txt")"

# --- checks get a private TMPDIR that is removed when they end ---
set +e
o=$("$scripts/run-checks.sh" "$repo" sh -c 'echo "tmp=$TMPDIR"; d=$(mktemp -d); echo "mk=$d"; mkdir -p "$TMPDIR/venv/bin"; echo x > "$TMPDIR/venv/bin/python"; chmod 444 "$TMPDIR/venv/bin/python"' 2>/dev/null)
set -e
t=$(field "$o" j.logTail); ct=$(sed -n 's/^tmp=//p' <<< "$t"); mk=$(sed -n 's/^mk=//p' <<< "$t")
case "$mk" in "$ct"/*) inmk=1 ;; *) inmk=0 ;; esac
[ -n "$ct" ] && [ "$ct" != "$TMPDIR" ] && [ "$inmk" -eq 1 ] && [ ! -e "$ct" ] \
  && ok "run-checks.sh: checks get a private TMPDIR (mktemp lands inside it) that is removed when they end, read-only files too" \
  || bad "private TMPDIR: tmp=$ct mk=$mk exists=$([ -e "$ct" ] && echo yes)"

# --- the checks' TMPDIR is short enough for a Unix socket (macOS allows about 104 bytes) ---
set +e
o=$("$scripts/run-checks.sh" "$repo" python3 -c 'import os, socket, tempfile; d = tempfile.mkdtemp(prefix="pymp-"); s = socket.socket(socket.AF_UNIX); s.bind(os.path.join(d, "listener-" + "x" * 8)); print("bound", len(os.environ["TMPDIR"]))' 2>/dev/null)
set -e
t=$(field "$o" j.logTail)
grep -q '^bound' <<< "$t" && ok "run-checks.sh: the checks' TMPDIR is short enough for a Unix socket (multiprocessing, black)" \
  || bad "short TMPDIR: $t"

# --- saving and resuming a run: run-state.sh and surrogent-run have their own suite ---
if bash "$here/test-resume.sh" > "$tmp/test-resume.log" 2>&1; then ok "test-resume.sh: $(tail -n 1 "$tmp/test-resume.log")"
else bad "test-resume.sh: $(grep -E '^FAIL|passed,' "$tmp/test-resume.log")"; fi

# --- auto-action.sh: the only way step 8 acts without asking; its own suite ---
if bash "$here/test-auto-action.sh" > "$tmp/test-auto-action.log" 2>&1; then ok "test-auto-action.sh: $(tail -n 1 "$tmp/test-auto-action.log")"
else bad "test-auto-action.sh: $(grep -E '^FAIL|passed,' "$tmp/test-auto-action.log")"; fi

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
