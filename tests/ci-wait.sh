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
  FAKE_GH_WATCH_EXIT FAKE_GH_WATCH_GATE FAKE_GH_WATCH_SLEEP FAKE_GH_WATCH_TIMEOUT \
  FAKE_GH_JOBS_DIR FAKE_GH_TITLE FAKE_GH_WATCH_STDERR FAKE_GH_LIST_EXIT FAKE_GH_LIST_EMPTY \
  FAKE_GH_LIST_GATE FAKE_GH_SUMMARY_GATE FAKE_GH_WORKFLOW FAKE_GH_HOLD FAKE_GH_HOLD_READY \
  FAKE_GH_COMMIT_RUN FAKE_GH_COMMIT_MISSES FAKE_GH_COMMIT_COUNT FAKE_GH_COMMIT_EXIT \
  FAKE_GH_PR_HEADS FAKE_GH_PR_HEADS_EXIT GH_REPO
# Whether the developer's checkout is pushed must not change which gh calls the cases below see.
# The cases for the wait after a push turn it back on in a repository of their own.
export REX_STATUS_CI_WAIT_GRACE=0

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
  for ((i = 0; i < 600; i++)); do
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
done id=ci/pr-17 app=ci msg=PR 17: 3 pass" -- FAKE_GH_LOG="$RUN/no-jobs.log" FAKE_GH_CONCLUSION=success "$CW" pr
t "pr failure: error, exit 1" 1 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
error id=ci/pr-17 app=ci msg=PR 17: 1 fail, 2 pass (exit 1)" -- FAKE_GH_LOG="$RUN/no-jobs.log" FAKE_GH_CONCLUSION=failure "$CW" pr
t "pr null number: falls back to ci/pr-checks and PR ?" 0 \
"working id=ci/pr-checks app=ci msg=Waiting for checks on PR ?
done id=ci/pr-checks app=ci msg=PR ?: 3 pass" -- FAKE_GH_LOG="$RUN/no-jobs.log" FAKE_GH_PR_NUMBER=null FAKE_GH_CONCLUSION=success "$CW" pr
t "pr empty number: falls back to ci/pr-checks and PR ?" 0 \
"working id=ci/pr-checks app=ci msg=Waiting for checks on PR ?
done id=ci/pr-checks app=ci msg=PR ?: 3 pass" -- FAKE_GH_LOG="$RUN/no-jobs.log" FAKE_GH_PR_NUMBER= FAKE_GH_CONCLUSION=success "$CW" pr
t "BELLWETHER=0: no reports, same exit status" 1 "" -- \
  FAKE_GH_LOG="$RUN/no-jobs.log" BELLWETHER=0 FAKE_GH_CONCLUSION=failure "$CW" run
t "missing Bellwether: no reports, same exit status" 1 "" -- \
  FAKE_GH_LOG="$RUN/no-jobs.log" REX_STATUS_BELLWETHER=ci-wait-bellwether-not-installed \
  FAKE_GH_CONCLUSION=failure "$CW" run
cp "$CW" "$RUN/ci-wait" || exit 2
t "missing helper: aggregate reports and watch exit preserved" 0 "$working
$done_report" -- FAKE_GH_LOG="$RUN/no-jobs.log" "$RUN/ci-wait" run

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

wait_for_file() {
  local path=$1 attempts=$2 i
  for ((i = 0; i < attempts; i++)); do
    [ -s "$path" ] && return 0
    kill -0 "$wrapper_pid" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}

wait_for_record() {
  local file=$1 pattern=$2 attempts=$3 i
  for ((i = 0; i < attempts; i++)); do
    if bellwether decode <"$file" | grep -F "$pattern" >/dev/null; then return 0; fi
    kill -0 "$wrapper_pid" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}

mkdir -p "$RUN/symbin" "$RUN/sym-jobs/jobs" || exit 2
ln -s "$CW" "$RUN/symbin/ci-wait"
cat >"$RUN/sym-jobs/jobs/1.json" <<'JSON'
{"jobs":[{"databaseId":101,"name":"unit","status":"in_progress"},{"databaseId":102,"name":"lint","status":"queued"}]}
JSON
sym_gate=$RUN/sym-jobs
FAKE_GH_JOBS_DIR="$sym_gate/jobs" \
  FAKE_GH_LOG="$sym_gate/gh.log" \
  FAKE_GH_WATCH_GATE="$sym_gate" \
  FAKE_GH_WATCH_TIMEOUT=90 \
  FAKE_GH_CONCLUSION=success \
  PATH="$RUN/symbin:$PATH" \
  ci-wait "${target[@]}" >"$sym_gate/out" 2>"$sym_gate/err" &
wrapper_pid=$!
if wait_ready "$sym_gate" && wait_for_record "$sym_gate/out" '"id":"ci/Build-Test-Linux/101"' 100; then
  : >"$sym_gate/release"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  bellwether decode <"$sym_gate/out" >"$sym_gate/records"
  if [ "$rc" = 0 ] &&
    grep -Fq '"id":"ci/Build-Test-Linux/101"' "$sym_gate/records" &&
    grep -Fq '"msg":"unit: in_progress"' "$sym_gate/records" &&
    grep -Fq '"state":"clear","app":"ci","id":"ci/Build-Test-Linux/101"' "$sym_gate/records"; then
    ok "symlinked ci-wait on PATH resolves ci-wait-jobs"
  else
    bad "symlinked ci-wait on PATH resolves ci-wait-jobs" "rc=$rc" "$(cat "$sym_gate/records")"
  fi
