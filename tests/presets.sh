#!/usr/bin/env bash
# Replays every fixture in tests/presets.tsv through `bellwether run --pty --stdout` under the
# command name that should select its preset, using presets/presets.toml in an isolated
# XDG_CONFIG_HOME, and compares the reports with tests/golden/presets/NAME.txt.
#
# *.raw fixtures are real captures (tests/capture-fixtures.sh); *.synthetic.raw are hand-written
# because docker (no daemon access here) and nix (not installed) could not be run.
#
#   tests/presets.sh [--update] [fixture-substring ...]
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RUN=${REX_STATUS_RUN_DIR:-$HOME/.cache/rex-status/golden-run}/presets
export TMPDIR=${TMPDIR:-$HOME/.cache/rex-status/tmp}
UPDATE=0 filters=()
for a in "$@"; do if [ "$a" = --update ]; then UPDATE=1; else filters+=("$a"); fi; done
command -v bellwether >/dev/null || { echo "bellwether not found (run via mise)" >&2; exit 2; }

rm -rf "$RUN"; mkdir -p "$RUN/bin" "$RUN/xdg/bellwether" "$ROOT/tests/golden/presets"
cp "$ROOT/presets/presets.toml" "$RUN/xdg/bellwether/presets.toml"
# bellwether rejects a malformed presets file before running anything, so this is also a syntax check.

fmt() { python3 -I -c '
import json, sys
last = None
for line in sys.stdin:
    line = line.strip()
    if not line.startswith("{"):
        continue
    r = json.loads(line)
    msg = r.get("msg", "-") if r["state"] == "blocked" else "-"
    row = "{}\t{}\t{}\t{}".format(r["state"], r.get("progress", "-"), r.get("kind", "-"), msg)
    if row != last:
        print(row)
    last = row'; }

# replay: run the current $fixture/$cmd/$opts through bellwether into $RUN/$name.txt
replay() {
  # shellcheck disable=SC2086
  XDG_CONFIG_HOME=$RUN/xdg bellwether run --pty --stdout -- "$RUN/bin/$cmd" "$ROOT/tests/fixtures/$fixture" $opts </dev/null 2>"$RUN/$name.err" |
    bellwether decode | fmt >"$RUN/$name.txt"
}

loose_ok() { python3 -I - "$1" <<'PY'
import sys
rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1])]
prog = [int(r[1]) for r in rows if r[0] == "working" and r[1] != "-"]
ok = (rows[0][0] == "working" and rows[-1][0] == "done" and prog == sorted(prog)
      and len(set(prog)) >= 5 and prog[-1] == 100)
sys.exit(0 if ok else 1)
PY
}

fail=0 ran=0
while IFS=$'\t' read -r -u 3 fixture cmd opts mode; do
  case $fixture in '#'* | '') continue ;; esac
  name="${fixture%.raw}@$cmd"
  if [ ${#filters[@]} -gt 0 ]; then
    hit=0; for f in "${filters[@]}"; do case $name in *"$f"*) hit=1 ;; esac; done
    [ $hit = 1 ] || continue
  fi
  ln -sf "$ROOT/tests/replay.py" "$RUN/bin/$cmd"
  golden=$ROOT/tests/golden/presets/$name.txt
  replay
  # Replay timing sits near bellwether's 200 ms progress throttle and 150 ms prompt-stability
  # window, so a loaded machine can drop records. Retry a mismatch once before failing.
  if [ "$UPDATE" != 1 ] && { if [ "${mode:-}" = loose ]; then ! loose_ok "$RUN/$name.txt"; else [ -f "$golden" ] && ! diff -q "$golden" "$RUN/$name.txt" >/dev/null; fi; }; then
    echo "RETRY $name (timing-sensitive replay differed; running once more)"
    replay
  fi
  ran=$((ran + 1))
  if [ "${mode:-}" = loose ]; then
    # Replayed in bursts (--stride), so which intermediate percentages survive bellwether's 200 ms
    # throttle varies run to run. Assert the shape instead: working first, done last, percentages
    # never go backwards, at least 5 distinct values, and 100 is reached.
    if loose_ok "$RUN/$name.txt"
    then echo "PASS $name (loose: shape only)"; else echo "FAIL $name (loose)"; cat "$RUN/$name.txt"; fail=1; fi
    rm -f "$golden"
    continue
  fi
  if [ "$UPDATE" = 1 ]; then cp "$RUN/$name.txt" "$golden"; echo "UPDATED $name"; continue; fi
  if [ ! -f "$golden" ]; then echo "FAIL $name: no golden (run with --update)"; fail=1; continue; fi
  if diff -u "$golden" "$RUN/$name.txt" >"$RUN/$name.diff"; then echo "PASS $name"; else echo "FAIL $name"; cat "$RUN/$name.diff"; fail=1; fi
done 3<"$ROOT/tests/presets.tsv"
[ "$ran" -gt 0 ] || { echo "no fixtures matched" >&2; exit 2; }
exit $fail
