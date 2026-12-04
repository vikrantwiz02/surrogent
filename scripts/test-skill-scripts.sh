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

tmp=$(mktemp -d)
bgpids=()   # harmless processes the tests start (fake ssh-agents, a tail); killed on exit
cleanup() { for p in ${bgpids[@]+"${bgpids[@]}"}; do kill "$p" 2>/dev/null; done; rm -rf "$tmp"; }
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
  "$scripts/run-checks.sh" "$repo" bash "$tmp/envcheck.sh" 2>&1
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
realout=$(SURROGENT_CHECKS_REAL_HOME=1 GH_TOKEN=secret-gh "$scripts/run-checks.sh" "$repo" bash "$tmp/envcheck.sh" 2>&1)
realtail=$(field "$realout" j.logTail)
grep -qx "HOME=$HOME" <<< "$realtail" && grep -qx "GH_TOKEN=unset" <<< "$realtail" \
  && ok "run-checks: SURROGENT_CHECKS_REAL_HOME=1 keeps HOME but still drops credentials" || bad "real home: $realtail"
envout=$(GH_TOKEN=secret-gh SSH_AUTH_SOCK=/tmp/fake-agent.sock "$scripts/verify-clean.sh" "$repo" work bash "$tmp/envcheck.sh" 2>&1)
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

  # Process inspection: a harmless process started here is visible to lsof outside the
  # sandbox but not inside. ps is setuid, so the sandbox cannot run it at all.
  tail -f /dev/null >/dev/null 2>&1 & other=$!; bgpids+=("$other")
  cat > "$tmp/procs.sh" <<'SH'
#!/usr/bin/env bash
if lsof -p "$1" >/dev/null 2>&1; then echo "lsof=read"; else echo "lsof=denied"; fi
if ps -E -p "$1" -o command= >/dev/null 2>&1; then echo "ps=read"; else echo "ps=denied"; fi
SH
  if command -v lsof >/dev/null 2>&1 && lsof -p "$other" >/dev/null 2>&1; then
    set +e; prout=$("$scripts/run-checks.sh" "$repo" bash "$tmp/procs.sh" "$other" 2>/dev/null); set -e
    prtail=$(field "$prout" j.logTail)
    grep -qx "lsof=denied" <<< "$prtail" && ok "sandbox: another process's info (lsof -p) is denied" || bad "process info: $prtail"
    grep -qx "ps=denied" <<< "$prtail" && ok "sandbox: ps -E on another process fails" || bad "ps -E: $prtail"
    set +e; prout=$(SURROGENT_CHECKS_NO_SANDBOX=1 "$scripts/run-checks.sh" "$repo" bash "$tmp/procs.sh" "$other" 2>/dev/null); set -e
    grep -qx "lsof=read" <<< "$(field "$prout" j.logTail)" && ok "sandbox: without the sandbox lsof -p works (control)" \
      || bad "process info control: $prout"
  else
    echo "NOTICE: lsof cannot inspect a test process here; skipping the process-info tests."
  fi
  { kill "$other"; wait "$other"; } 2>/dev/null || true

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
  else
    echo "NOTICE: no ssh-agent; skipping the SSH agent socket tests."
  fi
else
  echo "NOTICE: not macOS with sandbox-exec; skipping the credential-path sandbox tests."
fi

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

set +e; out=$("$scripts/record-round.sh" "$run" 9 2>&1); code=$?; set -e
[ "$code" -eq 2 ] && ok "record-round: missing round-score exits 2" || bad "record-round missing (exit $code): $out"

echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
