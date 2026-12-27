#!/usr/bin/env bash
# Everything, in order of cost. Each part also runs alone (see mise.toml tasks).
# The golden part needs a reachable Rex server and creates throwaway sessions; set
# REX_STATUS_SKIP_GOLDEN=1 to run without Rex.
set -u
here=$(cd "$(dirname "$0")" && pwd)
fail=0
for part in hygiene.sh shell.sh ci-wait.sh rex-omni.py rex-pigeon-status.py presets.sh golden.sh rex-pigeon-status-e2e.sh rex-pigeon-detectors-e2e.sh rex-triage-e2e.sh amber-readme-e2e.sh; do
  if [[ "$part" == golden.sh || "$part" == rex-pigeon-status-e2e.sh || "$part" == rex-pigeon-detectors-e2e.sh || "$part" == rex-triage-e2e.sh || "$part" == amber-readme-e2e.sh ]] && [ "${REX_STATUS_SKIP_GOLDEN:-}" = 1 ]; then echo "== skipping $part"; continue; fi
  echo "== $part"
  "$here/$part" || fail=1
done
[ "$fail" = 0 ] && echo "ALL PASSED" || echo "SOMETHING FAILED"
exit $fail
