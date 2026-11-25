#!/usr/bin/env bash
# Golden-file harness: for each scenario in tests/scenarios/, create a throwaway Rex session
# (label "rex-status-golden", --keep-open) running an interactive bash that has the rex-status
# wrapper loaded, type the wrapped command into it, record `rex events -s SESSION --json`
# and `rex block call program_status`, and diff the normalized ordered list against
# tests/golden/NAME.txt.
#
#   tests/golden.sh                 run all scenarios
#   tests/golden.sh success cancel  run some
#   tests/golden.sh --update ...    rewrite golden files (review the git diff!)
#   tests/golden.sh --cleanup       kill leftover sessions labelled exactly "rex-status-golden"
#
# Safe to re-run: every session it creates is killed on exit (trap), it only ever touches
# sessions it created itself, scratch lives in ~/.cache/rex-status/golden-run, and it never
# focuses, moves or opens anything. Needs: rex (with a reachable server), bellwether, python3.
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
    --cleanup)
      rex session ls --json | python3 -I -c '
import json, sys
for s in json.load(sys.stdin)["sessions"]:
    if s.get("label") == "'"$LABEL"'":
        print(s.get("session_id") or s.get("id"))' | while read -r id; do echo "killing leftover $id"; rex session kill "$id"; done
      exit 0 ;;
    *) names+=("$a") ;;
  esac
done
if [ ${#names[@]} -eq 0 ]; then
  for f in "$ROOT"/tests/scenarios/*.sh; do names+=("$(basename "$f" .sh)"); done
fi

command -v rex >/dev/null || { echo "rex not found" >&2; exit 2; }
command -v bellwether >/dev/null || { echo "bellwether not found (run via: mise run test:golden)" >&2; exit 2; }
rex session ls >/dev/null 2>&1 || { echo "cannot reach a Rex server" >&2; exit 2; }

# Presets under test, isolated from the user's own ~/.config/bellwether.
XDG=$RUN/xdg
mkdir -p "$XDG/bellwether"
cp "$ROOT/presets/presets.toml" "$XDG/bellwether/presets.toml"

cleanup() {
  [ -n "${EVPID:-}" ] && kill "$EVPID" 2>/dev/null
  for id in "${CREATED[@]:-}"; do [ -n "$id" ] && rex session kill "$id" >/dev/null 2>&1; done
  CREATED=()
}
trap cleanup EXIT
trap 'exit 130' INT TERM

SID= BLK= EV= EVPID=
send_line() { rex block send -s "$SID" -b "$BLK" "$1" >/dev/null && rex block send-key -s "$SID" -b "$BLK" enter >/dev/null; }
send_key() { rex block send-key -s "$SID" -b "$BLK" "$@" >/dev/null; }
# wait_report REGEX [SECONDS]: wait until a normalized line (id,state,progress,kind,app,msg; tab separated) matches
wait_report() {
  local re=$1 t=${2:-30} i
  for ((i = 0; i < t * 10; i++)); do
    python3 -I "$ROOT/tests/normalize.py" "$EV" --grep "$re" && return 0
    sleep 0.1
  done
  return 1
}

run_scenario() {
  local name=$1 rc dir
  dir=$RUN/$name
  rm -rf "$dir"; mkdir -p "$dir"
  unset -f scenario_drive
  SCENARIO_CMD='' SCENARIO_END='^\(root\)\t(done|error|idle)\t'
  # shellcheck disable=SC1090
  . "$ROOT/tests/scenarios/$name.sh"
  EV=$dir/events.jsonl

  local json
  json=$(rex session new "$LABEL" --keep-open --json --cwd "$ROOT" -- \
    env REX_STATUS_ROOT="$ROOT" REX_STATUS_RC_LOG="$dir/rc.log" PATH="$ROOT/tests/fake-bin:$PATH" XDG_CONFIG_HOME="$XDG" \
    bash --noprofile --rcfile "$ROOT/tests/golden-rc.bash" -i) || { echo "FAIL $name: cannot create session"; return 1; }
  SID=$(printf '%s' "$json" | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["session_id"])')
  CREATED+=("$SID")
  BLK=$(rex block ls -s "$SID" --json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["blocks"][0]["block_id"])')

  rex events -s "$SID" --json >"$EV" 2>"$dir/events.err" &
  EVPID=$!
  local i
  for ((i = 0; i < 100; i++)); do grep -q client_connected "$EV" 2>/dev/null && break; sleep 0.1; done

  local bad=0   # set when any wait times out; such a run is never recorded as golden
  send_line "$SCENARIO_CMD"
  if declare -F scenario_drive >/dev/null; then scenario_drive || { echo "FAIL $name: scenario_drive timed out"; bad=1; }; fi
  if ! wait_report "$SCENARIO_END" 40; then echo "FAIL $name: end state never reported"; bad=1; fi
  sleep 1.2   # let trailing events (program_status_removed, ...) arrive
  rex block call -s "$SID" -b "$BLK" program_status >"$dir/snapshot.json" 2>"$dir/snapshot.err"
  # exit status of the command, from the shell itself: golden-rc.bash logs "rc=N" at every prompt.
  # The first line is the initial prompt; the second is the prompt after the wrapped command.
  for ((i = 0; i < 100; i++)); do [ "$(wc -l <"$dir/rc.log" 2>/dev/null || echo 0)" -ge 2 ] && break; sleep 0.1; done
  rc=$(sed -n 2p "$dir/rc.log" 2>/dev/null)
  if [ -z "$rc" ]; then rc=rc=unknown; echo "FAIL $name: shell prompt never returned"; bad=1; fi
  rex block capture -s "$SID" -b "$BLK" >"$dir/screen.txt" 2>&1
  kill "$EVPID" 2>/dev/null; wait "$EVPID" 2>/dev/null; EVPID=
  rex session kill "$SID" >/dev/null 2>&1
  CREATED=("${CREATED[@]/$SID}")

  REX_STATUS_ROOT="$ROOT" python3 -I "$ROOT/tests/normalize.py" "$EV" --snapshot "$dir/snapshot.json" --rc "$rc" --name "$name" >"$dir/actual.txt"
  [ "$bad" = 1 ] && { echo "FAIL $name: incomplete run; golden file not compared or updated"; return 1; }
  local golden=$ROOT/tests/golden/$name.txt
  if [ "$UPDATE" = 1 ]; then
    cp "$dir/actual.txt" "$golden"; echo "UPDATED $name"; return 0
  fi
  if [ ! -f "$golden" ]; then echo "FAIL $name: no golden file (run with --update)"; return 1; fi
  if diff -u "$golden" "$dir/actual.txt" >"$dir/diff.txt"; then echo "PASS $name"; else echo "FAIL $name"; cat "$dir/diff.txt"; return 1; fi
}

fail=0
for n in "${names[@]}"; do run_scenario "$n" || fail=1; done
exit $fail
