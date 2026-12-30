#!/usr/bin/env bash
# rex-status-doctor against a throwaway HOME and a PATH that holds only fakes and a few system
# tools, so nothing installed on this machine changes the result. No Rex, no bellwether, no network.
#   tests/doctor.sh
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
DOC=$ROOT/bin/rex-status-doctor
run_root=${REX_STATUS_RUN_DIR:-$HOME/.cache/rex-status/golden-run}
mkdir -p -- "$run_root" || exit 2
RUN=$(mktemp -d "$run_root/doctor.XXXXXX") || exit 2
RUN=$(cd "$RUN" && pwd -P)
export TMPDIR=$RUN
trap 'rm -rf -- "$RUN"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The real interpreter: a version manager's shim would not run under the throwaway HOME.
PY=$(python3 -I -c 'import sys; print(sys.executable)') || { echo "tests/doctor.sh: needs python3" >&2; exit 2; }

pass=0 failed=0
ok() { pass=$((pass + 1)); echo "PASS $1"; }
bad() { failed=$((failed + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# Runs a command with a pseudo-terminal on stdin, stdout and stderr, so the terminal check sees
# what a user's shell would give it. Prints the output and keeps the exit status.
cat >"$RUN/on-pty.py" <<'PY'
import os, pty, subprocess, sys

master, slave = pty.openpty()
child = subprocess.Popen(sys.argv[1:], stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
os.close(slave)
output = b""
while True:
    try:
        chunk = os.read(master, 65536)
    except OSError:  # Linux reports EIO once the child has closed its side
        break
    if not chunk:
        break
    output += chunk
status = child.wait()
sys.stdout.buffer.write(output.replace(b"\r\n", b"\n"))
sys.exit(status if status >= 0 else 128 - status)
PY

# System tools the doctor may call. `sleep` is faked below.
SYS=$RUN/sys
mkdir -- "$SYS"
for tool in bash sh sed grep readlink; do
  tool_path=$(type -P "$tool") || { echo "tests/doctor.sh: needs $tool" >&2; exit 2; }
  ln -s -- "$tool_path" "$SYS/$tool"
done

H=$RUN/home BIN=$RUN/bin LOG=$RUN/emit.log
fake() { cat >"$BIN/$1" && chmod 755 "$BIN/$1"; } # NAME, script on stdin

# A healthy setup: every fake present, bash snippet sourced, presets copied.
fresh() {
  rm -rf -- "$H" "$BIN" "$LOG"
  mkdir -p -- "$H/.config/bellwether" "$BIN"
  : >"$LOG"
  printf 'alias ll="ls -l"\nsource %s/shell/rex-status.bash\n' "$ROOT" >"$H/.bashrc"
  cp -- "$ROOT/presets/presets.toml" "$H/.config/bellwether/presets.toml"
  fake bellwether <<'SH'
#!/bin/sh
case $1 in
  --version) echo "${FAKE_BW_VERSION-bellwether 0.1.2}"; exit "${FAKE_BW_EXIT:-0}" ;;
  emit) printf '%s\n' "$*" >>"$FAKE_BW_LOG"; exit "${FAKE_BW_EMIT_EXIT:-0}" ;;
esac
exit 64
SH
  fake rex <<'SH'
#!/bin/sh
[ "$1" = version ] || exit 64
echo 'rex 1.0.1'; echo 'second line'
exit "${FAKE_REX_EXIT:-0}"
SH
  fake sleep <<'SH'
#!/bin/sh
printf 'sleep %s\n' "$*" >>"$FAKE_BW_LOG"
[ -z "${FAKE_SLEEP_SIGNAL:-}" ] || kill -s "$FAKE_SLEEP_SIGNAL" "$PPID"
exit 0
SH
  printf '#!/bin/sh\nexit 0\n' | fake gh
  printf '#!/bin/sh\nexit 0\n' | fake python3
}

clean_env=(env -i HOME="$H" SHELL=/bin/bash LC_ALL=C PATH="$BIN:$SYS" FAKE_BW_LOG="$LOG")
rc=0
# [VAR=VALUE...] "$DOC" [argument...]: later assignments override the clean environment.
run() { "$PY" -I "$RUN/on-pty.py" "${clean_env[@]}" "$@" >"$RUN/out" 2>&1; rc=$?; }

# check NAME WANT_RC PATTERN...: an extended regex that some line must match, `!REGEX` that no
# line may match, or `=TEXT` for text that must appear literally.
check() {
  local name=$1 want=$2 pattern problems=
  shift 2
  [ "$rc" = "$want" ] || problems="$problems [exit $rc, want $want]"
  for pattern in "$@"; do
    case $pattern in
      '!'*) if grep -Eq -- "${pattern#?}" "$RUN/out"; then problems="$problems [unexpected: ${pattern#?}]"; fi ;;
      '='*) grep -Fq -- "${pattern#?}" "$RUN/out" || problems="$problems [missing: ${pattern#?}]" ;;
      *) grep -Eq -- "$pattern" "$RUN/out" || problems="$problems [missing: $pattern]" ;;
    esac
  done
  if [ -z "$problems" ]; then ok "$name"; else bad "$name" "$problems" "$(cat "$RUN/out")"; fi
}
no_problems='!^(warn|fail)  '

