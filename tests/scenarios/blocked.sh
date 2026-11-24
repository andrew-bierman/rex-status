# terraform apply stops at "Enter a value:" -> blocked kind=permission until the user types yes.
SCENARIO_CMD='terraform apply'
scenario_drive() {
  wait_report '^\(root\)\tblocked\t-\tpermission\t' 20 || return 1
  sleep 0.5
  send_line yes
}