else
  stop_wrapper
  bad "symlinked ci-wait on PATH resolves ci-wait-jobs" "ci-wait-jobs did not emit child job records"
fi

owned_processes_stopped() {
  local pid
  for pid in "$@"; do
    if [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null; then return 1; fi
  done
}

# polled WANT LOG REPO: at least WANT job queries. A query that times out on a loaded machine is
# rightly repeated, so allow a few more, but not a reporter that polls without waiting.
polled() {
  local n
  n=$(grep -Fc "gh run view 4242 -R $3 --json jobs" "$2")
  [ "$n" -ge "$1" ] && [ "$n" -le $(($1 + 10)) ]
}

# Failed polls preserve visible records. Reordering and name collisions preserve IDs.
gate=$RUN/job-updates
mkdir -p "$gate/jobs" || exit 2
cat >"$gate/jobs/1.json" <<'JSON'
{"jobs":[{"databaseId":11,"name":"Build Test","status":"completed","conclusion":"skipped"},{"databaseId":22,"name":"Build Test","status":"in_progress"},{"databaseId":33,"name":"Build-Test","status":"queued"},{"databaseId":55,"name":"-lint","status":"in_progress"}]}
JSON
: >"$gate/jobs/2.fail"
cat >"$gate/jobs/3.json" <<'JSON'
{"jobs":[{"databaseId":44,"name":"Packaging","status":"requested"},{"databaseId":22,"name":"Build tests","status":"completed","conclusion":"failure"},{"databaseId":33,"name":"Build-Test","status":"completed","conclusion":"neutral"},{"databaseId":55,"name":"-lint","status":"completed","conclusion":"success"}]}
JSON
cat >"$gate/jobs/4.json" <<'JSON'
{"jobs":[{"databaseId":33,"name":"Build-Test","status":"completed","conclusion":"neutral"},{"databaseId":44,"name":"Packaging","status":"requested"},{"databaseId":22,"name":"Build tests","status":"completed","conclusion":"failure"},{"databaseId":55,"name":"-lint","status":"completed","conclusion":"success"}]}
JSON
: >"$gate/jobs/5.hold"
FAKE_GH_LOG="$gate/gh.log" FAKE_GH_JOBS_DIR="$gate/jobs" FAKE_GH_WATCH_GATE="$gate" \
  FAKE_GH_WATCH_STDERR='synthetic watch stderr' FAKE_GH_WATCH_EXIT=23 FAKE_GH_WATCH_TIMEOUT=90 \
  "$CW" "${target[@]}" >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
if wait_ready "$gate" && wait_for_file "$gate/jobs/5.ready" 600; then
  read -r gh_pid <"$gate/ready"
  read -r query_pid query_child <"$gate/jobs/5.ready"
  : >"$gate/release"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  bellwether decode <"$gate/out" >"$gate/records"
  if [ "$rc" = 23 ] && owned_processes_stopped "$gh_pid" "$query_pid" "$query_child" &&
    [ "$(cat "$gate/err")" = 'synthetic watch stderr' ] &&
    polled 5 "$gate/gh.log" owner/repo &&
    grep -Fx 'gh run watch 4242 -R owner/repo --exit-status' "$gate/gh.log" >/dev/null &&
    python3 -I - "$gate/records" "$gate/out" <<'PY'
import json
from pathlib import Path
import re
import sys

stdout = Path(sys.argv[2]).read_bytes()
stdout = re.sub(rb"\x1b\]7501;[^\x07\x1b]*(?:\x07|\x1b\\)", b"", stdout)
assert stdout == b"Refreshing run status every 3 seconds. Press Ctrl+C to quit.\n", stdout
parent = "ci/Build-Test-Linux"
with open(sys.argv[1], encoding="utf-8") as source:
    records = [json.loads(line) for line in source]
assert [(r["id"], r["progress"]) for r in records if "progress" in r] == [
    (parent, 25), (parent, 75),
], records
# The failed poll and the reordered duplicate must contribute no events.
assert [(r["id"], r["state"], r.get("msg")) for r in records] == [
    (parent, "working", "Build & Test / Linux: Add feature"),
    (parent, "working", "Build & Test / Linux: Add feature (1/4 jobs completed)"),
    (f"{parent}/11", "done", "Build Test: skipped"),
    (f"{parent}/22", "working", "Build Test: in_progress"),
    (f"{parent}/33", "idle", "Build-Test: queued"),
    (f"{parent}/55", "working", "-lint: in_progress"),
    (parent, "working", "Build & Test / Linux: Add feature (3/4 jobs completed)"),
    (f"{parent}/11", "clear", None),
    (f"{parent}/22", "error", "Build tests: failure"),
    (f"{parent}/33", "done", "Build-Test: neutral"),
    (f"{parent}/44", "idle", "Packaging: requested"),
    (f"{parent}/55", "done", "-lint: success"),
    (f"{parent}/22", "clear", None),
    (f"{parent}/33", "clear", None),
    (f"{parent}/44", "clear", None),
    (f"{parent}/55", "clear", None),
    (parent, "done", "Build & Test / Linux: success"),
], records
PY
  then
    ok "job updates across a failed poll, hyphen-prefixed names, deduplication and normal teardown"
  else
    bad "job updates and normal teardown" "rc=$rc" "$(cat "$gate/records" "$gate/err" "$gate/gh.log")"
  fi
else
  bad "job update fixture did not reach its active-query gate"
  stop_wrapper
fi

# A branch-selected run recovers from failed, malformed, duplicate-ID, empty
# and timed-out responses. An oversized snapshot has 60 jobs but 48 children.
gate=$RUN/job-limit
mkdir -p "$gate/jobs" || exit 2
git init -q "$gate/repo" && git -C "$gate/repo" symbolic-ref HEAD refs/heads/ci-wait-fixture || exit 2
printf '{"jobs":[]}\n' >"$gate/jobs/1.json"
printf '{"jobs":[' >"$gate/jobs/2.json"
printf '{"jobs":[{"databaseId":3,"status":"queued"},{"databaseId":3,"status":"completed"}]}\n' >"$gate/jobs/3.json"
: >"$gate/jobs/4.fail"
: >"$gate/jobs/5.hold"
python3 -I - "$gate/jobs/6.json" "$gate/title" <<'PY'
import json
import sys

with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump({"jobs": [
        {"databaseId": n, "name": "長" * 900 + "\x00\x85" if n == 1 else f"Job {n}",
         "status": "completed" if n > 30 else "waiting", "conclusion": "cancelled"}
        for n in range(60, 0, -1)
    ]}, output)
with open(sys.argv[2], "w", encoding="utf-8") as output:
    output.write("Control:\x01\x1b\x85" + "界" * 900)
PY
(
  cd "$gate/repo" || exit 2
  FAKE_GH_LOG="$gate/gh.log" FAKE_GH_JOBS_DIR="$gate/jobs" FAKE_GH_WATCH_GATE="$gate" \
    FAKE_GH_WATCH_TIMEOUT=120 FAKE_GH_TITLE="$(cat "$gate/title")" \
    exec "$CW" run --repo other/repo
) >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
# Four 3 s poll intervals precede the fifth query; leave room for a loaded machine.
# The sixth follows a 5 s query timeout and a 3 s interval, then starts 49 emitters.
if wait_ready "$gate" && wait_for_file "$gate/jobs/5.ready" 600; then
  read -r query_pid query_child <"$gate/jobs/5.ready"
  ready_reports=$(bellwether decode <"$gate/out")
  if ! grep -F '"progress"' <<<"$ready_reports" >/dev/null &&
    wait_for_record "$gate/out" '"id":"ci/Build-Test-Linux/48"' 400; then
    : >"$gate/release"
    wait "$wrapper_pid"; rc=$?
    wrapper_pid=
    bellwether decode <"$gate/out" >"$gate/records"
    if [ "$rc" = 0 ] && owned_processes_stopped "$query_pid" "$query_child" &&
      [ ! -s "$gate/err" ] &&
      grep -Fx "gh run list -R other/repo --branch ci-wait-fixture --limit 1 --json databaseId --jq .[0].databaseId" "$gate/gh.log" >/dev/null &&
      grep -Fx 'gh run watch 4242 -R other/repo --exit-status' "$gate/gh.log" >/dev/null &&
      polled 6 "$gate/gh.log" other/repo &&
      python3 -I - "$gate/records" <<'PY'
import json
import sys
import unicodedata

parent = "ci/Build-Test-Linux"
with open(sys.argv[1], encoding="utf-8") as source:
    records = [json.loads(line) for line in source]
updates = [r for r in records if "progress" in r]
assert len(updates) == 1 and updates[0]["id"] == parent, updates
measured = updates[0]
assert measured["progress"] == 50, measured
assert measured["msg"].endswith("(30/60 jobs completed; showing up to 48 of 60 jobs)"), measured
children = [r for r in records if r["id"] != parent and r["state"] != "clear"]
assert [r["id"] for r in children] == [f"{parent}/{n}" for n in range(1, 49)], children
assert all(r["state"] == "idle" for r in children), children
assert children[0]["msg"].endswith(": waiting") and "長" in children[0]["msg"], children[0]
assert children[-1]["msg"].endswith(": cancelled"), children[-1]
for record in [measured, *children]:
    message = record["msg"]
    assert len(message.encode("utf-8")) <= 2048, record
    assert not any(unicodedata.category(char) in {"Cc", "Cs"} for char in message), record
assert [r["id"] for r in records if r["state"] == "clear"] == [r["id"] for r in children], records
assert records[-1]["state"] == "done" and records[-1]["id"] == parent, records[-1]
PY
    then
      ok "branch selection, unavailable job data, query deadline, UTF-8 and 48-child limit"
    else
      bad "branch recovery and oversized snapshot" "rc=$rc" "$(cat "$gate/err" "$gate/gh.log")"
    fi
  else
    bad "invalid data reported progress or a valid snapshot could not recover after timeout"
    stop_wrapper
  fi
else
  bad "unavailable job snapshots did not reach the timeout fixture" \
    "polls: $(cat "$gate/jobs/count" 2>/dev/null)" "$(cat "$gate/err" 2>/dev/null)"
  stop_wrapper
fi

# Exercise TERM during a query and INT during the interval after visible job updates.
gate=$RUN/job-term
mkdir -p "$gate/jobs" || exit 2
cp "$RUN/job-updates/jobs/1.json" "$gate/jobs/1.json"
: >"$gate/jobs/2.hold"
FAKE_GH_JOBS_DIR="$gate/jobs" FAKE_GH_WATCH_GATE="$gate" "$CW" run >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
if wait_ready "$gate" && wait_for_file "$gate/jobs/2.ready" 400; then
  read -r gh_pid <"$gate/ready"
  read -r query_pid query_child <"$gate/jobs/2.ready"
  kill -TERM "$wrapper_pid"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  got=$(reports <"$gate/out")
  if [ "$rc" = 143 ] && owned_processes_stopped "$gh_pid" "$query_pid" "$query_child" &&
    [ "$(grep -c '^clear id=ci/Build-Test-Linux/' <<<"$got")" = 4 ] &&
    [ "$(tail -n 1 <<<"$got")" = 'idle id=ci/Build-Test-Linux app=ci msg=Cancelled while waiting for CI' ]; then
    ok "SIGTERM clears job children and reaps the active query and its child before the final report"
  else
    bad "SIGTERM during the job query" "rc=$rc" "$got" "$(cat "$gate/err")"
  fi
else
  bad "SIGTERM fixture did not start an active query"
  stop_wrapper
fi

gate=$RUN/job-int
mkdir -p "$gate/jobs" || exit 2
cp "$RUN/job-updates/jobs/1.json" "$gate/jobs/1.json"
if python3 -I - "$CW" "$gate" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

script, gate = sys.argv[1:]
case = Path(gate)
env = dict(os.environ, FAKE_GH_WATCH_GATE=gate, FAKE_GH_JOBS_DIR=str(case / "jobs"))
signal.signal(signal.SIGINT, signal.SIG_DFL)
with (case / "out").open("wb") as output, (case / "err").open("wb") as error:
    wrapper = subprocess.Popen([script, "run"], stdout=output, stderr=error, env=env)
    try:
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and wrapper.poll() is None:
            with (case / "out").open("rb") as data:
                decoded = subprocess.check_output(["bellwether", "decode"], stdin=data)
            if b'"id":"ci/Build-Test-Linux/55"' in decoded and (case / "ready").exists():
                break
            time.sleep(0.1)
        else:
            sys.exit("SIGINT fixture did not report jobs")
        watch_pid = int((case / "ready").read_text())
        wrapper.send_signal(signal.SIGINT)
        assert wrapper.wait(timeout=30) == 130
        assert (case / "jobs" / "count").read_text().strip() == "1"
        try:
            os.kill(watch_pid, 0)
        except ProcessLookupError:
            pass
        else:
            sys.exit("SIGINT left its watch running")
    finally:
        if wrapper.poll() is None:
            wrapper.terminate()
            wrapper.wait(timeout=5)
PY
then
  got=$(reports <"$gate/out")
  if [ "$(grep -c '^clear id=ci/Build-Test-Linux/' <<<"$got")" = 4 ] &&
    [ "$(tail -n 1 <<<"$got")" = 'idle id=ci/Build-Test-Linux app=ci msg=Cancelled while waiting for CI' ]; then
    ok "SIGINT stops interval polling, clears children first and exits 130"
  else
    bad "SIGINT during the interval" "$got"
  fi
else
  bad "SIGINT fixture" "$(cat "$gate/err")"
fi

# A slow machine must not leave finished jobs in the tab: clears get as long as other reports.
gate=$RUN/slow-clear
mkdir -p "$gate/jobs" || exit 2
printf '{"jobs":[{"databaseId":11,"name":"build","status":"in_progress"},{"databaseId":22,"name":"test","status":"queued"}]}\n' >"$gate/jobs/1.json"
cat >"$gate/bellwether" <<'SH'
#!/bin/sh
case "$2" in clear) sleep 0.4 ;; esac
exec bellwether "$@"
SH
chmod +x "$gate/bellwether"
REX_STATUS_BELLWETHER="$gate/bellwether" FAKE_GH_JOBS_DIR="$gate/jobs" FAKE_GH_WATCH_GATE="$gate" \
  "$CW" run >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
