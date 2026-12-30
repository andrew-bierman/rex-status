#!/usr/bin/env bash
# Everything, in order of cost. Each part also runs alone (see mise.toml tasks).
# The parts from amber-compat.sh on need the rex CLI; those that need a server start a disposable one. Set
# REX_STATUS_SKIP_GOLDEN=1 to skip them all.
set -u
here=$(cd "$(dirname "$0")" && pwd)
trap 'exit 130' INT
trap 'exit 143' TERM
fail=0
for part in hygiene.sh isolated-rex-test.py shell.sh ci-wait.sh ci-wait-jobs.py rex-omni.py rex-pigeon-status.py presets.sh; do
  echo "== $part"
  "$here/$part" || { echo "FAILED $part"; fail=1; }
done
for part in amber-compat rex-action-e2e golden rex-pigeon-status-e2e rex-pigeon-detectors-e2e rex-triage-e2e amber-readme-e2e; do
  if [ "${REX_STATUS_SKIP_GOLDEN:-}" = 1 ]; then echo "== skipping $part"; continue; fi
  echo "== $part"
  bash "$here/$part.sh" || { echo "FAILED $part"; fail=1; }
done
[ "$fail" = 0 ] && echo "ALL PASSED" || echo "SOMETHING FAILED"
exit $fail