# --- healthy setup, and the promise that a run changes nothing
listing() { (cd "$H" && find . | sort && find . -type f -exec cksum {} + | sort); }
fresh
before=$(listing)
run "$DOC"
check "healthy setup: exit 0, no warn or fail" 0 "$no_problems" \
  '^ok    bellwether: 0\.1\.2 ' '^ok    opt-out: ' '^ok    terminal: ' '^ok    snippet: .* line 2 ' \
  '^ok    presets: ' '^ok    path-shims: none on PATH' '^ok    rex: rex 1\.0\.1 ' '!second line' \
  '^ok    gh: ' '^ok    python3: ' '!allowlist' '!emit-test' '^0 failed, 0 warnings$'
if [ ! -s "$LOG" ]; then ok "no report is sent without --emit-test"; else bad "no report is sent without --emit-test" "$(cat "$LOG")"; fi
run "$DOC" --emit-test
rm -f -- "$H/.config/bellwether/presets.toml" "$H/.bashrc"
missing_before=$(listing)
run "$DOC" zsh
if [ -n "$before" ] && [ "$missing_before" = "$(listing)" ]; then
  ok "missing files under HOME are not created"
else bad "missing files under HOME are not created" "$(listing)"; fi
fresh
run "$DOC" --emit-test
if [ "$before" = "$(listing)" ]; then ok "no file under HOME is created or modified"
else bad "no file under HOME is created or modified" "before:" "$before" "after:" "$(listing)"; fi

# --- bellwether
fresh
rm -- "$BIN/bellwether"
run "$DOC"
check "bellwether missing: fail, exit 1, install hint" 1 "^fail  bellwether: 'bellwether' not found" \
  '=mise use -g "github:bscott/bellwether@0.1.2"' '^1 failed, 0 warnings$'

fresh
run FAKE_BW_EXIT=1 FAKE_BW_VERSION='mise ERROR no version is set' "$DOC"
check "bellwether found but --version fails (mise shim): fail, names the directory and the error" 1 \
  "=--version exits 1 in $(pwd -P): mise ERROR no version is set" '=mise use -g'

for v in 0.1.1 0.0.9; do
  run FAKE_BW_VERSION="bellwether $v" "$DOC"
  check "bellwether $v: warn, older than tested" 0 "^warn  bellwether: $v .*older than the tested 0\\.1\\.2"
done
for v in 0.1.2 0.1.10 0.2.0 1.0.0 0.08.09; do
  run FAKE_BW_VERSION="bellwether $v" "$DOC"
  check "bellwether $v: ok" 0 "^ok    bellwether: $v " "$no_problems"
