# rex-status

Shell wrappers and presets that make long-running dev tools (make, pytest, npm, terraform and more) report a spinner, percent, blocked and done state to your Rex tab.

## Why

Rex can show a program's state in the tab header, but only if the program reports it. Most dev tools do not. [bellwether](https://github.com/bscott/bellwether) can wrap a command and report for it. rex-status wires that up for the tools you actually run, so you do not type `bellwether run` by hand.

Nothing is reimplemented here. bellwether does the PTY, the OSC 7501 encoding, exit codes and signals. The protocol is [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status).

## Install

### Requirements

- Rex `1.0.1+` with OSC 7501 support.
- [mise](https://mise.jdx.dev) (or `brew` / `cargo`) for [bellwether](https://github.com/bscott/bellwether), plus `bash`, `zsh`, or `fish`.

### With Amber (recommended)

Add `rex-status` to `~/.config/rex/init.lua` (`main = "rex_status"` is required because the Lua module name differs from the repository name):

```lua
local amber = dofile(os.getenv("HOME") .. "/.local/share/rex/amber/amber.lua")

amber.setup({
  plugins = {
    {
      "andrew-bierman/rex-status",
      main = "rex_status",
      version = "^0.1.0",
      build = 'mkdir -p "$AMBER_PREFIX/bin" && install -m 755 bin/ci-wait bin/ci-wait-jobs bin/rex-omni "$AMBER_PREFIX/bin/"',
    },
  },
})
```

If you installed Amber with Homebrew, replace the `dofile` path with the path printed by `brew info amber-rex` (for example `/opt/homebrew/opt/amber-rex/libexec/amber.lua`). If your `init.lua` already loads `amber` earlier, omit the `local amber = ...` line.

Then reload Rex and install:

```sh
rex config reload
amber install andrew-bierman/rex-status
mise use -g "github:bscott/bellwether@0.1.2"
```

The `build` step installs `ci-wait`, `ci-wait-jobs`, and `rex-omni` into `$AMBER_PREFIX/bin`, and the `lua/rex_status` shim registers the `rex_status_info` action (which returns the shell `source` snippet for your Amber checkout).

### Manual install (without Amber)

```sh
mise use -g "github:bscott/bellwether@0.1.2"     # bellwether, on PATH in every directory
git clone https://github.com/andrew-bierman/rex-status ~/.local/share/rex-status
~/.local/share/rex-status/shell/install.sh       # secondary helper; prints setup commands and edits nothing
```

`install.sh` picks your shell from `$SHELL` and prints these setup steps.

1. a `source ".../shell/rex-status.<shell>"` line for your rc file;
2. the opt-in installer command for PATH shims;
3. the optional command to copy `presets/presets.toml` into your Bellwether config.

To enable interactive wrappers, add the printed source line to your shell's startup file. Open a new shell and check the setup from any directory.

```sh
bellwether --version
type make          # should say "make is a function"
```

If `bellwether --version` fails in a new shell, the wrappers stay silent and run every command unwrapped. Without mise: `brew install bscott/tap/bellwether` or `cargo install bellwether-cli`.

Presets are optional. Without them you still get `working`, `done` and `error`, plus bellwether's built-in git, cargo, sudo and ssh prompts. bellwether reads one user file only, so if you already have `~/.config/bellwether/presets.toml`, merge by hand. Names must not collide.

## Opt in to PATH shims

Use shims for Rex terminal jobs started by editors, recipes, or scripts that
inherit your PATH. From a Bash shell with Bellwether and make available, install
the links and prepend the printed `bin` directory for this shell and its children.
The installer defaults to `${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims`.

```bash
path_before_shims=$PATH
shim_bin=$("$HOME/.local/share/rex-status/shell/install-shims.sh") &&
  export PATH="$shim_bin:$PATH"
bash --noprofile --norc -p -c 'type -a make'
```

The first path printed should be the rex-status link. The next applicable
executable is the one the shim runs. Keep your usual version-manager directory
in its existing position relative to other tool directories. If its `make` was
first before opting in, the shim delegates to it with your original working
directory, so project-specific version selection still applies. When you also
source a rex-status wrapper, it delegates to the selected shim for a single
reporting lifecycle.

In a Rex terminal, run the demo build from outside the checkout. The Bash
invocation skips startup files and imported shell functions.

```bash
mkdir -p "$HOME/.cache/rex-status-demo" && cd "$HOME/.cache/rex-status-demo"
printf 'test:\n\t@sleep 1\n\t@echo shim-demo\n' > Makefile
bash --noprofile --norc -p -c 'make test'
```

The build prints `shim-demo` and Rex receives `working` then `done` on
`shim-make`. Under an enclosing producer such as `build`, the shim reports
on `build/shim-make`. Concurrent invocations of the same command under one
parent share that child slot. The tool runs plain for skipped subcommands, if
any standard stream is redirected away from a terminal, if Bellwether is missing
or fails its version check, or if you set `REX_STATUS=0` or `BELLWETHER=0`.

To refresh the installed allowlist, install into a new destination and swap the
PATH entry. This example leaves make and pytest on the allowlist.

```bash
shim_next=$(REX_STATUS_COMMANDS="make pytest" \
  "$HOME/.local/share/rex-status/shell/install-shims.sh" \
  "${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims-next") &&
  export PATH="$shim_next:$path_before_shims"
```

Roll back with `export PATH="$shim_bin:$path_before_shims"`. Restoring the original
PATH disables the shims and lets you verify ordinary lookup.

```bash
export PATH="$path_before_shims"
bash --noprofile --norc -p -c 'type -a make; make test'
```

For a persistent opt-in, prepend the installed path in your shell startup file
or the task's environment. Remove that entry to disable it for new processes.
You can remove an installed shim directory once no shell or task uses it.

## Quick start

In a Rex tab, in a shell that sourced the snippet. This makes a throwaway Makefile, so it works in any directory:

```sh
mkdir -p ~/.cache/rex-status-demo && cd ~/.cache/rex-status-demo
printf 'test:\n\t@for i in 1 2 3; do echo "[ $$((i*30))%%] step $$i"; sleep 1; done\n' > Makefile
make test          # tab: working, 30%, 60%, 90%, done
```

The tab shows the spinner while it runs and a done or error marker after. Nothing else changes: same output, same exit code. To watch the records, run `rex events -s SESSION --json` in another tab. It streams until Ctrl-C.

What Rex receives for a wrapped `make` (recorded from a real Rex server with a fake `make` that prints `[ 25%]` steps, see `tests/golden/success.txt`):

```
state    progress  app   msg
working  -         make  make ok
working  25        make  make ok
working  50        make  make ok
working  75        make  make ok
working  100       make  make ok
done     -         make  Finished in <T>
```

## Commands and flags

| What | Effect |
|---|---|
| `make pytest npm pnpm bun docker terraform nix git cargo` | Wrapped, but only long-running subcommands (`git push` yes, `git log` no, `docker build` yes, `docker ps` no, `npm run build` yes, `npm run dev` no) |
| `bin/ci-wait` | Newest workflow run of this branch, with completed-job progress on `ci/<workflow>` and individual job records in Rex |
| `bin/ci-wait run <run-id> -R OWNER/REPO` | Watch a specific workflow run with the same job reporting |
| `bin/ci-wait pr` | Checks of this branch's PR, reported as `ci/pr-<N>` |
| `BELLWETHER=0 make` | Run one command unwrapped (bellwether's own switch). `REX_STATUS=0` does the same |
| `make \| tee log`, `make 2>err.log` | Not wrapped. Wrapping only happens when stdin, stdout and stderr are all terminals |
| `REX_STATUS_COMMANDS="make pytest"` | Set before sourcing to change the allowlist. Names must match `[A-Za-z0-9._+-]+` |

Presets add progress or prompt detection for pytest, make (`[ NN%]`), npm/npx, pnpm, bun, terraform/tofu, docker and nix.

## Slow command completion in Zsh

In an interactive Zsh in Rex, set `REX_STATUS_SLOW_COMMANDS=1` before sourcing
the snippet. To enable it for future shells, put the setting immediately above
the `source` line in your `.zshrc`.

```zsh
REX_STATUS_SLOW_COMMANDS=1
source ~/.local/share/rex-status/shell/rex-status.zsh
sleep 6
unset REX_STATUS_SLOW_COMMANDS
sleep 6
```

The first `sleep` reports `done`. Unsetting the variable disables the hook
immediately, so the second `sleep` emits no completion report. The hook is off
by default and runs only in interactive Zsh.

An eligible unwrapped foreground command must take **more than five seconds**.
When the prompt returns, the hook sends one `done` or `error` update to the
fixed `shell/last` child record, leaving the root record untouched. Each
completion replaces the previous `shell/last` update. Commands that actually
run through a wrapper keep their usual reports. Bypassing the wrapper with
`BELLWETHER=0 make test` can make that command eligible for the hook.
`REX_STATUS=0` suppresses both paths. Background commands and pipelines are
outside the hook's scope.

## Watch a GitHub Actions run in Rex

In a Rex tab, run the following from the rex-status checkout. Replace the run
ID and repository with your own values.

```sh
bin/ci-wait run 4242 -R OWNER/REPO
```

From another tab, run `rex events -s SESSION --json` with the name of the Rex
session that contains the watch.

- The workflow record `ci/<workflow>` shows the completed/total job count and
  its percentage rounded down. Failed and cancelled jobs count once they reach
  `completed`.
- Job records use `ci/<workflow>/<job-id>`, where the numeric GitHub job ID
  stays stable across snapshot reordering. The message shows the job name and
  status or conclusion. A watch reports up to 48 jobs in numeric ID order and
  counts every job in the snapshot for the parent. Rex shares its record
  limit with other emitters and can evict records when the store is full.
- When job data is missing or unusable, the workflow starts with indeterminate
  progress or keeps the last usable snapshot if one was already reported. The job
  records belong to the active watch. They are cleared as the watch exits or is
  interrupted, and the workflow record reports the watch outcome.
- Python 3 enables job reporting. Workflow watching and aggregate status still
  work without it. The GitHub CLI provides the watch output and exit code.
  `bin/ci-wait pr` continues to report a single aggregate record, `ci/pr-<N>`.

## Configuration

| Variable | Where | Effect |
|---|---|---|
| `REX_STATUS_COMMANDS` | before sourcing or installing shims | Space-separated replacement allowlist. Default commands retain their subcommand rules |
| `REX_STATUS=0` | before sourcing | Define no functions |
| `REX_STATUS=0` or `BELLWETHER=0` | per command | Skip wrapping for that command |
| `~/.config/bellwether/presets.toml` | file | Progress and prompt patterns. Copy of `presets/presets.toml` |

The default Bash and shim allowlist lives in `shell/rex-status-policy.bash`.

## How it works

A wrapper such as `make() { _rex_status_run make "$@"; }` runs `command bellwether run --pty -- make ...` when all three standard streams are terminals, bellwether works, no opt-out is set and the subcommand is on the allowlist. Otherwise it runs the plain command. Exit codes and fatal signals pass through. Ctrl-C reports `idle`. A wrapped command started inside another `bellwether run` is reported on a child record (`build`, then `build/make`).

Design notes, prior art and the golden harness: [docs/DESIGN.md](docs/DESIGN.md). Structured parsers (cargo JSON, nextest, buildx rawjson, terraform `-json`) are designed in [docs/ROADMAP.md](docs/ROADMAP.md) and are not built.

## Omnigent conversation status

Run `bin/rex-omni status --server http://127.0.0.1:6767 <conversation-id>`
with Python 3 on Linux or macOS. Supply the local Omnigent server's port and a
full conversation ID. The command checks the server's OpenAPI document for the
snapshot flags, then reads cached or persisted session status and runner reachability
with a bounded GET. It makes direct loopback requests and rejects redirects.

Success prints one JSON object with `id`, `harness`, `status`, `runner_online`,
`updated_at`, `checked_at`, and `source`. `runner_online` is `true`, `false`, or
`null` (unknown). `updated_at` is the server's Unix timestamp in seconds or
`null`. `checked_at` is the local check time in UTC and `source` is `omnigent`.
Exit codes are 0 for success, 1 for a missing conversation, 2 for invalid
arguments, and 3 for an unavailable or incompatible server. Errors use stderr.

## Pigeon session status

`bin/rex-pigeon-status` inspects local Rex sessions and posts content-free HMAC-SHA256-signed status transitions (`rex.session.working`, `rex.session.idle`, `rex.session.limit_hit`, `rex.session.limit_reset`, `rex.session.exited`) and periodic heartbeats (`rex.session.heartbeat`) to a Pigeon webhook source. Session payloads are strictly schema-allowlisted to `host`, `session_id`, `harness`, `state`, and UTC timestamps (`observed_at`, `state_changed_at`, optional `previous_state`/`reset_at`), and never transmit screen text, session labels, titles, repo names, or PR metadata.

It also runs two opt-out detectors (persisting debounce and cache state in `pigeon-detectors-state.json` next to `pigeon-state.json`):

- **`rex.board.starved`**: compares open, unblocked GitHub issues across the active portfolio (`shale`, `talus`, `cirque`, `OpenScreen`, `abacus`, `PackRat---The-Ultimate-Travel-App`, `pigeon`, and active `rex-*` repos via `gh`, plus best-effort GitHub Project #5) against live Rex sessions/blocks (read-only across all blocks via `rex block ls`). Emits when an active repo has open unblocked issues with no working worker, or when panes stay idle past the threshold (`idle_threshold_s`, default `1800`s) while a backlog exists.
  - Payload: `kind`, `host`, `observed_at`, `starved_repos`, `open_issue_counts`, `idle_pane_count`, `idle_over_threshold_count`, `reason` (`unworked_backlog` | `idle_panes_with_backlog` | `both`).
  - Defaults: GitHub cache TTL `600`s (`--board-cache-ttl`), debounce `1800`s (`--board-debounce`, re-emits immediately if newly starved repos appear and resets when cleared).
- **`rex.plugins.unhealthy`**: discovers installed Lua plugins from `~/.config/rex/init.lua` and `rex-*` CLI plugins under `~/.local/bin`, boots a disposable isolated Rex server under `~/.cache/rex-status/plugin-health` to run `config check --json` and `actions`, verifies `rex-atuin`'s `atuin` binary, and runs `--help` on CLI plugins.
  - Payload: `kind`, `host`, `observed_at`, `failing_plugins` (`[{"plugin": ..., "error": ..., "check": "lua"|"cli"|"dependency"}]`).
  - Defaults: check throttle `600`s (`--plugins-check-interval`), reminder debounce `1800`s (`--plugins-reminder-interval`, re-emits immediately when the failing set changes, silent when healthy).

Configure both in `~/.config/rex-status/pigeon.json` under `"board_starved"` (`disabled`, `repos`, `discover_rex_repos`, `idle_threshold_s`, `debounce_s`, `cache_ttl_s`, `project_number`, `project_owner`, `gh_bin`) and `"plugins_health"` (`disabled`, `check_interval_s`, `reminder_interval_s`, `timeout_s`, `init_lua`, `bin_dir`, `cache_dir`, `cli_plugins`), or disable with `--disable-board-starved` / `REX_PIGEON_DISABLE_BOARD_STARVED=1` and `--disable-plugins-health` / `REX_PIGEON_DISABLE_PLUGINS_HEALTH=1`.

After merging changes to `bin/rex-pigeon-status`, bump the pinned commit SHA in `dotfiles/setup/rex-status-converge.sh` so the scheduled emitter picks up the new version.

## Tests

Only needed to work on rex-status. `mise install` fetches the full test toolchain (terraform, cmake, pnpm, fish, a static zsh, pytest, jq, bellwether), which is large. bun is not pinned: only `tests/capture-fixtures.sh` needs it, and the committed fixtures cover the normal test run.

```sh
cd ~/.local/share/rex-status
mise trust && mise install
mise run check                           # syntax and hygiene guards, no Rex needed
mise run test                            # everything
REX_STATUS_SKIP_GOLDEN=1 mise run test   # everything except the Rex golden harness
mise run test:rex-omni                   # loopback HTTP fixture tests
mise run test:golden                     # golden harness: starts a disposable Rex server
```

Run `bash tests/golden.sh` with Rex, Python 3.9+, Bellwether 0.1.2 and Zsh on PATH. It starts its own Rex server in a temporary directory with a private Unix socket, empty configuration and restore disabled. The harness records the fake tools’ status events, snapshots and exit codes for comparison with `tests/golden/*.txt`. It verifies the session list is empty at exit and stops the server. The happy path, failure and cancellation cases were verified on Rex preview.25 (API 24).

Release checks run the fake GitHub and loopback HTTP suites on pull requests and pushes to main. The live Rex golden check is a separate local gate.

## What was verified

| Claim | Evidence |
|---|---|
| pytest, make (CMake `[ NN%]`), terraform prompt, git push, pnpm, bun, npm/npx prompt | Real captured output of pytest 9.2.0, cmake 4.4.4 + make, terraform 1.17.2, git, pnpm 10.23.0, bun 1.4.4, npm 11 (`tests/fixtures/*.raw`), replayed through bellwether |
| docker `#N [M/K]`, nix `[N/M built]`, docker login, npm OTP, nix flake prompts | Hand-written fixtures (`*.synthetic.raw`). Docker was not available and nix is not installed. They prove only that the regexes match the documented formats |
| Wrapper behaviour | `tests/shell.sh`: real bellwether in a pty, bash, fish 4.9.3, zsh 5.8 (static build). Covers TTY gating on all three fds, a broken bellwether shim, alias, function and bad-name handling |
| Native macOS system zsh | [Clean install and PTY results](docs/history/macos-system-zsh.md) on macOS 15 arm64 with system zsh 5.9. Covers wrapped success, failure, Ctrl-C, and redirection of stdin, stdout and stderr |
| Rex receives the reports | `tests/golden.sh` against a local Linux Rex server. Uses fake make, pytest and terraform, so it proves the protocol path, not that real tool output is unchanged. The preset replays cover that |
| ci-wait against GitHub Actions | [Public run comparison](docs/history/ci-wait-public-run.md) records the GitHub snapshots, Rex status events, and wrapper exit code for one completed run |
| git push replay | Shape check only (working first, done last, percentages never go backwards, reaches 100), because which intermediate values survive bellwether's throttle varies |
| Replay timing | Replays invent a 0.3 s pause between output segments and sit near bellwether's 200 ms progress throttle. An overloaded machine can drop records and fail a run. Re-run before blaming a preset |

## Limitations and what is untested

- **macOS Rex desktop indicators remain unverified.** The Mac-hosted Rex endpoint rejected the runner's identity before the desktop cases could start. iOS client behavior remains untested. [Mac desktop run record](docs/history/macos-rex-desktop.md)
- **Native macOS shell coverage is limited to system zsh 5.9 on macOS 15 arm64.** See the [native verification record](docs/history/macos-system-zsh.md) for the install and `make` cases exercised.
- **nix presets are unchecked against real nix.** docker presets were never run against a real docker.
- **ci-wait job detail applies to workflow runs.** PR checks use a single aggregate record. Large runs show up to 48 job records, subject to Rex's shared record limit.
- **Nested emitters were tested with a stand-in.** Real `claude` and `codex` were not run. With `--pty`, a program that reports OSC 7501 itself is demoted correctly; without `--pty` bellwether overwrites it. Wrappers always use `--pty`. `claude` and `codex` are not in the allowlist because they report for themselves.
- **Scripts, Makefiles, editor tasks, and non-interactive shells need the shim directory on PATH.** The terminal and reporting requirements still apply.
- **A killed bellwether can leave a stale `working` record.** `kill -9`, an OOM kill or a crash sends no final report, so the spinner stays until something else reports on that id. SIGHUP and SIGTERM do send `idle`. Not recovered, not tested.
- **No job control under `--pty`.** Ctrl-Z does nothing in a wrapped command. Use `BELLWETHER=0` for tools you suspend.
- **Percent only where the tool prints a total.** terraform, npm and plain Makefiles show `working` with no percent. pnpm's number is `added/resolved` and `resolved` grows, so it is an estimate.
- **terraform's apply prompt and variable prompt look the same** (`Enter a value:`). Both show `blocked` with `kind=permission`.
- **docker in default TTY mode** redraws a UI the preset cannot read. Set `BUILDKIT_PROGRESS=plain` for step counts.
- **Presets are chosen by command name only** (bellwether's rule). `docker run` and `docker build` share one preset. The shell allowlist keeps `docker run` unwrapped.
- **Blocked markers lag by a moment.** Prompt detection waits for output to be stable for 150 ms.

## Related projects

- [rex-ledger](https://github.com/andrew-bierman/rex-ledger)
- [rex-composer](https://github.com/andrew-bierman/rex-composer)
- [rex-blocks](https://github.com/andrew-bierman/rex-blocks)
- [rex-worktree-ops](https://github.com/andrew-bierman/rex-worktree-ops)
- [rex-fleet](https://github.com/andrew-bierman/rex-fleet)
- [rex-markdown](https://github.com/andrew-bierman/rex-markdown)
- [bellwether](https://github.com/bscott/bellwether), which this builds on

## License

GPL-3.0-only. See [LICENSE](LICENSE).
