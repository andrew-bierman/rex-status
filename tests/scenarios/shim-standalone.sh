# Keep a distinct root record and opt in only in the startup-free command shell.
SCENARIO_SHIM_COMMANDS=make
SCENARIO_CMD=$(cat <<'COMMAND'
bash --noprofile --norc -p -c 'bellwether emit idle --app fixture --msg "Root ready" && PATH="$REX_STATUS_TEST_SHIMS:$PATH" make ok'
COMMAND
)
SCENARIO_END='^shim-make\tdone\t'
