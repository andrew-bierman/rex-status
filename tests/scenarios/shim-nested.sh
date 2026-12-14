# The enclosing PTY owns build and succeeds after its shimmed child exits 2.
SCENARIO_SHIM_COMMANDS=make
SCENARIO_CMD=$(cat <<'COMMAND'
bash --noprofile --norc -p -c 'bellwether emit idle --app fixture --msg "Root ready" && PATH="$REX_STATUS_TEST_SHIMS:$PATH" bellwether run --pty --id build --app outer --msg "Outer working" --done-msg "Outer finished" -- bash --noprofile --norc -p -c "make fail; test \$? -eq 2"'
COMMAND
)
SCENARIO_END='^build\tdone\t'
