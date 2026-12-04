#!/usr/bin/env bash
# ok and bad always return 0, so "A && ok || bad" is a safe if-then-else here;
# single-quoted sh -c bodies are meant to expand in the child shell.
# shellcheck disable=SC2015,SC2016
# Tests the skill's helper scripts (skill/surrogent/scripts) against throwaway repos:
#   run-checks.sh, verify-clean.sh and record-round.sh.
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
cleanup() {
  set +e   # a process already gone must not stop the rest of the cleanup
  for p in ${bgpids[@]+"${bgpids[@]}"}; do kill "$p" 2>/dev/null; done
  for d in ${rmdirs[@]+"${rmdirs[@]}"}; do rm -rf "$d"; done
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

  # A missing ancestor gets no rename deny, so with SURROGENT_CHECKS_REAL_HOME=1 a toolchain
  # can still create ~/.cargo, ~/.config or ~/.docker. HOME is a fake, empty home here.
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
    dks=("$sockhome/.docker/run/docker.sock" "$sockhome/.colima/default/docker.sock" "$sockhome/.orbstack/run/docker.sock" "$sockhome/.rd/docker.sock")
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
    [ "$ctl" = 1111 ] && ok "sandbox: the fake Docker-type sockets answer outside the sandbox (control)" || bad "docker control: $ctl"
    n=0
    for label in .docker/run .colima .orbstack .rd; do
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
for mutation in 'echo "echo planted" >> .husky/pre-commit' 'chmod -x .husky/pre-commit' 'printf "#!/bin/sh\n" > .husky/pre-push'; do
  set +e; out=$("$scripts/run-checks.sh" "$hrepo" sh -c "$mutation" 2>"$tmp/hk.err"); code=$?; set -e
  if [ "$code" -eq 1 ] && [ "$(field "$out" j.ok)" = false ] \
    && [ "$(field "$out" 'j.logTail.includes("checks changed git hooks — needs owner")')" = true ] \
    && grep -q 'checks changed git hooks — needs owner' "$tmp/hk.err"; then
    ok "git hooks: core.hooksPath=.husky, a check that runs '$mutation' fails with 'checks changed git hooks — needs owner'"
  else bad "git hooks .husky ($mutation, exit $code): $out $(cat "$tmp/hk.err")"; fi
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
score() { mkdir -p "$run/rounds/$1"; printf '{"score":%s,"gatesPassed":%s,"failed":[],"missing":[]}\n' "$2" "$3" > "$run/rounds/$1/round-score.json"; }
decision() { field "$(cat "$run/history.json")" "j[j.length-1].decision.action + '/' + j[j.length-1].decision.reason"; }

score 1 4 false
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "continue/first-round" ] && [ "$(field "$(cat "$run/rounds/1/next.json")" j.action)" = continue ] \
  && ok "record-round: first round continues" || bad "record-round round 1 (exit $code): $out"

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
rm -rf "$run"; mkdir -p "$run/rounds/1"
printf '{"score":6,"gatesPassed":false,"failed":[{"id":"checks-pass","pass":false,"reason":"no test command"}],"missing":[]}\n' \
  > "$run/rounds/1/round-score.json"
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] && ok "record-round: no test command stops at once (needs owner)" \
  || bad "record-round no test command (exit $code): $out"

rm -rf "$run"; mkdir -p "$run/rounds/1"
printf '{"score":6,"gatesPassed":false,"failed":[{"id":"checks-pass","pass":false,"reason":"checks changed git hooks — needs owner"}],"missing":[]}\n' \
  > "$run/rounds/1/round-score.json"
set +e; out=$("$scripts/record-round.sh" "$run" 1); code=$?; set -e
[ "$code" -eq 1 ] && [ "$(decision)" = "stop/needs-owner" ] && ok "record-round: changed git hooks stop at once (needs owner)" \
  || bad "record-round changed hooks (exit $code): $out"

set +e; out=$("$scripts/record-round.sh" "$run" 9 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "record-round: missing round-score exits 2" || bad "record-round missing (exit $code): $out"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
