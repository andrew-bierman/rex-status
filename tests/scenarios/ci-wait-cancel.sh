# Observe the same live transition, then send Ctrl-C to the foreground PTY job.
# shellcheck source=tests/scenarios/ci-wait.sh
. "$ROOT/tests/scenarios/ci-wait.sh" || return 1
SCENARIO_END='^ci/Build-Test-Linux\tidle\t'
cancel_ci_wait() { send_key ctrl+c; }
scenario_drive() { drive_ci_wait cancel_ci_wait; }
