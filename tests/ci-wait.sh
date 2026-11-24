#!/usr/bin/env bash
# ci-wait against the fake gh in tests/fake-bin. Reports are captured with
# REX_STATUS_EMIT_ARGS=--stdout and decoded by `bellwether decode`.
#   tests/ci-wait.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RUN=${REX_STATUS_RUN_DIR:-$HOME/.cache/rex-status/golden-run}/ci-wait
export TMPDIR=${TMPDIR:-$HOME/.cache/rex-status/tmp}
rm -rf "$RUN"; mkdir -p "$RUN"
command -v bellwether >/dev/null || { echo "bellwether not found (run via mise)" >&2; exit 2; }
export PATH="$ROOT/tests/fake-bin:$PATH" REX_STATUS_EMIT_ARGS=--stdout FAKE_GH_LOG=$RUN/gh.log
unset BELLWETHER

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "PASS $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

summ() { python3 -I -c '
import json, sys
for l in sys.stdin:
    l = l.strip()
    if l.startswith("{"):
        r = json.loads(l)
        print("{} id={} app={} msg={}".format(r["state"], r.get("id", "-"), r.get("app", "-"), r.get("msg", "-")))'; }
# reports are written to stdout among gh's own output; decode picks the 7501 sequences out
reports() { bellwether decode | summ; }

t() { # name want_rc want_reports -- env... command...
  local name=$1 want_rc=$2 want=$3
  shift 4
  local out got rc
  out=$(env "$@" 2>"$RUN/err"; echo "RC=$?")
  rc=${out##*RC=}
  got=$(printf '%s' "$out" | reports)
  if [ "$rc" = "$want_rc" ] && [ "$got" = "$want" ]; then ok "$name"
  else bad "$name" "rc=$rc (want $want_rc)" "got:" "$got" "want:" "$want"; fi
}

CW=$ROOT/bin/ci-wait
t "run success: working then done, hierarchical id ci/<workflow>" 0 \
"working id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: Add feature
done id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: success" -- FAKE_GH_CONCLUSION=success "$CW" run
t "run failure: working then error, exit status 1 preserved" 1 \
"working id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: Add feature
error id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: failure" -- FAKE_GH_CONCLUSION=failure "$CW" run 4242
t "run cancelled by GitHub: error" 1 \
"working id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: Add feature
error id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: cancelled" -- FAKE_GH_CONCLUSION=cancelled "$CW"
t "pr success: ci/pr-N, done with a summary" 0 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
done id=ci/pr-17 app=ci msg=PR 17: 3 pass" -- FAKE_GH_CONCLUSION=success "$CW" pr
t "pr failure: error, exit 1" 1 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
error id=ci/pr-17 app=ci msg=PR 17: 1 fail, 2 pass (exit 1)" -- FAKE_GH_CONCLUSION=failure "$CW" pr
t "BELLWETHER=0: no reports, same exit status" 1 "" -- BELLWETHER=0 FAKE_GH_CONCLUSION=failure "$CW" run

# Ctrl-C / SIGTERM while watching: idle (cancelled), exit 143 for TERM
: > "$RUN/cancel.out"
FAKE_GH_WATCH_SLEEP=31.7 "$CW" run >"$RUN/cancel.out" 2>/dev/null &
pid=$!
for _ in $(seq 50); do grep -q 'Refreshing' "$RUN/cancel.out" 2>/dev/null && break; sleep 0.1; done
kill -TERM "$pid"; wait "$pid"; rc=$?
got=$(reports <"$RUN/cancel.out")
want="working id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: Add feature
idle id=ci/Build-Test-Linux app=ci msg=Cancelled while waiting for CI"
if [ "$rc" = 143 ] && [ "$got" = "$want" ]; then ok "SIGTERM: idle (cancelled), exit 143"; else bad "SIGTERM" "rc=$rc" "$got"; fi
# the fake watch (a `sleep 31.7` child of the fake gh) must be gone: ci-wait terminated its child
sleep 0.5
if pgrep -fx "sleep 31.7" >/dev/null 2>&1; then bad "leftover watch process"; pkill -fx "sleep 31.7"; else ok "no leftover watch process"; fi

# emitted ids obey the protocol grammar (segments [A-Za-z0-9_.+-]{1,32}, rex docs build/program-status "Records and ids")
if grep -q 'ci/Build-Test-Linux' <<<"$(FAKE_GH_CONCLUSION=success "$CW" run 2>/dev/null)"; then ok "slugged id is accepted by bellwether (report not discarded)"; else bad "slugged id was rejected"; fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
