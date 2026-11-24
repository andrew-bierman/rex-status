# Ctrl-C while the wrapped command runs: the record ends idle (spec: "When the user interrupts or
# cancels a program, report idle"), and the shell sees the command's death by SIGINT (rc=130).
SCENARIO_CMD='make slow'
scenario_drive() {
  wait_report '^\(root\)\tworking\t25\t' 20 || return 1
  send_key ctrl+c
}
