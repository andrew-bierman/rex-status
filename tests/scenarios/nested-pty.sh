# Same, but the outer run uses --pty, so the inner bellwether's reports travel through the
# outer one's pseudo-terminal scanner. Expect the same ids; the outer must not "move" because
# the inner reports on a different record (bellwether NOTES.md, watch mode).
SCENARIO_CMD='bellwether run --pty --app outer --id build -- bash -c ". $REX_STATUS_ROOT/shell/rex-status.bash; make ok"'
SCENARIO_END='^build\t(done|error|idle)\t'