done
run FAKE_BW_VERSION='bellwether dev' "$DOC"
check "bellwether with no readable version: warn" 0 '^warn  bellwether: .*not readable'

run REX_STATUS_BELLWETHER="$RUN/nowhere/bellwether" "$DOC"
check "REX_STATUS_BELLWETHER points nowhere: fail, but the wrappers' bellwether is ok" 1 \
  '^fail  bellwether: .*\(REX_STATUS_BELLWETHER\) not found, so ci-wait sends no reports$' \
  '=unset it to use bellwether on PATH' '!every command runs unwrapped' '!mise use -g' \
  '^ok    wrapper-bellwether: 0\.1\.2 '
mkdir -p -- "$RUN/custom"
mv -- "$BIN/bellwether" "$RUN/custom/bw"
run REX_STATUS_BELLWETHER="$RUN/custom/bw" "$DOC"
check "REX_STATUS_BELLWETHER works but the wrappers have no bellwether: fail" 1 \
  '^ok    bellwether: 0\.1\.2 ' '^fail  wrapper-bellwether: '

# --- opt-outs
fresh
run BELLWETHER=0 "$DOC"
check "BELLWETHER=0: warn, exit 0" 0 '^warn  opt-out: BELLWETHER=0 ' '!opt-out: REX_STATUS' '^0 failed, 1 warnings$'
run REX_STATUS=0 "$DOC"
check "REX_STATUS=0: warn, exit 0" 0 '^warn  opt-out: REX_STATUS=0 ' '!opt-out: BELLWETHER'
run BELLWETHER=1 REX_STATUS=1 "$DOC"
check "other values do not opt out" 0 "$no_problems"

# --- terminals
"${clean_env[@]}" "$DOC" </dev/null >"$RUN/out" 2>"$RUN/err"; rc=$?
check "no terminal on any fd: one warn each, exit 0" 0 '^warn  terminal: stdin \(fd 0\)' \
  '^warn  terminal: stdout \(fd 1\)' '^warn  terminal: stderr \(fd 2\)' '=only when stdin, stdout and stderr are all terminals'
# shellcheck disable=SC2016
run DOC="$DOC" ERR="$RUN/err" bash -c '"$DOC" 2>"$ERR"'
check "only stderr redirected: one warn" 0 '^warn  terminal: stderr' '!terminal: std(in|out) \(fd'

# --- shell snippet
fresh
rm -- "$H/.bashrc"
run "$DOC"
check "bash rc missing: warn with the exact source line" 0 '^warn  snippet: no line in .*/\.bashrc ' \
  "=source '$ROOT/shell/rex-status.bash'"
while IFS= read -r line; do
  printf '%s\n' "$line" >"$H/.bashrc"
  run "$DOC"
  check "rc line does not count: ${line:-<empty>}" 0 '^warn  snippet: '
done <<'LINES'

# source ~/.local/share/rex-status/shell/rex-status.bash
echo hi # source ~/rex-status/shell/rex-status.bash
source ~/rex-status/shell/rex-status.zsh
source ~/rex-status/shell/rex-status.bash.bak
echo rex-status.bash
LINES
while IFS= read -r line; do
  printf '%s\n' "$line" >"$H/.bashrc"
  run "$DOC"
  check "rc line counts: $line" 0 '^ok    snippet: .* line 1 '
done <<'LINES'
source ~/.local/share/rex-status/shell/rex-status.bash
  . "$HOME/rex-status/shell/rex-status.bash" # tab status
[ -f ~/rs/shell/rex-status.bash ] && . ~/rs/shell/rex-status.bash
REX_STATUS_COMMANDS=make; source '/opt/my tools/shell/rex-status.bash'; echo ready
LINES