if wait_ready "$gate" && wait_for_record "$gate/out" '"id":"ci/Build-Test-Linux/22"' 200; then
  : >"$gate/release"
  wait "$wrapper_pid"
  wrapper_pid=
  got=$(reports <"$gate/out")
  if [ "$(grep -c '^clear id=ci/Build-Test-Linux/' <<<"$got")" = 2 ]; then
    ok "slow emitter: every job record is still cleared"
  else
    bad "slow emitter left job records behind" "$got"
  fi
else
  bad "slow emitter fixture did not report jobs" "$(cat "$gate/err")"
  stop_wrapper
fi

if ! grep -E 'gh (run view .*--json jobs|pr .*--json jobs)' "$RUN/no-jobs.log" >/dev/null &&
  [ -s "$RUN/no-jobs.log" ]; then
  ok "PR mode, reporting opt-out and missing reporting dependencies never query jobs"
else
  bad "unexpected PR or opt-out jobs queries" "$(cat "$RUN/no-jobs.log")"
fi

# Usage errors exit 2 with a message, before anything is watched or reported.
usage_error() { # name want_stderr args...
  local name=$1 want=$2 rc
  shift 2
  FAKE_GH_LOG="$RUN/usage.log" "$CW" "$@" >"$RUN/out" 2>"$RUN/err"; rc=$?
  if [ "$rc" = 2 ] && grep -Fq -- "$want" "$RUN/err" && [ ! -s "$RUN/out" ] && [ ! -e "$RUN/usage.log" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc" "$(cat "$RUN/err")"
  fi
}
usage_error "-R without a value: usage error" "ci-wait: -R needs OWNER/REPO" run -R
usage_error "--repo with an empty value: usage error" "ci-wait: --repo needs OWNER/REPO" --repo ''
usage_error "--repo= with an empty value: usage error" "ci-wait: --repo needs OWNER/REPO" --repo=
usage_error "unknown option: usage error" "ci-wait: unknown option --nope" --nope
if "$CW" --help >"$RUN/out" 2>"$RUN/err" && grep -q '^  ci-wait pr ' "$RUN/out" && [ ! -s "$RUN/err" ]; then
  ok "--help prints the header usage"
else
  bad "--help" "$(cat "$RUN/out" "$RUN/err")"
fi

# Every spelling of the repository option reaches gh, alongside the local branch.
git init -q "$RUN/branch-repo" && git -C "$RUN/branch-repo" checkout -q -b topic-branch || exit 2
for form in "-R other/repo" "--repo other/repo" "--repo=other/repo" ""; do
  # shellcheck disable=SC2086
  (cd "$RUN/branch-repo" && FAKE_GH_LOG="$RUN/branch.log" "$CW" $form) >"$RUN/out" 2>"$RUN/err"; rc=$?
  list=$(grep '^gh run list' "$RUN/branch.log")
  rm -f -- "$RUN/branch.log"
  if [ -n "$form" ]; then want_list="gh run list -R other/repo --branch topic-branch --limit 1 --json databaseId --jq .[0].databaseId"
  else want_list="gh run list --branch topic-branch --limit 1 --json databaseId --jq .[0].databaseId"; fi
  if [ "$rc" = 0 ] && [ "$list" = "$want_list" ]; then ok "run lookup scope: '${form:-local checkout}'"
  else bad "run lookup scope: '${form:-local checkout}'" "rc=$rc" "got:  $list" "want: $want_list"; fi
done

# A failed lookup is reported as gh's failure, not as "no workflow run".
FAKE_GH_LIST_EXIT=4 "$CW" run >"$RUN/out" 2>"$RUN/err"; rc=$?
if [ "$rc" = 1 ] && grep -Fq 'ci-wait: gh run list failed (exit 4)' "$RUN/err" &&
  grep -Fq 'gh auth login' "$RUN/err" && ! grep -Fq 'no workflow run found' "$RUN/err" && [ ! -s "$RUN/out" ]; then
  ok "gh run list failure: gh's message is shown, exit 1, nothing reported"
else
  bad "gh run list failure" "rc=$rc" "$(cat "$RUN/err")"
fi
FAKE_GH_LIST_EMPTY=1 "$CW" run >"$RUN/out" 2>"$RUN/err"; rc=$?
if [ "$rc" = 1 ] && grep -Fq 'ci-wait: no workflow run found' "$RUN/err" && [ ! -s "$RUN/out" ]; then
  ok "no run found: exit 1, nothing reported"
else
  bad "no run found" "rc=$rc" "$(cat "$RUN/err")"
fi

# A signal during the lookups around the watch still means cancelled, not failed or passed.
gate=$RUN/list-signal
mkdir -- "$gate" || exit 2
FAKE_GH_LIST_GATE="$gate" FAKE_GH_LIST_EXIT=130 "$CW" run >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
if wait_ready "$gate"; then
  kill -TERM "$wrapper_pid"
  : >"$gate/release"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  if [ "$rc" = 143 ] && [ ! -s "$gate/out" ] && [ ! -s "$gate/err" ]; then
    ok "SIGTERM during the run lookup: exit 143, no failure message"
  else
    bad "SIGTERM during the run lookup" "rc=$rc (want 143)" "$(cat "$gate/err")"
  fi
else
  stop_wrapper
fi

gate=$RUN/summary-signal
mkdir -- "$gate" || exit 2
FAKE_GH_SUMMARY_GATE="$gate" "$CW" pr >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
if wait_ready "$gate"; then
  kill -TERM "$wrapper_pid"
  : >"$gate/release"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  check_result "SIGTERM during the PR summary: idle, exit 143" 143 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
idle id=ci/pr-17 app=ci msg=Cancelled while waiting for CI" "$rc" <"$gate/out"
else
  stop_wrapper
fi

# A signal during a gh lookup cancels too: no failure message, no result, exit 130 / 143.
# The signal goes to the whole process group, as Ctrl-C from a terminal does.
lookup_signal() { # name mode held-call signal want_rc want_reports
  local name=$1 mode=$2 call=$3 sig=$4 want_rc=$5 want=$6 gate rc
  gate=$(mktemp -d "$RUN/lookup.XXXXXX") || exit 2
  FAKE_GH_HOLD="$call" FAKE_GH_HOLD_READY="$gate/ready" python3 -I - "$sig" "$gate/ready" "$CW" "$mode" \
    >"$gate/out" 2>"$gate/err" <<'PY'
import os
import signal
import subprocess
import sys
import time

sig, ready, *command = sys.argv[1:]
signal.signal(signal.SIGINT, signal.SIG_DFL)
wrapper = subprocess.Popen(command, start_new_session=True)
deadline = time.monotonic() + 15
while not os.path.exists(ready) and time.monotonic() < deadline and wrapper.poll() is None:
    time.sleep(0.05)
os.killpg(wrapper.pid, getattr(signal, sig))
sys.exit(wrapper.wait(timeout=15))
PY
  rc=$?
  if [ -s "$gate/err" ]; then bad "$name" "rc=$rc" "$(cat "$gate/err")"; return; fi
  check_result "$name" "$want_rc" "$want" "$rc" <"$gate/out"
}
lookup_signal "SIGINT during gh run list: exit 130, not a gh failure" run "run list" SIGINT 130 ""
lookup_signal "SIGTERM during gh run list: exit 143, not a gh failure" run "run list" SIGTERM 143 ""
lookup_signal "SIGINT during gh run view: exit 130, no working report" run "run view" SIGINT 130 ""
lookup_signal "SIGTERM during gh pr view: exit 143, no working report" pr "pr view" SIGTERM 143 ""
lookup_signal "SIGINT during the PR summary: idle, exit 130" pr "pr checks --json" SIGINT 130 \
"working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17
idle id=ci/pr-17 app=ci msg=Cancelled while waiting for CI"

# Right after `git push`, GitHub still lists the previous commit's run and checks. This repository
# has a pushed HEAD. The lookup by commit answers 777 and the branch's newest run is 4242: the first
# only decides how long to wait, so 777 must never be the run that is watched.
pushed=$RUN/pushed
pushed_git() {
  git -C "$pushed" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
    -c core.hooksPath=/dev/null "$@"
}
git init -q --bare "$pushed.git" && git init -q "$pushed" && pushed_git checkout -q -b topic &&
  pushed_git commit -q --allow-empty -m x && pushed_git remote add origin "$pushed.git" &&
  pushed_git push -q -u origin HEAD || exit 2
head=$(pushed_git rev-parse HEAD) || exit 2
sha7=${head:0:7}
old_head=$(printf '%040d' 0)
waiting_run="ci-wait: waiting up to 30s for a run of $sha7"
waiting_checks="ci-wait: waiting up to 30s for checks on $sha7"
list_commit="gh run list --branch topic --commit $head --limit 1"
list_branch='gh run list --branch topic --limit 1'
pr_working='working id=ci/pr-17 app=ci msg=Waiting for checks on PR 17'
pr_done='done id=ci/pr-17 app=ci msg=PR 17: 3 pass'

# after_push NAME WANT_REPORTS WANT_STDERR WANT_CALLS env... command...: runs in $pushed with the
# default grace and expects exit 0. WANT_CALLS are the lookups and the watch, without their --json
# part and with repeated polls collapsed: how many fit in the grace depends on the machine.
after_push() {
  local name=$1 want=$2 want_err=$3 want_calls=$4 dir rc err calls
  shift 4
  dir=$(mktemp -d "$RUN/after-push.XXXXXX") || exit 2
  (cd "$pushed" && exec env REX_STATUS_CI_WAIT_GRACE= FAKE_GH_LOG="$dir/gh.log" \
    FAKE_GH_COMMIT_COUNT="$dir/count" FAKE_GH_COMMIT_RUN=777 "$@") >"$dir/out" 2>"$dir/err"; rc=$?
  err=$(cat "$dir/err")
  calls=$(grep -E '^gh (run (list|watch)|pr view .*headRefOid|pr checks .*--watch)' "$dir/gh.log" |
    sed 's/ --json .*//' | uniq)
  if [ "$err" != "$want_err" ] || [ "$calls" != "$want_calls" ]; then
    bad "$name" "rc=$rc" "stderr:" "$err" "want:" "$want_err" "gh calls:" "$calls" "want:" "$want_calls"
    return
  fi
  check_result "$name" 0 "$want" "$rc" <"$dir/out"
}

after_push "after a push: waits until the commit has a run, then looks up the branch's newest" "$working
$done_report" "$waiting_run" "$list_commit
$list_branch
gh run watch 4242 --exit-status" FAKE_GH_COMMIT_MISSES=1 "$CW"
# Also a checkout that has not fetched a merge: its HEAD has an old run, the branch a newer one.
after_push "commit that already has a run: no wait, and the branch's newest run is the one watched" "$working
$done_report" "" "$list_commit
$list_branch
gh run watch 4242 --exit-status" "$CW" run
after_push "grace expiry: says so and watches the branch's newest run" "$working
$done_report" "ci-wait: waiting up to 3s for a run of $sha7
ci-wait: no run for $sha7 after 3s; watching the newest run of topic" "$list_commit
$list_branch
gh run watch 4242 --exit-status" REX_STATUS_CI_WAIT_GRACE=3 FAKE_GH_COMMIT_MISSES=99 "$CW" run
after_push "a grace that is not a number falls back to 30 seconds" "$working
$done_report" "$waiting_run" "$list_commit
$list_branch
gh run watch 4242 --exit-status" REX_STATUS_CI_WAIT_GRACE=soon FAKE_GH_COMMIT_MISSES=1 "$CW" run
after_push "grace 0: the branch's newest run, no lookup by commit" "$working
$done_report" "" "$list_branch
gh run watch 4242 --exit-status" REX_STATUS_CI_WAIT_GRACE=0 "$CW" run
after_push "failing lookup by commit: silent fallback to the branch's newest run" "$working
$done_report" "" "$list_commit
$list_branch
gh run watch 4242 --exit-status" FAKE_GH_COMMIT_EXIT=1 "$CW" run
after_push "-R: no lookup by this checkout's commit" "$working
$done_report" "" "gh run list -R other/repo --branch topic --limit 1
gh run watch 4242 -R other/repo --exit-status" "$CW" run -R other/repo
after_push "GH_REPO: no lookup by this checkout's commit" "$working
$done_report" "" "$list_branch
gh run watch 4242 --exit-status" GH_REPO=other/repo "$CW" run
after_push "explicit run: no lookup at all" "$working
$done_report" "" "gh run watch 4242 --exit-status" "$CW" run 4242

heads=$RUN/pr-heads
printf '%s\t%s\n' "$old_head" 3 "$head" 0 "$head" 2 >"$heads"
after_push "pr after a push: watches once the PR has the new head and a check" "$pr_working
$pr_done" "$waiting_checks" "gh pr view
gh pr checks --watch" FAKE_GH_PR_HEADS="$heads" "$CW" pr
polls=$(cat "$heads.count" 2>/dev/null)
if [ "$polls" = 3 ]; then ok "pr after a push: an old head and a head without checks are not enough"
else bad "pr after a push: polls before the watch" "got ${polls:-none}, want 3"; fi
after_push "pr after a push: checks that are already there are watched at once" "$pr_working
$pr_done" "" "gh pr view
gh pr checks --watch" "$CW" pr
printf '%s\t3\n' "$old_head" >"$RUN/pr-stale"
after_push "pr grace expiry: says so and watches the PR as it is" "$pr_working
$pr_done" "ci-wait: waiting up to 3s for checks on $sha7
ci-wait: no checks on $sha7 after 3s; watching the pull request as it is" "gh pr view
gh pr checks --watch" REX_STATUS_CI_WAIT_GRACE=3 FAKE_GH_PR_HEADS="$RUN/pr-stale" "$CW" pr
after_push "pr with a failing head lookup: silent, straight to the watch" "$pr_working
$pr_done" "" "gh pr view
gh pr checks --watch" FAKE_GH_PR_HEADS_EXIT=1 "$CW" pr
after_push "explicit PR: its head is not compared with this checkout" "$pr_working
$pr_done" "" "gh pr checks 17 --watch" "$CW" pr 17

# SIGTERM while waiting for CI to start. Standard error must hold the waiting line and nothing
# else: bash would add a "Terminated" notice for a killed sleep that ci-wait does not reap quietly.
grace_signal() { # name mode want_reports want_stderr
  local name=$1 mode=$2 want=$3 want_err=$4 dir rc
  dir=$(mktemp -d "$RUN/grace-signal.XXXXXX") && cp "$RUN/pr-stale" "$dir/heads" || exit 2
  (cd "$pushed" && exec env REX_STATUS_CI_WAIT_GRACE=30 FAKE_GH_LOG="$dir/gh.log" \
    FAKE_GH_COMMIT_COUNT="$dir/count" FAKE_GH_COMMIT_MISSES=99 FAKE_GH_PR_HEADS="$dir/heads" \
    "$CW" "$mode") >"$dir/out" 2>"$dir/err" &
  wrapper_pid=$!
  if ! wait_for_file "$dir/err" 150; then
    bad "$name" "ci-wait did not start waiting"
    stop_wrapper
    return
  fi
  sleep 0.3 # from the message into the two-second sleep
  kill -TERM "$wrapper_pid"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  if [ "$(cat "$dir/err")" != "$want_err" ] || grep -Fq watch "$dir/gh.log"; then
    bad "$name" "rc=$rc" "$(cat "$dir/err" "$dir/gh.log")"
    return
  fi
  check_result "$name" 143 "$want" "$rc" <"$dir/out"
}
grace_signal "SIGTERM while waiting for the run: exit 143, nothing reported" run "" "$waiting_run"
grace_signal "SIGTERM while waiting for PR checks: idle, exit 143" pr "$pr_working
idle id=ci/pr-17 app=ci msg=Cancelled while waiting for CI" "$waiting_checks"

# Without proof of a push there is nothing to wait for. These change $pushed, so they run last.
pushed_git commit -q --allow-empty -m unpushed || exit 2
after_push "unpushed commit: no lookup by commit" "$working
$done_report" "" "$list_branch
gh run watch 4242 --exit-status" "$CW" run
after_push "pr with an unpushed commit: straight to the watch" "$pr_working
$pr_done" "" "gh pr checks --watch" "$CW" pr
pushed_git checkout -q --no-track -b local-only || exit 2
after_push "branch without an upstream: no lookup by commit" "$working
$done_report" "" "gh run list --branch local-only --limit 1
gh run watch 4242 --exit-status" "$CW" run
# HEAD equals this upstream, but a local branch is not a push.
pushed_git checkout -q --track -b tracks-local local-only || exit 2
after_push "upstream that is a local branch: no lookup by commit" "$working
$done_report" "" "gh run list --branch tracks-local --limit 1
gh run watch 4242 --exit-status" "$CW" run

t "workflow name starting with a hyphen: reports are not dropped" 0 \
"working id=ci/lint app=ci msg=-lint: Add feature
done id=ci/lint app=ci msg=-lint: success" -- FAKE_GH_WORKFLOW=-lint "$CW" run
t "workflow name with newline: slugged to single-line id" 0 \
"working id=ci/Build-Test app=ci msg=Build Test: Add feature
done id=ci/Build-Test app=ci msg=Build Test: success" -- FAKE_GH_WORKFLOW=$'Build\nTest' "$CW" run
# ci-wait killed outright cannot stop its job reporter; the reporter must notice and exit
# instead of polling gh forever.
gate=$RUN/orphan
mkdir -p -- "$gate/jobs" || exit 2
printf '{"jobs":[{"databaseId":11,"name":"build","status":"in_progress","conclusion":""}]}\n' >"$gate/jobs/current.json"
FAKE_GH_JOBS_DIR="$gate/jobs" FAKE_GH_WATCH_GATE="$gate" "$CW" "${target[@]}" >"$gate/out" 2>"$gate/err" &
wrapper_pid=$!
if wait_ready "$gate" && wait_for_file "$gate/jobs/reporter.pid" 400; then
  read -r reporter_pid <"$gate/jobs/reporter.pid"
  kill -KILL "$wrapper_pid" 2>/dev/null
  wait "$wrapper_pid" 2>/dev/null
  wrapper_pid=
  for ((i = 0; i < 160; i++)); do
    kill -0 "$reporter_pid" 2>/dev/null || break
    sleep 0.05
  done
  if kill -0 "$reporter_pid" 2>/dev/null; then
    bad "job reporter outlived a killed ci-wait" "reporter pid=$reporter_pid"
    kill -TERM "$reporter_pid" 2>/dev/null
  else
    ok "job reporter exits when ci-wait is killed"
  fi
  : >"$gate/release"
else
  bad "orphan reporter fixture" "$(cat "$gate/err")"
  stop_wrapper
fi

if python3 -I "$ROOT/bin/ci-wait-jobs" >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && grep -Fq 'started by ci-wait' "$RUN/err" && ! grep -Fq Traceback "$RUN/err"; then
  ok "ci-wait-jobs run directly: one-line usage error"
else
  bad "ci-wait-jobs run directly" "rc=$rc" "$(cat "$RUN/err")"
fi

for bad_arg_case in "--repo" "--repo=" "--repo=-bad" "--unknown-option"; do
  if "$CW" run "$bad_arg_case" >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
  if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && [ -s "$RUN/err" ]; then
    ok "ci-wait rejects $bad_arg_case with exit 2"
  else
    bad "ci-wait $bad_arg_case" "rc=$rc" "$(cat "$RUN/err")"
  fi
done
if "$CW" run -R --help >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && grep -Fq 'needs OWNER/REPO' "$RUN/err"; then
  ok "ci-wait rejects -R --help with exit 2"
else
  bad "ci-wait -R --help" "rc=$rc" "$(cat "$RUN/err")"
fi

mkdir -p "$RUN/relsym/real" "$RUN/relsym/sub" "$RUN/relsym/jobs" || exit 2
ln -s "$CW" "$RUN/relsym/real/ci-wait"
ln -s "$ROOT/bin/ci-wait-jobs" "$RUN/relsym/real/ci-wait-jobs"
ln -s ../real/ci-wait "$RUN/relsym/sub/ci-wait"
cat >"$RUN/relsym/jobs/1.json" <<'JSON'
{"jobs":[{"databaseId":101,"name":"unit","status":"in_progress"},{"databaseId":102,"name":"lint","status":"queued"}]}
JSON
rel_gate=$RUN/relsym
(
  cd "$rel_gate/sub" || exit 2
  FAKE_GH_JOBS_DIR="$rel_gate/jobs" \
    FAKE_GH_LOG="$rel_gate/gh.log" \
    FAKE_GH_WATCH_GATE="$rel_gate" \
    FAKE_GH_WATCH_TIMEOUT=90 \
    FAKE_GH_CONCLUSION=success \
    bash ci-wait "${target[@]}" >"$rel_gate/out" 2>"$rel_gate/err"
) &
wrapper_pid=$!
if wait_ready "$rel_gate" && wait_for_record "$rel_gate/out" '"id":"ci/Build-Test-Linux/101"' 100; then
  : >"$rel_gate/release"
  wait "$wrapper_pid"; rc=$?
  wrapper_pid=
  bellwether decode <"$rel_gate/out" >"$rel_gate/records"
  if [ "$rc" = 0 ] &&
    grep -Fq '"id":"ci/Build-Test-Linux/101"' "$rel_gate/records" &&
    grep -Fq '"msg":"unit: in_progress"' "$rel_gate/records"; then
    ok "relative symlink ci-wait without slash resolves ci-wait-jobs"
  else
    bad "relative symlink ci-wait without slash resolves ci-wait-jobs" "rc=$rc" "$(cat "$rel_gate/records")"
  fi
else
  stop_wrapper
  bad "relative symlink ci-wait without slash resolves ci-wait-jobs" "ci-wait-jobs did not emit child job records"
fi
if "$CW" run 123 456 >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && grep -Fq 'unexpected argument 456' "$RUN/err"; then
  ok "ci-wait rejects extra positional argument with exit 2"
else
  bad "ci-wait extra positional argument" "rc=$rc" "$(cat "$RUN/err")"
fi
if "$CW" run -- 123 456 >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && grep -Fq 'unexpected argument 456' "$RUN/err"; then
  ok "ci-wait rejects extra positional argument after -- with exit 2"
else
  bad "ci-wait extra positional argument after --" "rc=$rc" "$(cat "$RUN/err")"
fi
for dup_mode in "run pr" "pr run" "123 pr"; do
  # shellcheck disable=SC2086
  if "$CW" $dup_mode >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
  if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && grep -Fq 'unexpected argument' "$RUN/err"; then
    ok "ci-wait rejects '$dup_mode' with exit 2"
  else
    bad "ci-wait '$dup_mode'" "rc=$rc" "$(cat "$RUN/err")"
  fi
done
if "$CW" run "" >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && grep -Fq 'target must not be empty' "$RUN/err"; then
  ok "ci-wait rejects empty target with exit 2"
else
  bad "ci-wait empty target" "rc=$rc" "$(cat "$RUN/err")"
fi
if "$CW" run -- -123 >"$RUN/out" 2>"$RUN/err"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ ! -s "$RUN/out" ] && grep -Fq 'invalid target -123' "$RUN/err"; then
  ok "ci-wait rejects flag-like target after -- with exit 2"
else
  bad "ci-wait flag-like target after --" "rc=$rc" "$(cat "$RUN/err")"
fi
if "$CW" --help >"$RUN/out" 2>"$RUN/err" && grep -Fq 'ci-wait:' "$RUN/out"; then
  ok "ci-wait --help prints usage and exits 0"
else
  bad "ci-wait --help" "$(cat "$RUN/out" "$RUN/err")"
fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
