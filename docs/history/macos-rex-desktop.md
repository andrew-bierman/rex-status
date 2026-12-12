# macOS Rex desktop verification

## Run identity

Access checks ran on December 12, 2026, at approximately 02:15–02:16 UTC. The Mac
desktop run was blocked before session setup. The isolated Linux worktree
confirmed the pinned candidate with `git rev-parse HEAD`.

| Setup item | Recorded value |
| --- | --- |
| Candidate | `cf27c8e4795dd6fbb05894a324c28a5918163941`. The candidate checkout on the Mac was blocked. |
| Desktop client | Rex for macOS `1.0.0` from `rex client ls --json`. The exact app build, macOS build, and Mac architecture were unavailable. |
| Server topology | The Mac client was connected over Tailscale to the runner's Linux x86_64 Rex server, `0.1.0-preview.22` (API 19). The Mac-hosted Rex endpoint rejected the runner's identity before reporting its build or API revision. |
| Shell and tooling | The planned setup used `/bin/zsh -f` and Bellwether `0.1.2`. The Mac shell and Bellwether versions were unavailable. |
| Presets and wrappers | The planned setup used `$XDG_CONFIG_HOME/bellwether/presets.toml`, with session-local `make` and `terraform` executables first on `PATH`. Their resolved paths and wrapper functions could not be checked on the Mac. |

## Access observations

The commands below use `$mac_alias`, `$mac_host`, and `$mac_rex_host` for the
configured Mac alias, the Mac's Tailscale hostname, and the Mac-hosted Rex
endpoint, respectively.

1. `rex hosts check --json` returned an empty host list. `rex whoami --json`
   identified the Linux server. `rex client ls --json` reported a connected Mac
   desktop client with a session on that Linux server.
2. `rex -S "$mac_alias" whoami --json` failed to resolve the configured alias.
   `rex -S "$mac_host" whoami --json` reached the Mac's network node, where
   the probed Rex API ports refused the connections. The SSH alias also failed
   to resolve. A batch-mode SSH check against the Mac hostname stopped at
   host-key verification.
3. `rex --timeout 5s -S "$mac_rex_host" whoami --json` reached the Mac-hosted
   Rex endpoint. It returned `forbidden: tagged tailscale nodes are not the node owner identity`.
   That rejection blocked access to an authorized macOS Rex session.

## Reproduce on an authorized Mac

The following setup remains pending. Create a disposable Mac-hosted Rex session
with a job tab and a second selectable tab. Keep stdin, stdout, and stderr
attached to the Rex terminal. Start system zsh and record the candidate, host,
tool, client, and server identities.

```sh
mise install 'github:bscott/bellwether@0.1.2'
mise exec 'github:bscott/bellwether@0.1.2' -- /bin/zsh -f
```

Run the remaining setup commands inside that shell.

```sh
run_dir=$(mktemp -d "$HOME/Library/Caches/rex-status-macos.XXXXXX")
git clone --no-checkout https://github.com/andrew-bierman/rex-status "$run_dir/checkout"
cd "$run_dir/checkout"
git checkout --detach cf27c8e4795dd6fbb05894a324c28a5918163941
date -u +%FT%TZ
git rev-parse HEAD
sw_vers
uname -m
/bin/zsh --version
bellwether --version
rex whoami --json
rex client ls --json

export XDG_CONFIG_HOME="$run_dir/config"
mkdir -p "$XDG_CONFIG_HOME/bellwether" "$run_dir/bin"
cp presets/presets.toml "$XDG_CONFIG_HOME/bellwether/presets.toml"
cp tests/fake-bin/terraform "$run_dir/bin/terraform"
awk '
  /^  ok\)/ { sub(/sleep 0\.35/, "sleep 3") }
  /^  slow\)/ {
    print "  tab-state) sleep 8; exit 0 ;;"
    print "  slow) sleep 60; exit 0 ;;"
    next
  }
  { print }
' tests/fake-bin/make > "$run_dir/bin/make"
chmod +x "$run_dir/bin/make" "$run_dir/bin/terraform"
export PATH="$run_dir/bin:$PATH"
. ./shell/rex-status.zsh
printf '%s\n' "$run_dir"
printf '%s\n' "$XDG_CONFIG_HOME/bellwether/presets.toml"
type make terraform
whence -p make terraform
```