fresh
run "$DOC" zsh
check "zsh rc without the line: warn" 0 "=$H/.zshrc" "=source '$ROOT/shell/rex-status.zsh'" '^warn  snippet: '
printf 'source %s/shell/rex-status.zsh\n' "$ROOT" >"$H/.zshrc"
run "$DOC" zsh
check "zsh rc with the line: ok" 0 "$no_problems" '^ok    snippet: .*/\.zshrc line 1 '
run SHELL=/usr/bin/zsh "$DOC"
check "the shell defaults to \$SHELL" 0 "$no_problems" '^ok    snippet: .*/\.zshrc line 1 '
run ZDOTDIR="$H/zdot" "$DOC" zsh
check "ZDOTDIR is honoured: its missing .zshrc warns" 0 '^warn  snippet: ' "=$H/zdot/.zshrc"
mkdir -- "$H/zdot"
mv -- "$H/.zshrc" "$H/zdot/.zshrc"
run ZDOTDIR="$H/zdot" "$DOC" zsh
check "ZDOTDIR is honoured: its .zshrc is ok" 0 "$no_problems" '^ok    snippet: .*/zdot/\.zshrc line 1 '

run "$DOC" fish
check "fish config without the line: warn" 0 '^warn  snippet: ' "=$H/.config/fish/config.fish" \
  "=source '$ROOT/shell/rex-status.fish'"
mkdir -- "$H/.config/fish"
printf 'if status is-interactive\n    source %s/shell/rex-status.fish\nend\n' "$ROOT" >"$H/.config/fish/config.fish"
run "$DOC" fish
check "fish config with the line: ok" 0 "$no_problems" '^ok    snippet: .*/config\.fish line 2 '
run SHELL=/usr/bin/nu "$DOC"
check "a \$SHELL without a snippet: warn, exit 0" 0 "^warn  snippet: no snippet for 'nu'"

# --- allowlist
fresh
run REX_STATUS_COMMANDS='make  g++ py.test' "$DOC"
check "valid REX_STATUS_COMMANDS is printed" 0 "$no_problems" '^ok    allowlist: .*: make g\+\+ py\.test$'
run REX_STATUS_COMMANDS='make rm;ls * ..' "$DOC"
check "invalid names warn and are not expanded" 0 "=invalid names: 'rm;ls' '*' '..' (in: make rm;ls * ..)"
run REX_STATUS_COMMANDS='  ' "$DOC"
check "blank REX_STATUS_COMMANDS warns" 0 '^warn  allowlist: .*blank'

# --- presets
fresh
printf '\n[mine]\n' >>"$H/.config/bellwether/presets.toml"
run "$DOC"
check "presets differ: warn with the diff command" 0 '^warn  presets: .* differs ' \
  "=diff '$H/.config/bellwether/presets.toml' '$ROOT/presets/presets.toml'"
rm -- "$H/.config/bellwether/presets.toml"
run "$DOC"
check "presets missing: warn with the copy command" 0 '^warn  presets: .*no percent or prompt detection' \
  "=cp '$ROOT/presets/presets.toml' '$H/.config/bellwether/presets.toml'"
mkdir -p -- "$H/xdg/bellwether"
cp -- "$ROOT/presets/presets.toml" "$H/xdg/bellwether/presets.toml"
run XDG_CONFIG_HOME="$H/xdg" "$DOC"
check "presets under XDG_CONFIG_HOME: ok" 0 "$no_problems" '^ok    presets: .*/xdg/bellwether/'

# --- PATH shims, laid out by the real installer
fresh
shims=$(REX_STATUS_COMMANDS='make npm' "$ROOT/shell/install-shims.sh" "$RUN/shims") || bad "install-shims.sh failed"
mkdir -- "$RUN/other"
printf '#!/bin/sh\nexit 0\n' >"$RUN/other/make"
chmod 755 "$RUN/other/make"
run PATH="$shims:$RUN/other:$BIN:$SYS" "$DOC"
check "shims first on PATH: ok" 0 "$no_problems" "=$shims (2 commands)"
run PATH="$RUN/other:$shims:$BIN:$SYS" "$DOC"
check "a shadowed shim: warn, names the command in front" 0 "=warn  path-shims: $shims comes after" \
  "=$RUN/other/make" '!/npm' "=export PATH='$shims':\"\$PATH\""
