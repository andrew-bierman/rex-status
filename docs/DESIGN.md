# Design

rex-status is configuration, shell glue and tests on top of
[bellwether](https://github.com/bscott/bellwether) (Apache-2.0). It adds no wrapper, no PTY
runner and no OSC 7501 encoder of its own.

Protocol citations below use the Rex docs page *Program Status Protocol (OSC 7501)*, rev 0.4:
<https://www.superlogical.com/rex/docs/build/program-status>. Section names are that page's headings.

## What each piece is

| Piece | What it is | Built on |
|---|---|---|
| `presets/presets.toml` | Progress and prompt patterns for pytest, make, npm/npx, pnpm, bun, docker, terraform/tofu, nix. git push uses bellwether's built-in `git` preset. | bellwether's preset loader (`run --pty`) |
| `shell/rex-status.{bash,zsh,fish}` | Wrapper functions for an allowlist of commands. | `bellwether run --pty` |
| `shell/install.sh` | Prints the line to add to an rc file. | nothing |
| `bin/ci-wait` | Reports `ci/<workflow>` while `gh` waits for CI. | `bellwether emit`, `gh run watch`, `gh pr checks --watch` |
| `tests/` | Preset replay, shell behaviour, ci-wait with a fake `gh`, and the Rex golden harness. | `rex events`, `rex block call program_status` |

## The wrapper functions

### Behaviour

A wrapper `make() { _rex_status_run make "$@"; }` does one of two things.

1. **Wrap**: `command bellwether run --pty -- make ...`, when all of these hold: stdout is a
   terminal, `bellwether` is on `PATH`, neither `BELLWETHER=0` nor `REX_STATUS=0` is set, and
   the subcommand is on the allowlist.
2. **Pass through**: `command make ...`. Nothing else changes.

Why each condition:

- **stdout is a TTY.** `--pty` gives the command a pseudo-terminal, so a program that checks
  `isatty` would otherwise change its output (colour, progress bars) when it is piped. Wrapping
  only when stdout is already a terminal keeps `make | tee log`, `$(pytest)` and CI behaviour
  identical to today. Tested in `tests/shell.sh` ("stdout piped", "stdout redirected").
- **Allowlist by subcommand.** Wrapping all of `git` or `docker` would put `git log | less` and
  `docker run -it` in a pty and report them as long jobs. The table in `_rex_status_wants`
  wraps only the long-running verbs (`git push|pull|fetch|clone`, `docker build|pull|push` and
  `buildx build`, `npm|pnpm|bun install|ci|add|test|build` and `run build|test|lint|...`,
  `terraform apply|plan|init|destroy`, `nix build|flake`, `cargo build|test|...`). Options that
  take a value (`git -C dir`, `docker -H host`) are skipped when looking for the subcommand.
  A command added through `REX_STATUS_COMMANDS` is wrapped on every call.
- **`BELLWETHER=0`.** This is bellwether's own switch (it mutes all reports), so the opt-out
  works whether or not the function is loaded. The function also skips `--pty`, so the command
  runs exactly as if unwrapped. `REX_STATUS=0` does the same, and when set before sourcing it
  defines no functions at all.
- **Exit codes and signals.** The function adds nothing. bellwether exits with the command's
  status and, if the command died from a signal, resets it and re-raises it on itself
  (bellwether `NOTES.md`, "run"). The shell therefore sees the same status as without the
  wrapper: `tests/shell.sh` checks SIGTERM (143), `make fail` (2) and `npm install` (7) wrapped
  and unwrapped, and the golden `cancel` scenario sees rc=130 after a real Ctrl-C.
- **Nesting.** bellwether exports `BELLWETHER_PARENT_ID` to the command, and a nested
  `bellwether run` reports on `parent/<app>` (bellwether `NOTES.md`, "Nested runs"). The wrapper
  relies on that and adds no logic. Records are hierarchical by `/`, and a child has its own
  state while the parent carries on (Rex docs: *Records and ids*; the `build`/`build/test`
  example in *Examples > Several records*). Golden scenarios `nested` and `nested-pty` show
  `build` and `build/make` side by side.

### Limits that come from the design

- A function only exists in the shell that sourced it. `make` called from a script, a Makefile,
  `xargs`, an editor task or an agent's non-interactive shell is not wrapped. This is the price
  of not shimming `PATH`.
- An existing function of the same name is kept and skipped with a warning (bash, zsh, fish), so
  the snippet must be sourced before lazy-loaders. An alias does not break sourcing (bash uses
  the `function NAME` form; zsh assigns through `$functions`). Names are validated before
  `eval`.
- Wrapping requires fds 0, 1 and 2 to be terminals (bellwether `--pty` replaces all three) and a
  working bellwether (`--version` probe; a mise shim with no active version exits 1).
- `kill -9` of bellwether leaves a stale `working` record: no final report is emitted.
- Under `--pty` there is no job control (Ctrl-Z does nothing) and the command's stdout is a
  pty (bellwether `NOTES.md`, "Known limitations").

### Hook patterns (done, zsh-auto-notify)

The fish `done` plugin and `zsh-auto-notify` use shell hooks to notify after a
threshold. The opt-in interactive Zsh integration uses `preexec` to time
eligible foreground commands and `precmd` to report their exit status when the
prompt returns, if elapsed time exceeds five seconds. When a wrapper runs,
it marks the command so the hook defers to the wrapper's normal reporting.

Rex replaces a record on each update (*Records and ids*). The fixed
`shell/last` child ID preserves the root record used by wrappers and other
emitters while keeping a single record for the latest slow-command completion.

## Presets

bellwether reads one user file, `~/.config/bellwether/presets.toml`, layered over its built-ins,
and chooses a preset by command basename. A preset has `commands`, `always`, an optional
`progress` regex (first capture group is a percent, or named groups `done` and `total` for a
count) and `blocked` prompt patterns (bellwether `NOTES.md`, "Watch mode"). The consequences
that shaped the file:

- One regex per preset, so pnpm, bun, docker and nix each have their own preset, and
  `pytest-count` (opt-in, `--preset pytest-count`) exists because percent and `N/M` cannot share
  a regex.
- Prompt patterns see only the unfinished last line. terraform's apply approval and its
  variable prompt both end in `Enter a value:`, so both become `blocked` with `kind=permission`
  (*Keys*: `permission` is "approval to do something"). The message says what to type.
- Progress needs a total in the output. terraform's text output has none, so terraform has
  prompts only. npm prints a spinner only. A plain Makefile prints nothing. In those cases the
  record stays `working` with no `progress`, which the spec defines as indeterminate (*Keys*:
  "Absent means indeterminate").
- `git push`: bellwether's built-in `git` preset already reads `Writing objects: NN%` and the
  HTTPS prompts. Overriding it would replace it (same-named user presets win), so rex-status
  ships none and `tests/presets.sh` proves the built-in against a real capture.

### How the presets were checked

Every preset is replayed by `tests/presets.sh` through `bellwether run --pty --stdout`, under
the command name that selects it, and the reports are compared with
`tests/golden/presets/`. Fixtures under `tests/fixtures/`:

- Real captures (`*.raw`), made by `tests/capture-fixtures.sh` with `script(1)` from the real
  tool run in a pseudo-terminal: pytest 9.2.0 (`-v`, count style, `--pdb` prompt), cmake 4.4.4's
  Makefile output via `make`, terraform 1.17.2 (apply with the approval prompt), git push
  `--progress`, npm 11 (install, and the npx install prompt), pnpm 10.23.0, bun 1.4.4.
- Hand-written (`*.synthetic.raw`): docker (the daemon socket is not accessible on the
  development machine), nix (not installed) and three prompts that need credentials (`npm`
  OTP, `docker login`, nix `accept-flake-config`). These follow the tools' documented formats and
  are **not** evidence that the real tools print exactly that.

Replay keeps the captured bytes and invents only the timing: a pause after each CR/LF-delimited
segment, above bellwether's 200 ms limit for progress-only updates.

## ci-wait

`ci-wait run|pr` wraps `gh run watch --exit-status` and `gh pr checks --watch`, and reports with
`bellwether emit` on id `ci/<workflow>` (workflow name, slugged into the protocol's segment
grammar `[A-Za-z0-9_.+-]{1,32}`, *Records and ids*) or `ci/pr-<N>`. States: `working` while
watching, then `done` or `error` from the run's conclusion, and `idle` on Ctrl-C or SIGTERM
(*States*: "When the user interrupts or cancels a program, report idle"). It does not use `bellwether run`, because the
interesting result (the run's conclusion) is read from `gh run view` after the watch ends, and
its exit status is the watch's.

For a few seconds after `git push`, the newest run of the branch is still the previous commit's.
`gh run watch` returns at once for a finished run, so `git push && ci-wait` would report `done` for a
commit CI has not started on. When HEAD equals `@{upstream}` and that is a remote-tracking branch,
`ci-wait` therefore polls `gh run list --commit` every 2 s, for at most `REX_STATUS_CI_WAIT_GRACE`
seconds, before it looks up the branch's newest run. The poll only delays that lookup; it does not
choose the run. HEAD equal to its upstream does not prove the remote branch has not moved on, and
in a checkout that has not fetched a merge the run of HEAD is an old, finished one. In PR mode it
polls `gh pr view` until the PR's head is that commit and has a check, because
`gh pr checks --watch` would show the old commit's checks or fail with "no checks reported". Run
mode reports nothing to the tab during this wait: the record id needs the workflow name, and a
`working` report on a placeholder id would never be cleared. If a poll fails, `ci-wait` stops
polling and lets the normal lookup report the error.

## The golden harness

For each scenario in `tests/scenarios/` the harness:

1. creates a session labelled `rex-status-golden` with `--keep-open`, running an interactive
   bash that has the wrapper loaded and a PATH that starts with `tests/fake-bin` (fake `make`,
   `pytest`, `terraform`, `emitter`, `npm`);
2. starts `rex events -s SESSION --json` (the global `rex events` does not carry block events);
3. types the scenario's command into the shell with `rex block send`, and drives it
   (`send-key ctrl+c`, answering a prompt) when the scenario says so;
4. waits for the scenario's final report, reads `rex block call program_status` (Rex docs,
   block method `program_status`), and asks the shell for the command's exit status;
5. kills the session, normalizes the events to `id, state, progress, kind, app, msg` (durations
   become `<T>`), and diffs against `tests/golden/NAME.txt`.

Only `program_status_changed` / `program_status_removed` block events are read (Rex docs
*Reference > Events*: `terminal.program_status_changed` carries `id`, `record`, `reason`).

Why fake tools: the point is to test the wrapper, bellwether and Rex, with deterministic
pacing. The real tools are covered by the preset replay. The cost is that a regression in a
real tool's output format is not caught here.

Safety: it only kills session ids it created (trap on exit); `--cleanup` kills leftovers
labelled exactly `rex-status-golden`. It never focuses, moves or opens anything, never touches
`~/.config/rex/init.lua` or the user's `~/.config/bellwether`, and keeps scratch in
`~/.cache/rex-status`.

## Observed: nested emitters (a wrapped `claude` or `codex`)

Question: when a wrapped program sends OSC 7501 itself, is it demoted to a child record under
bellwether, or does it clobber the parent?

Test: `tests/scenarios/emitter-pty.sh` and `emitter-nopty.sh`, with `tests/fake-bin/emitter`
standing in for the program (root-record reports: working, blocked/permission, working, idle).
A **stand-in, not the real Claude Code or Codex**, which were not run here (they need an
account and network). Observed in a real Rex session:

- `bellwether run --pty --app outer -- emitter`: bellwether reports `working` on the root, the
  emitter's first report replaces it, and bellwether then moves to the child record `bellwether`
  (once, as `NOTES.md` says) and writes its final `done` there. The emitter keeps the root
  record, and its states (`blocked`, `idle`) are intact at the end. So the child record is the
  wrapper's, and the program is not clobbered after that first report. For one report the root
  shows the program's state instead of the wrapper's. Fine, since the program reports the more
  specific state.
- Without `--pty` (`bellwether run --app outer -- emitter`): there is no demotion, because
  bellwether does not read the output. The emitter's reports and bellwether's overwrite the same
  root record, and bellwether's final `done` replaces the emitter's `idle`: the parent is
  clobbered.

Consequence: wrappers always use `--pty`, which is the demoting mode, and `claude` and `codex`
are deliberately **not** in the allowlist (they report for themselves).

## Prior art and libraries

| Project | Licence | Adopted | Rejected |
|---|---|---|---|
| **bscott/bellwether** (Rust library + CLI, rev 0.4 aware, 0.1.2 used) | Apache-2.0 | **The foundation.** Binary only: `run --pty`, `emit`, `decode`, presets, nested ids, exit-code and signal handling. Installed by mise (`github:bscott/bellwether`). | The library crate is not needed: nothing here is Rust. It is the intended dependency if the structured parsers in `docs/ROADMAP.md` are built. |
| **buildkite/osc7501** (Go library: emit, parse, scan, strip) | Apache-2.0 | Considered as the Go option for structured parsers. | Not used: it duplicates bellwether's encoder and scanner, and would add a second implementation to keep in agreement with the spec. |
| **nlopes/osc7501-rs** (Rust parsing and reporting) | MIT | Considered as a Rust alternative. | Not used for the same reason, and bellwether is the one the research found documenting nested-run and PTY behaviour that this project depends on. |
| **MichaelAquilina/zsh-auto-notify** | GPL-3.0 | Hook *pattern* only (preexec/precmd timing) is noted for the roadmap. | No code copied. |
| **franciscolourenco/done** (fish) | MIT | Same: pattern only, for the roadmap. | No code copied; permissive, but there is nothing to take that a wrapper function does not already do. |
| **benjuntilla/areweosc7501yet** (support tracker) | MIT | Used as the reference for which terminals and programs read OSC 7501 (Rex and the Herdr Mac app read it; others ignore it, so reporting is safe: Rex docs *Feature detection*, bellwether README). | Not a dependency; data only. |
| **watchexec, noti, undistract-me, zsh-notify** | various | Not adopted. | They notify when a command ends. OSC 7501 keeps a *current* state (Rex docs *Relationship to other sequences*: "A notification is a one-time event"), which is what the Rex tab shows. |

Licences are from the GitHub API on 2026-11-24 (`gh api repos/OWNER/REPO --jq .license.spdx_id`).
rex-status itself is GPL-3.0-only.