Record the absolute run directory printed during setup. Start a fresh job tab
for each case, or record its initial state before reuse. In each fresh tab,
start the same system zsh under Bellwether.

```sh
mise exec 'github:bscott/bellwether@0.1.2' -- /bin/zsh -f
```

In the new zsh, set `run_dir` to the absolute path recorded during setup and
load the existing fixtures.

```sh
run_dir='/absolute/path/from/setup'
cd "$run_dir/checkout"
export XDG_CONFIG_HOME="$run_dir/config"
export PATH="$run_dir/bin:$PATH"
. ./shell/rex-status.zsh
```

Immediately before running each workload, run these checks in the job tab.

```sh
type make terraform
whence -p make terraform
```

Confirm that `type` reports both wrapper functions and `whence -p` reports
`$run_dir/bin/make` and `$run_dir/bin/terraform`. Keep stdin, stdout, and
stderr attached to the Rex terminal. Record the client and server build
identifiers and topology for the actual run.

## Core case dispositions

The runner had no authorized Mac session for the workloads. It collected no
Mac tab transitions, prompt observations, or program-status records. In a
future run, confirm the job tab and foreground command before entering a
response or sending Ctrl-C.

| Requirement | Workload | Expected transition | Observed result | Disposition |
| --- | --- | --- | --- | --- |
| REQ-002 | Start `make tab-state` and promptly select the other tab. | The spinner changes to a done marker while the job tab stays unfocused. | No unfocused tab observation. | **Blocked** |
| REQ-003 | Start `make ok` in a separate job tab. | At least two visible pie or percentage readings show increasing progress before exit. | No progress readings. | **Blocked** |
| REQ-004 | Run `terraform apply`, wait for `Enter a value:`, and enter `yes` in the job tab. | The blocked indicator appears at the prompt and clears after the response. | No prompt or indicator observation. | **Blocked** |
| REQ-005 | Run `make slow`, wait for the spinner, and send Ctrl-C in the job tab. Record exit `130` if captured. | The prompt returns, the tab goes idle, and the spinner clears. | No cancellation or exit observation. | **Blocked** |
| REQ-006 | Run the nested workload below and inspect both records in the same session. | `build/make` reaches done while `build` stays working. `build` completes on its own exit. | No client observation or scoped status query. | **Blocked** |

If the desktop client does not expose separate records, prepare the fallback
before starting the nested workload. In an observer shell connected to the
verified Mac-hosted Rex server, list the sessions and copy the disposable
session's full ID into `session`. Then list that session's blocks and copy the
job tab terminal's full block ID into `block`.

```sh
rex session ls --json
session='<disposable session ID>'
rex block ls -s "$session" --json
block='<job tab terminal block ID>'
```

Start the event stream in a second shell connected to the same verified Mac
Rex server. Use the disposable session ID from the observer shell. Leave the
stream running during the workload and keep the observer shell available for
both `program_status` queries.

```sh
session='<same disposable session ID>'
rex events -s "$session" --json
```

Run the nested workload in the job tab.

```sh
bellwether run --app outer --id build -- /bin/zsh -fc '
  . ./shell/rex-status.zsh
  make ok && sleep 5
'
```

From the observer shell with both IDs set, query the job block during child
progress and again after the child finishes while the parent is still running.

```sh
rex block call -s "$session" -b "$block" program_status
```

Capture the parent and child identifiers and the order of their transitions.
Stop the event stream after recording the parent's completion.

## Optional checks

| Check | Disposition |
| --- | --- |
| Session picker | Skipped. The disposable Mac session was unavailable. |
| Dock badge, sounds, and notifications | Skipped. The disposable Mac session was unavailable. |
| Claude PTY integration | Skipped. A disposable Mac session and a scoped Claude client run were unavailable. |
| `bellwether probe` | Skipped. The supported-terminal comparison required a Mac Rex tab. |
| Supplemental system zsh repeat | Skipped. The runner could not access a Mac shell. |
| Live `ci-wait` | Skipped. The desktop observation required a Mac Rex tab. |

## Captures and cleanup

The access observations are the evidence for this attempt. No desktop captures
or raw session events were collected. The runner was blocked before creating
a Mac session, checkout, or fixture copies. For a future run, close the
disposable session and remove its `run_dir` after retaining permitted captures.

The desktop release gate remains open. [Mac client checklist](../MAC-CHECKLIST.md#core-checks) · [Release roadmap](../ROADMAP.md#macos-rex-desktop)
