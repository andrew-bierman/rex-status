# The run fails: the workflow record ends in error, the job records are cleared, and ci-wait keeps gh's status.
# shellcheck source=tests/scenarios/ci-wait.sh
. "$ROOT/tests/scenarios/ci-wait.sh" || return 1
SCENARIO_CMD="export FAKE_GH_CONCLUSION=failure; $SCENARIO_CMD"
SCENARIO_END='^ci/Build-Test-Linux\terror\t'
SCENARIO_RC=1
