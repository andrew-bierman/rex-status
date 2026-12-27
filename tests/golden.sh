#!/usr/bin/env bash
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/golden.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RUN=${REX_STATUS_RUN_DIR:-$HOME/.cache/rex-status/golden-run}
export TMPDIR=${TMPDIR:-$HOME/.cache/rex-status/tmp}
mkdir -p "$RUN" "$TMPDIR"
LABEL=${REX_STATUS_GOLDEN_LABEL:-rex-status-golden}
UPDATE=0
names=()
CREATED=()

for a in "$@"; do
  case $a in
    --update) UPDATE=1 ;;
    *)
      if [[ ! $a =~ ^[a-z][a-z0-9-]*$ || ! -f "$ROOT/tests/scenarios/$a.sh" ]]; then
        echo "Unknown golden scenario: $a" >&2
        exit 2
      fi
      names+=("$a")
      ;;
  esac
done
fail=0
if [ ${#names[@]} -eq 0 ]; then
  for f in "$ROOT"/tests/golden/*.txt; do
    [ -f "$ROOT/tests/scenarios/$(basename "$f" .txt).sh" ] || { echo "FAIL $(basename "$f"): golden file without a scenario"; fail=1; }
  done
  for f in "$ROOT"/tests/scenarios/*.sh; do names+=("$(basename "$f" .sh)"); done
fi

command -v rex >/dev/null || { echo "rex not found" >&2; exit 2; }
command -v bellwether >/dev/null || { echo "bellwether not found (run via: mise run test:golden)" >&2; exit 2; }
bellwether --version || exit 2
rex session ls >/dev/null 2>&1 || { echo "cannot reach a Rex server" >&2; exit 2; }

# Presets under test, isolated from the user's own ~/.config/bellwether.
XDG=$RUN/xdg
mkdir -p "$XDG/bellwether"
cp "$ROOT/presets/presets.toml" "$XDG/bellwether/presets.toml"

stop_events() {
  if [ -n "${EVPID:-}" ]; then
    kill "$EVPID" 2>/dev/null
    wait "$EVPID" 2>/dev/null
    EVPID=
  fi
}
cleanup() {
  stop_events
  for id in "${CREATED[@]:-}"; do [ -n "$id" ] && rex session kill "$id" >/dev/null 2>&1; done
  CREATED=()
}
trap cleanup EXIT
trap 'exit 130' INT TERM

SID= BLK= EV= EVPID=
send_line() { rex block send -s "$SID" -b "$BLK" "$1" >/dev/null && rex block send-key -s "$SID" -b "$BLK" enter >/dev/null; }
send_key() { rex block send-key -s "$SID" -b "$BLK" "$@" >/dev/null; }
capture_live_snapshot() {
  local path=$dir/$1.json
  rex block call -s "$SID" -b "$BLK" program_status >"$path" || return 1
  live_snapshots+=(--live-snapshot "$path")
}
# wait_report REGEX [SECONDS]: wait until a normalized line (id,state,progress,kind,app,msg; tab separated) matches
wait_report() {
  local re=$1 t=${2:-30} i
  for ((i = 0; i < t * 10; i++)); do
    python3 -I "$ROOT/tests/normalize.py" "$EV" --grep "$re" && return 0
    sleep 0.1
  done
  return 1
}

wait_prompt() {
  local log=$1 index=$2 i rc
  for ((i = 0; i < 100; i++)); do
    if [ -f "$log" ]; then
      rc=$(sed -n "${index}p" "$log")
      if [[ $rc =~ ^rc=[0-9]+$ ]]; then
        printf '%s\n' "$rc"
        return 0
      fi
    fi
    sleep 0.1
  done
  return 1
}

drive_scenario() {
  local name=$1 dir=$2 prompt=2 rc
  wait_prompt "$dir/rc.log" 1 >/dev/null || { echo "FAIL $name: initial prompt never arrived"; return 1; }
  if [ "$SCENARIO_SHELL" = zsh ]; then
    send_line "REX_STATUS=0 command bellwether emit working --progress 37 --title 'Fixture root' --app fixture --msg 'Seeded root'" &&
      wait_report '^\(root\)\tworking\t37\t-\tfixture\tSeeded root$' 10 &&
      [ "$(wait_prompt "$dir/rc.log" 2)" = rc=0 ] ||
      { echo "FAIL $name: root seed and setup prompt did not complete"; return 1; }
    prompt=3
  fi

  send_line "$SCENARIO_CMD" || { echo "FAIL $name: could not send target command"; return 1; }
  if declare -F scenario_drive >/dev/null; then
    scenario_drive || { echo "FAIL $name: scenario_drive timed out"; return 1; }
  fi
  wait_report "$SCENARIO_END" 40 || { echo "FAIL $name: end state never reported"; return 1; }
  rc=$(wait_prompt "$dir/rc.log" "$prompt") || { echo "FAIL $name: shell prompt never returned"; return 1; }
  if [ -n "$SCENARIO_RC" ] && [ "$rc" != "rc=$SCENARIO_RC" ]; then
    echo "FAIL $name: expected rc=$SCENARIO_RC, saw $rc"
    return 1
  fi
  printf '%s\n' "$rc" >"$dir/final-rc"
}

run_scenario() {
  local name=$1 rc dir shim_path=
  local -a live_snapshots=()
  dir=$RUN/$name
  rm -rf "$dir"; mkdir -p "$dir"
  unset -f scenario_drive
  SCENARIO_CMD='' SCENARIO_END='^\(root\)\t(done|error|idle)\t' SCENARIO_SHIM_COMMANDS=''
  SCENARIO_SHELL=bash SCENARIO_SLOW_STATE='' SCENARIO_RC=''
  # shellcheck disable=SC1090
  . "$ROOT/tests/scenarios/$name.sh" || return 1
  EV=$dir/events.jsonl
  if [ -n "$SCENARIO_SHIM_COMMANDS" ]; then
    shim_path=$(REX_STATUS_COMMANDS="$SCENARIO_SHIM_COMMANDS" "$ROOT/shell/install-shims.sh" "$dir/shims") ||
      { echo "FAIL $name: cannot install shims"; return 1; }
  fi

  local -a shell_args
  case $SCENARIO_SHELL in
    bash) shell_args=(bash --noprofile --rcfile "$ROOT/tests/golden-rc.bash" -i) ;;
    zsh)
      command -v zsh >/dev/null || { echo "FAIL $name: zsh not found on PATH"; return 1; }
      cp "$ROOT/tests/golden-rc.zsh" "$dir/.zshrc" || return 1
      shell_args=(zsh -d -i)
      SCENARIO_END="^shell/last\t$SCENARIO_SLOW_STATE\t"
      ;;
  esac

  local json
  json=$(rex session new "$LABEL" --keep-open --json --cwd "$ROOT" -- \
    env REX_STATUS_ROOT="$ROOT" REX_STATUS_RC_LOG="$dir/rc.log" ZDOTDIR="$dir" REX_STATUS_TEST_SHIMS="$shim_path" \
    PATH="$ROOT/tests/fake-bin:$PATH" XDG_CONFIG_HOME="$XDG" "${shell_args[@]}") ||
    { echo "FAIL $name: cannot create session"; return 1; }
  SID=$(printf '%s' "$json" | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["session_id"])') || return 1
  CREATED+=("$SID")
  BLK=$(rex block ls -s "$SID" --json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["blocks"][0]["block_id"])') || return 1

  rex events -s "$SID" --json >"$EV" 2>"$dir/events.err" &
  EVPID=$!
  local i bad=0
  for ((i = 0; i < 100; i++)); do grep -q client_connected "$EV" && break; sleep 0.1; done
  if [ "$i" -eq 100 ]; then
    echo "FAIL $name: event subscription never connected"
    bad=1
  elif drive_scenario "$name" "$dir"; then
    sleep 1.2   # let trailing events (program_status_removed, ...) arrive
    rex block call -s "$SID" -b "$BLK" program_status >"$dir/snapshot.json" 2>"$dir/snapshot.err" || bad=1
    rc=$(cat "$dir/final-rc")
  else
    bad=1
  fi
  rex block capture -s "$SID" -b "$BLK" >"$dir/screen.txt" 2>&1
  stop_events
  if rex session kill "$SID" >/dev/null 2>&1; then
    CREATED=("${CREATED[@]/$SID}")
  else
    echo "FAIL $name: could not remove fixture session"
    bad=1
  fi

  if [ "$bad" = 1 ]; then
    echo "FAIL $name: incomplete run; golden file not compared or updated"
    echo "--- $name: reports so far"
    REX_STATUS_ROOT="$ROOT" python3 -I "$ROOT/tests/normalize.py" "$EV" --name "$name"
    echo "--- $name: screen, shell statuses and stderr"
    cat "$dir/screen.txt" "$dir/rc.log" "$dir"/*.err 2>/dev/null
    echo "---"
    return 1
  fi
  REX_STATUS_ROOT="$ROOT" python3 -I "$ROOT/tests/normalize.py" "$EV" \
    ${live_snapshots[@]+"${live_snapshots[@]}"} --snapshot "$dir/snapshot.json" --rc "$rc" --name "$name" --slow-state "$SCENARIO_SLOW_STATE" \
    >"$dir/actual.txt" || return 1
  local golden=$ROOT/tests/golden/$name.txt
  if [ "$UPDATE" = 1 ]; then
    cp "$dir/actual.txt" "$golden"; echo "UPDATED $name"; return 0
  fi
  if [ ! -f "$golden" ]; then echo "FAIL $name: no golden file (run with --update)"; return 1; fi
  if diff -u "$golden" "$dir/actual.txt" >"$dir/diff.txt"; then echo "PASS $name"; else echo "FAIL $name"; cat "$dir/diff.txt"; return 1; fi
}

for n in "${names[@]}"; do run_scenario "$n" || fail=1; done
exit $fail
