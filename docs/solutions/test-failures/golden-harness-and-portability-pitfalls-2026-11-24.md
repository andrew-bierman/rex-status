---
title: Golden harness and portability pitfalls found in review
date: 2026-11-24
category: test-failures
module: tests
problem_type: test_failure
component: testing_framework
symptoms:
  - "Goldens pass on the author's checkout and fail anywhere else"
  - "tests/golden.sh --update records a timed-out run as the expected output"
  - "bin/ci-wait aborts with 'repo[@]: unbound variable' on bash 3.2"
root_cause: missing_validation
resolution_type: test_fix
severity: medium
tags: [golden-files, normalization, bash-portability, set-u, update-flag]
---

# Golden harness and portability pitfalls found in review

## Problem
Three review findings shared one shape: a guard looked present but did not cover the real
case. Fixed in commit 357f33c (local, unpushed at time of writing).

## What went wrong and the rule
1. **Absolute paths in goldens.** Scenarios pass `$REX_STATUS_ROOT` to the command, so the
   committed output held the author's checkout path. Normalize every environment-derived
   value in `tests/normalize.py` (`<ROOT>`, durations). Guarded by `tests/hygiene.sh`.
2. **`--update` blessed broken runs.** A timeout still reached the update branch. Any failure
   path (drive timeout, end state never reported, prompt never returned) must set a flag that
   skips both comparison and update and returns non-zero. Read the exit status from the
   `PROMPT_COMMAND` log (`REX_STATUS_RC_LOG`, `tests/golden-rc.bash`), never by typing
   `echo $?` into a shell that may still be running the command. Not covered by an automated
   test: forcing a timeout needs a live Rex session. Review any change to `run_scenario`
   against this rule by hand.
3. **Empty array under `set -u`.** `"${arr[@]}"` aborts on bash < 4.4 (macOS 3.2). Use
   `${arr[@]+"${arr[@]}"}` in `bin/` and `shell/`. Guarded by `tests/hygiene.sh`. The fix
   itself is UNTESTED on bash 3.2/4.3: only bash 5.3 is installed here. Verify with the Mac
   checklist in the README.

## Classes to check in any Rex-status change
Earlier reviews of this repo reported these classes (taken from the review summaries, not re-verified line by line here). Use them as a checklist.
- Secrets in logs or argv: never put tokens in report `msg`, in `gh`/`bellwether` argv, or in
  committed fixtures (capture-fixtures.sh scrubs `/home/<user>`; extend it for new secrets).
- Log corruption under concurrency: shared logs must be appended with single atomic writes or
  per-process files.
- Destructive actions need a confirm step (installer stays print-only; sessions killed by the
  harness must be the throwaway ones it created).
- Shell snippets: no `eval`, no aliases (aliases do not apply in scripts and shadow commands);
  define functions and gate on all three fds.
- Stale state after SIGKILL: `kill -9` of bellwether leaves a `working` record (README limits).
- Flaky tests: replace sleeps with waiting on an observable state.
- README claims must have a test or be labelled UNTESTED.

## Prevention
- `tests/hygiene.sh` (wired into `mise run test`, task `test:hygiene`) covers items 1 and 3.
  Proven by failing on a mutated copy of the tree for each defect.
- When a harness has an auto-rewrite mode, test or review the failure path first.