run PATH="$shims:$RUN/other:$shims:$BIN:$SYS" "$DOC"
check "a repeated shim directory is reported once and is not shadowed" 0 "$no_problems"
if [ "$(grep -c 'path-shims: ' "$RUN/out")" = 1 ]; then ok "one path-shims line for a repeated directory"
else bad "one path-shims line for a repeated directory" "$(cat "$RUN/out")"; fi

# --- rex and the ci-wait helpers
fresh
run FAKE_REX_EXIT=1 "$DOC"
check "rex version fails: warn" 0 '^warn  rex: .* version failed'
rm -- "$BIN/rex" "$BIN/gh" "$BIN/python3"
run "$DOC"
check "rex, gh and python3 missing: three warnings, exit 0" 0 '^warn  rex: ' '=remote pane' \
  '^warn  gh: .*127' '^warn  python3: ' '^0 failed, 3 warnings$'

# --- --emit-test
want_log() { # NAME WANT
  local got
  got=$(cat "$LOG")
  if [ "$got" = "$2" ]; then ok "$1"; else bad "$1" "got:" "$got" "want:" "$2"; fi
}
working='emit working --app rex-status --id rex-status-doctor --msg=rex-status-doctor test'
clear='emit clear --app rex-status --id rex-status-doctor'
fresh
run "$DOC" --emit-test
check "--emit-test: ok" 0 "$no_problems" '^ok    emit-test: ' '=Look at this tab now'
want_log "--emit-test sends one working, waits, then one clear" "$working
sleep 2
$clear"
fresh
run REX_STATUS_EMIT_ARGS='--stdout --quiet' "$DOC" --emit-test bash
want_log "REX_STATUS_EMIT_ARGS is passed to both reports" "$working --stdout --quiet
sleep 2
$clear --stdout --quiet"
fresh
run FAKE_SLEEP_SIGNAL=TERM "$DOC" --emit-test
check "SIGTERM during --emit-test: exit 143" 143
want_log "SIGTERM during --emit-test still clears the record" "$working
sleep 2
$clear"
fresh
run FAKE_BW_EMIT_EXIT=3 "$DOC" --emit-test
check "bellwether emit fails: fail, exit 1" 1 '^fail  emit-test: .*working exits 3, clear exits 3'
fresh
run BELLWETHER=0 "$DOC" --emit-test
check "--emit-test with BELLWETHER=0: warn, not sent" 0 '^warn  emit-test: not sent'
want_log "--emit-test with BELLWETHER=0 sends nothing" ''
run FAKE_BW_EXIT=1 "$DOC" --emit-test
check "--emit-test without a working bellwether: fail, not sent" 1 '^fail  emit-test: not sent'
want_log "--emit-test without a working bellwether sends nothing" ''

# --- usage, symlinks
fresh
run "$DOC" --help
check "--help prints usage and exits 0" 0 '^rex-status-doctor: say why' '=--emit-test' '!^set -u' '!^ok '
run "$DOC" tcsh
check "unknown shell argument: exit 2" 2 "=no snippet for 'tcsh' (have: bash, zsh, fish)" '!^ok '
run "$DOC" ''
check "empty shell argument: exit 2" 2 '!^ok '
run "$DOC" --nope
check "unknown option: exit 2" 2 '=unknown option --nope' '!^ok '
run "$DOC" bash zsh
check "two shells: exit 2" 2 '=unexpected argument zsh' '!^ok '
ln -s -- "$DOC" "$BIN/rex-status-doctor"
run rex-status-doctor
check "through a symlink on PATH it still finds its checkout" 0 "$no_problems"
rm -- "$BIN/rex-status-doctor" "$H/.bashrc"
cp -- "$DOC" "$BIN/rex-status-doctor"
run rex-status-doctor
check "copied out of the checkout: warns, prints no path that does not exist" 0 \
  '=Run shell/install.sh bash in your rex-status checkout' '^warn  presets: .*to compare it with' \
  "!source '"

echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
