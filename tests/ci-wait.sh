#!/usr/bin/env bash
# ci-wait against the fake gh in tests/fake-bin. Reports are captured with
# REX_STATUS_EMIT_ARGS=--stdout and decoded by bellwether decode.
#   tests/ci-wait.sh
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
run_root=${REX_STATUS_RUN_DIR:-$HOME/.cache/rex-status/golden-run}
mkdir -p -- "$run_root" || exit 2
RUN=$(mktemp -d "$run_root/ci-wait.XXXXXX") || exit 2
export TMPDIR=$RUN

wrapper_pid=
stop_wrapper() {
  if [ -n "$wrapper_pid" ]; then
    kill -TERM "$wrapper_pid" 2>/dev/null
    wait "$wrapper_pid" 2>/dev/null
    wrapper_pid=
  fi
}
trap 'stop_wrapper; rm -rf -- "$RUN"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

command -v bellwether >/dev/null || { echo "bellwether not found (run via mise)" >&2; exit 2; }
export PATH="$ROOT/tests/fake-bin:$PATH" REX_STATUS_EMIT_ARGS=--stdout FAKE_GH_LOG=$RUN/gh.log
unset BELLWETHER REX_STATUS_BELLWETHER FAKE_GH_CONCLUSION FAKE_GH_CONCLUSION_EXIT \
  FAKE_GH_WATCH_EXIT FAKE_GH_WATCH_GATE FAKE_GH_WATCH_SLEEP FAKE_GH_WATCH_TIMEOUT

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
# Reports are interleaved with gh's stdout. Decode picks out the OSC 7501 sequences.
reports() { bellwether decode | summ; }

check_result() {
  local name=$1 want_rc=$2 want=$3 rc=$4 got
  if got=$(reports) && [ "$rc" = "$want_rc" ] && [ "$got" = "$want" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc (want $want_rc)" "got:" "$got" "want:" "$want"
  fi
}

t() { # name want_rc want_reports -- env... command...
  local name=$1 want_rc=$2 want=$3 rc
  shift 4
  env "$@" >"$RUN/out" 2>"$RUN/err"; rc=$?
  check_result "$name" "$want_rc" "$want" "$rc" <"$RUN/out"
}

start_gated_run() {
  local gate=$1
  shift
  mkdir -- "$gate" || exit 2
  FAKE_GH_WATCH_GATE="$gate" "$CW" "$@" >"$gate/out" 2>"$gate/err" &
  wrapper_pid=$!
}

wait_ready() {
  local gate=$1 i
  for ((i = 0; i < 100; i++)); do
    if ! kill -0 "$wrapper_pid" 2>/dev/null; then
      bad "ci-wait exited before watch readiness (${gate##*/})" "$(cat "$gate/err")"
      return 1
    fi
    [ -s "$gate/ready" ] && return 0
    sleep 0.05
  done
  bad "timed out waiting for watch readiness (${gate##*/})" "$(cat "$gate/err")"
  return 1
}

CW=$ROOT/bin/ci-wait
target=(run 4242 -R owner/repo)
working='working id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: Add feature'
done_report='done id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: success'

t "default run: working then done, hierarchical id ci/<workflow>" 0 \
"$working
$done_report" -- FAKE_GH_CONCLUSION=success "$CW" run

gate=$RUN/pending
start_gated_run "$gate" "${target[@]}"
if wait_ready "$gate"; then
  if got=$(reports <"$gate/out") && [ "$got" = "$working" ]; then
    ok "held watch reports only working before release"
  else
    bad "held watch must report only working before release" "got:" "$got" "want:" "$working"
  fi
  : >"$gate/release" || exit 2
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  check_result "released watch: working then done" 0 "$working
$done_report" "$rc" <"$gate/out"
else
  stop_wrapper
fi

t "run failure: working then error, exit status 1 preserved" 1 \
"$working
error id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: failure" -- \
  FAKE_GH_CONCLUSION=failure "$CW" "${target[@]}"
t "run watch CLI error: unavailable conclusion, exit status 23 preserved" 23 \
"$working
error id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: failed (exit 23)" -- \
  FAKE_GH_WATCH_EXIT=23 FAKE_GH_CONCLUSION_EXIT=1 "$CW" "${target[@]}"
t "run cancelled by GitHub: error" 1 \
"$working
error id=ci/Build-Test-Linux app=ci msg=Build & Test / Linux: cancelled" -- FAKE_GH_CONCLUSION=cancelled "$CW"
t "pr success: ci/pr-N, done with a summary" 0 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
done id=ci/pr-17 app=ci msg=PR 17: 3 pass" -- FAKE_GH_CONCLUSION=success "$CW" pr
t "pr failure: error, exit 1" 1 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
error id=ci/pr-17 app=ci msg=PR 17: 1 fail, 2 pass (exit 1)" -- FAKE_GH_CONCLUSION=failure "$CW" pr
t "BELLWETHER=0: no reports, same exit status" 1 "" -- BELLWETHER=0 FAKE_GH_CONCLUSION=failure "$CW" run

# SIGTERM while watching must emit idle and stop this case's fake watch.
gate=$RUN/cancel
start_gated_run "$gate" run
if wait_ready "$gate"; then
  read -r gh_pid <"$gate/ready"
  kill -TERM "$wrapper_pid" 2>/dev/null
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  check_result "SIGTERM: idle (cancelled), exit 143" 143 "$working
idle id=ci/Build-Test-Linux app=ci msg=Cancelled while waiting for CI" "$rc" <"$gate/out"
  if [ -n "$gh_pid" ] && ! kill -0 "$gh_pid" 2>/dev/null && [ ! -e "$gate/ready" ]; then
    ok "SIGTERM stops the fake watch and clears readiness"
  else
    bad "SIGTERM watch cleanup" "fake watch pid=${gh_pid:-unknown}"
  fi
else
  stop_wrapper
fi

# Bound this test separately so a broken fixture deadline cannot hang the suite.
gate=$RUN/unreleased
mkdir -- "$gate" || exit 2
FAKE_GH_WATCH_GATE="$gate" FAKE_GH_WATCH_TIMEOUT=1 python3 -I -c '
import subprocess
import sys

try:
    sys.exit(subprocess.run(sys.argv[1:], timeout=5).returncode)
except subprocess.TimeoutExpired:
    sys.exit("fake gh test: watch exceeded the five-second outer deadline")
' gh run watch 4242 -R owner/repo --exit-status >"$gate/out" 2>"$gate/err"
rc=$?
if [ "$rc" = 124 ] && grep -Fq 'fake gh: watch gate timed out' "$gate/err" && [ ! -e "$gate/ready" ]; then
  ok "unreleased watch times out and clears readiness"
else
  bad "unreleased watch timeout" "rc=$rc" "$(cat "$gate/err")"
fi

# Emitted IDs obey the protocol grammar (segments [A-Za-z0-9_.+-]{1,32}).
if grep -q 'ci/Build-Test-Linux' <<<"$(FAKE_GH_CONCLUSION=success "$CW" run 2>/dev/null)"; then ok "slugged id is accepted by bellwether (report not discarded)"; else bad "slugged id was rejected"; fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
