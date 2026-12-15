# Drive two jobs snapshots through Bellwether's default terminal emission.
cat >"$dir/current.json" <<'JSON' || return 1
{"jobs":[
  {"databaseId":101,"name":"Lint","status":"completed","conclusion":"success"},
  {"databaseId":102,"name":"Test","status":"in_progress","conclusion":""},
  {"databaseId":103,"name":"Package","status":"queued","conclusion":""}
]}
JSON
printf -v SCENARIO_CMD 'bellwether emit done --app terminal --msg %q && FAKE_GH_WATCH_GATE=%q FAKE_GH_JOBS_DIR=%q FAKE_GH_WATCH_TIMEOUT=60 bin/ci-wait run 4242 -R example/rex-status' \
  'Seeded terminal root' "$dir" "$dir"
SCENARIO_END='^ci/Build-Test-Linux\tdone\t'

drive_ci_wait() {
  local finish=$1 watch_pid reporter_pid
  wait_report '^ci/Build-Test-Linux/103\tidle\t' 20 || return 1
  capture_live_snapshot before-job-update || return 1

  cat >"$dir/next.json" <<'JSON' || return 1
{"jobs":[
  {"databaseId":103,"name":"Package","status":"in_progress","conclusion":""},
  {"databaseId":101,"name":"Lint","status":"completed","conclusion":"success"},
  {"databaseId":102,"name":"Test","status":"completed","conclusion":"success"}
]}
JSON
  mv "$dir/next.json" "$dir/current.json" || return 1
  wait_report '^ci/Build-Test-Linux/103\tworking\t' 20 || return 1
  capture_live_snapshot after-job-update || return 1

  read -r watch_pid <"$dir/ready" && read -r reporter_pid <"$dir/reporter.pid" || return 1
  if ! [[ $watch_pid =~ ^[1-9][0-9]*$ && $reporter_pid =~ ^[1-9][0-9]*$ ]] ||
     ! kill -0 "$watch_pid" 2>/dev/null || ! kill -0 "$reporter_pid" 2>/dev/null; then
    echo 'FAIL: expected the fixture watch and reporter to be running' >&2
    return 1
  fi
  "$finish" || return 1
  wait_report "$SCENARIO_END" 20 || return 1
  if kill -0 "$watch_pid" 2>/dev/null || kill -0 "$reporter_pid" 2>/dev/null; then
    echo 'FAIL: fixture watch or reporter survived the final workflow report' >&2
    return 1
  fi
  echo "Verified watch and reporter exited for $name"
}

release_ci_wait() { touch "$dir/release"; }
scenario_drive() { drive_ci_wait release_ci_wait; }
