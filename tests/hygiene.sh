#!/usr/bin/env bash
# Cheap static guards for defect classes review has already found here. No Rex, no bellwether.
#   tests/hygiene.sh [ROOT]     (ROOT defaults to the repo; tests pass a mutated copy)
# 1. Committed test output must not embed a machine-specific home path. Goldens are normalized
#    (tests/normalize.py: <ROOT>, durations); a leak makes them fail on every other checkout.
#    Fixtures use the placeholder /home/user.
# 2. Shipped scripts (bin/, shell/) must not expand an array bare. On bash < 4.4 (stock macOS
#    3.2) "${arr[@]}" of an empty array aborts under set -u. Use ${arr[@]+"${arr[@]}"}.
set -u
ROOT=$(cd "${1:-$(dirname "$0")/..}" && pwd)
fail=0
bad() { fail=1; echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# -o judges each path on its own, so neither a placeholder on the same line nor a checkout under
# /home/user hides a leak.
leaks=$(cd "$ROOT" && grep -rnoE '/home/[A-Za-z0-9._-]+|/Users/[A-Za-z0-9._-]+' tests/golden tests/fixtures 2>/dev/null | grep -v ':/home/user$')
if [ -n "$leaks" ]; then
  bad "home path in committed test output" "$leaks" \
    "normalize it in tests/normalize.py (as <ROOT>) and regenerate: tests/golden.sh --update" \
    "fixtures: scrub with tests/capture-fixtures.sh"
else echo "PASS no home path in goldens or fixtures"; fi

bare=$(grep -rnE '"\$\{[A-Za-z_][A-Za-z0-9_]*\[@\]\}"' "$ROOT/bin" "$ROOT/shell" "$ROOT/scripts" 2>/dev/null | grep -vE '\[@\]\+')
if [ -n "$bare" ]; then
  bad "bare array expansion in shipped script (breaks on bash < 4.4 under set -u)" "$bare" \
    'write ${arr[@]+"${arr[@]}"}'
else echo "PASS no bare array expansion in bin/, shell/, or scripts/"; fi

exit $fail
