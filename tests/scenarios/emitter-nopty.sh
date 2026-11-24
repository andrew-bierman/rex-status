# OPEN RISK, no --pty: bellwether does not read the child's output, so there is no demotion.
SCENARIO_CMD='bellwether run --app outer -- emitter'
SCENARIO_END='^\(root\)\tidle\t-\t-\temitter\tReady'
