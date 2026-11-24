# OPEN RISK: a wrapped program that sends OSC 7501 itself (stand-in for claude/codex), under
# `bellwether run --pty`. Does bellwether demote itself to the child record "bellwether"?
SCENARIO_CMD='bellwether run --pty --app outer -- emitter'
SCENARIO_END='^\(root\)\tidle\t-\t-\temitter\tReady'
