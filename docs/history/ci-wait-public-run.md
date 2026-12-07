# Public GitHub Actions comparison for ci-wait

On December 7, 2026 UTC, `ci-wait` watched a completed public run and
returned `0`. Rex recorded `working` and then `done` for `ci/CI`.

## Run and commands

The run was attempt 1 of `43798314546` in `bscott/bellwether`. The capture
used a clean Rex Status checkout at `307c8f0c68c284d8fad11a4c9344cd9782cb7dce`,
GitHub CLI `2.102.1` (`/usr/bin/gh`), Rex `0.1.0-preview.22` (API 19), and
Bellwether `0.1.2`. [GitHub Actions run](https://github.com/bscott/bellwether/actions/runs/43798314546)

Inside the Rex terminal, `gh repo view` confirmed `PUBLIC` visibility and a
preflight `gh run view` confirmed access to attempt 1 using the existing GitHub
CLI authorization. The same run-view command captured the before and after
snapshots.

```bash
gh repo view bscott/bellwether --json nameWithOwner,visibility
gh run view 43798314546 -R bscott/bellwether --json url,databaseId,attempt,workflowName,status,conclusion
bin/ci-wait run 43798314546 -R bscott/bellwether
```

The wrapper made these read-only GitHub calls in order.

```bash
gh run view 43798314546 -R bscott/bellwether --json workflowName,displayTitle --jq '.workflowName + "\t" + .displayTitle'
gh run watch 43798314546 -R bscott/bellwether --exit-status
gh run view 43798314546 -R bscott/bellwether --json conclusion --jq '.conclusion'
```

## GitHub snapshots

The timestamps mark the start of each snapshot in UTC. Both commands returned
the canonical run URL linked above.

| Observation | Timestamp | Run ID | Attempt | Workflow | Status | Conclusion |
| --- | --- | --- | --- | --- | --- | --- |
| Before watch | 2026-12-07T03:00:10Z | 43798314546 | 1 | CI | `completed` | `success` |
| After watch | 2026-12-07T03:00:13Z | 43798314546 | 1 | CI | `completed` | `success` |

## Rex observations

The terminal ran on a private Rex server with its own Unix socket in an
SSD-backed scratch directory and restore disabled. The session-scoped event
stream reported `client_connected` before the watch began. The
`program_status_changed` events below came from session
`session:01a24e71-c9dc-75b0-8a14-9254bf084c97`, block
`block:01a24e71-c9dc-7a74-8503-67b5f0ce74f1`, in stream order.

| Timestamp (UTC) | Record ID | State | App | Message |
| --- | --- | --- | --- | --- |
| 2026-12-07T03:00:12.010168502Z | `ci/CI` | `working` | `ci` | CI: chore: release v0.1.2 (#1) |
| 2026-12-07T03:00:13.103228832Z | `ci/CI` | `done` | `ci` | CI: success |

After the `done` event, `rex block call -s SESSION -b BLOCK program_status`
returned one record for `ci/CI`. Its state was `done`, its app and effective app
were both `ci`, and its message was `CI: success`. Its update timestamp matched
the final event. The terminal printed `Run CI (43798314546) has already completed
with 'success'`, and the shell saved the wrapper's exit code `0` immediately
after it returned. The event reader, session, and private server were closed
after capture.

## Interpretation

GitHub reported `completed` and `success` throughout the observation. Rex's
`working` state marks `ci-wait` starting its watch. Rex then reported `done`
when the wrapper retrieved the successful conclusion. The final message and
exit code agree with GitHub's result.
