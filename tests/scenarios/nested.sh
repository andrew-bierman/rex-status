# A wrapped command started inside another `bellwether run` (no pty on the outer one): the inner
# record is reported beneath the outer one via BELLWETHER_PARENT_ID (build -> build/make).
SCENARIO_CMD='bellwether run --app outer --id build -- bash -c ". $REX_STATUS_ROOT/shell/rex-status.bash; make ok"'
SCENARIO_END='^build\t(done|error|idle)\t'
