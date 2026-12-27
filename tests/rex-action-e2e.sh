#!/usr/bin/env bash
# Runs the rex_status_info action on a real, isolated Rex server and evaluates the source_line it
# returns in bash, zsh and fish, from plugin directories whose names need shell quoting.
# Without a working fish, only the fish evaluation is skipped; its quoting is still decoded and checked.
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/rex-action-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail=0
ok() { echo "PASS $1"; }
bad() { fail=1; echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected: $2" "actual:   $3"; fi; }

# Run them rather than look them up: a mise shim can be on PATH with no version behind it.
zsh -f -c true 2>/dev/null || { echo "zsh is required" >&2; exit 2; }
have_fish=1
fish --no-config -c true 2>/dev/null || { have_fish=0; echo "SKIP evaluating in fish (no working fish on PATH)"; }

OUT=$HOME/out.json ERR=$HOME/err.txt
mkdir "$HOME/elsewhere"

# load DIR SETUP_ARGS: point init.lua at the plugin copy in DIR. SETUP_ARGS is Lua and may use `dir`.
load() {
  python3 -I - "$1" "$2" >"$HOME/init.lua" <<'PY' || exit 1
import sys
path, setup_args = sys.argv[1:]
quoted = '"' + path.replace("\\", "\\\\").replace('"', '\\"') + '"'
print(f"local dir = {quoted}")
print('package.path = dir .. "/lua/?.lua;" .. dir .. "/lua/?/init.lua;" .. package.path')
print(f'require("rex_status").setup({setup_args})')
PY
  rex config reload >/dev/null || { echo "rex config reload failed" >&2; exit 1; }
}
# call ARGS...: run the action; sets rc, and leaves stdout in $OUT and stderr in $ERR.
call() { rex do rex_status_info "$@" --json >"$OUT" 2>"$ERR"; rc=$?; }
field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "<missing>"))' "$OUT" "$1"; }

# evaluate SHELL: put source_line in a startup file, source that from an unrelated directory, and
# check that it defined the make wrapper.
evaluate() {
  field source_line >"$HOME/rc"
  (
    cd "$HOME/elsewhere" || exit 1
    case $1 in
      bash) bash --noprofile --norc -c '. "$1" && declare -F make' _ "$HOME/rc" ;;
      zsh) zsh -f -c '. "$1" && (( $+functions[make] ))' _ "$HOME/rc" ;;
      fish) fish --no-config -c 'source $argv[1]; and functions -q make' "$HOME/rc" ;;
    esac
  ) >"$HOME/eval.txt" 2>&1
}

# fish_word LINE: the path fish reads from `source WORD`. Unlike POSIX shells, fish treats \\ and \'
# as escapes inside single quotes. This keeps the quoting covered where fish is not installed.
fish_word() {
  python3 -I - "$1" <<'PY'
import sys
text, out, quoted, i = sys.argv[1][len("source "):], "", False, 0
while i < len(text):
    if text[i] == "\\" and (not quoted or text[i + 1] in "\\'"):
        i += 1
        out += text[i]
    elif text[i] == "'":
        quoted = not quoted
    else:
        out += text[i]
    i += 1
print("<unbalanced quotes>" if quoted else out)
PY
}

# check_dir NAME BASENAME SETUP_ARGS: each case gets its own parent directory, so a misquoted path
# cannot find another case's copy.
cases=0
check_dir() {
  local name=$1 dir shell
  cases=$((cases + 1))
  dir=$HOME/case$cases/$2
  mkdir -p "$dir"
  cp -R "$ROOT/lua" "$ROOT/shell" "$ROOT/bin" "$dir/"
  load "$dir" "$3"
  for shell in bash zsh fish; do
    call "shell=$shell"
    if [ "$rc" != 0 ]; then bad "$name: $shell: action succeeds" "$(cat "$ERR")"; continue; fi
    same "$name: $shell: paths" "$dir | $dir/bin | $dir/shell/rex-status.$shell" \
      "$(field plugin_dir) | $(field bin_dir) | $(field shell_script)"
    if [ "$shell" = fish ]; then
      same "$name: fish: quoting" "$dir/shell/rex-status.fish" "$(fish_word "$(field source_line)")"
      [ "$have_fish" = 1 ] || continue
    fi
    if evaluate "$shell"; then ok "$name: $shell: source_line loads the wrappers"
    else bad "$name: $shell: source_line loads the wrappers" "$(cat "$HOME/rc")" "$(cat "$HOME/eval.txt")"; fi
  done
}

AMBER_CTX='{}, { dir = dir, module_dir = dir }'
check_dir "plain path" "plugin" "$AMBER_CTX"
check_dir "space" "my plugin" "$AMBER_CTX"
check_dir "single quote" "it's" "$AMBER_CTX"
check_dir "backslash" "a\\b" "$AMBER_CTX"
check_dir "double backslash" "a\\\\b" "$AMBER_CTX"
check_dir "backslash before quote" "a\\'b" "$AMBER_CTX"
check_dir "expansion characters" "\$HOME \`id\` \"q\" *" "$AMBER_CTX"
check_dir "setup() without ctx" "no ctx" ""

# Arguments
load "$HOME/case1/plugin" "$AMBER_CTX"
version=$(sed -n 's/^M\.version = "\(.*\)"$/\1/p' "$ROOT/lua/rex_status/init.lua")
zsh_script=$HOME/case1/plugin/shell/rex-status.zsh
call
same "no arguments: exit status" 0 "$rc"
same "no arguments: version" "$version" "$(field version)"
same "no arguments: zsh is the default" "$zsh_script" "$(field shell_script)"
call shell=
same "empty shell: zsh is the default" "$zsh_script" "$(field shell_script)"
call --args '{"shell":null}'
same "null shell: zsh is the default" "$zsh_script" "$(field shell_script)"

# rejected NAME RC MESSAGE ARGS...
rejected() {
  local name=$1 want=$2 message=$3
  shift 3
  call "$@"
  same "$name: exit status" "$want" "$rc"
  same "$name: message" "$message" "$(head -n 1 "$ERR")"
  same "$name: no result" "" "$(cat "$OUT")"
}
rejected "unsupported shell" 1 "Error: unsupported shell 'tcsh': expected bash, zsh, or fish" shell=tcsh
rejected "path as shell" 1 "Error: unsupported shell '../x': expected bash, zsh, or fish" shell=../x
# Rex 1.0.1 passes JSON arguments of the wrong type through to the action.
rejected "number as shell" 1 "Error: unsupported shell '5': expected bash, zsh, or fish" --args '{"shell":5}'
rejected "false as shell" 1 "Error: unsupported shell 'false': expected bash, zsh, or fish" --args '{"shell":false}'
rejected "unknown argument" 2 'Error: no argument named "bogus"; the action takes shell?' bogus=1

[ "$fail" = 0 ] && echo "PASS rex-status action E2E (real Rex)" || echo "FAIL rex-status action E2E"
exit $fail
