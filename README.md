# rex-status

Make long-running dev tools show up in your Rex tab: a spinner and percent while they run, a
blocked marker when they wait for you, done or error when they finish. It is a thin layer on top
of [bellwether](https://github.com/bscott/bellwether), which does the real work (PTY runner,
OSC 7501 encoder, exit codes, signals, nested records). The protocol is OSC 7501, the Program
Status Protocol: <https://www.superlogical.com/rex/docs/build/program-status>.

## What it adds on top of bellwether

| | bellwether alone | with rex-status |
|---|---|---|
| Wrapping a command | you type `bellwether run --pty -- make` | `make`, `pytest`, `npm install`, `terraform apply` ... are wrapped for you, only when stdin, stdout and stderr are all terminals and bellwether actually runs |
| Progress and prompts | built-ins for restic, git, apt, dnf, rsync, cargo, sudo, ssh | adds pytest, make (`[ NN%]`), npm/npx, pnpm, bun, terraform/tofu, plus docker (`#N [M/K]`) and nix, which are **synthetic-fixture-only** (never run against the real tools) |
| CI | nothing | `bin/ci-wait` reports `ci/<workflow>` while `gh` watches a run or a PR's checks |
| Evidence | its own tests | real captures for pytest, make, terraform, git, pnpm, bun and npm; docker and nix only against hand-written fixtures. A golden-file harness (with fake make, pytest and terraform) against a real Rex server |

No wrapper, PTY code or escape-sequence encoder is reimplemented here. Rejected and adopted
prior art is listed in [docs/DESIGN.md](docs/DESIGN.md#prior-art-and-libraries).

## Install

Tools come from [mise](https://mise.jdx.dev). From this directory:

```sh
mise install                      # bellwether 0.1.2 plus the tools the tests use
shell/install.sh                  # PRINTS what to add; it never edits any file
```

`install.sh` prints a `source ".../shell/rex-status.bash"` line for your rc file (bash, zsh or
fish, picked from `$SHELL`) and the `cp` command for the presets. Copy them yourself. For a
machine that has no mise: `brew install bscott/tap/bellwether` or `cargo install bellwether-cli`.

Presets are optional: without them the wrappers still report `working`, `done` and `error`
(bellwether's built-ins add git, cargo, sudo and ssh prompts). bellwether reads exactly one
user file, `~/.config/bellwether/presets.toml`; if you already have one, merge by hand (names
must not collide).

## Usage

After sourcing the snippet, use the tools as before:

```sh
make test              # tab: working, [ 37%] ... done
pytest -v              # percent from "[ 42%]"
terraform apply        # blocked (permission) at "Enter a value:", working after you answer
npm install            # working, then done or error
make | tee build.log   # stdout is a pipe: NOT wrapped, exactly as before
make 2>err.log         # stderr (or stdin) redirected: NOT wrapped either
BELLWETHER=0 make      # opt out for one command (or REX_STATUS=0)
bin/ci-wait            # newest workflow run of this branch: ci/<workflow>
bin/ci-wait pr         # checks of this branch's PR: ci/pr-<N>
```

- **Allowlist**: `pytest py.test make npm pnpm bun docker terraform nix git cargo`, and only
  their long-running subcommands (`git push` yes, `git log` no; `docker build` yes, `docker ps`
  no; `npm run build` yes, `npm run dev` no). Change it with `REX_STATUS_COMMANDS="make pytest"`
  before sourcing. The full table is `_rex_status_wants` in `shell/rex-status.bash`.
- **When it wraps**: only if fds 0, 1 and 2 are all terminals. `bellwether run --pty` gives the
  child a fresh pty for stdin, stdout and stderr, so wrapping `make 2>err.log` or
  `tool </dev/null` would change what the tool sees. bellwether is also probed
  (`bellwether --version`) on each wrapped call; if it fails, for example a mise shim for a tool
  with no active version in this directory, the plain command runs.
- **Existing functions and aliases**: a wrapped name that already has a function (a lazy-loader
  such as `npm()`) is skipped with a warning in interactive shells, so source the snippet
  **before** such loaders. An alias for a wrapped name does not break sourcing. Names in
  `REX_STATUS_COMMANDS` must match `[A-Za-z0-9._+-]+`; others are ignored.
- **Exit codes and signals** are the command's: bellwether exits with its status and re-raises a
  fatal signal. Ctrl-C reports `idle` (the spec's "user cancelled").
- **Nesting**: a wrapped command started inside another `bellwether run` is reported on a child
  record (`build` then `build/make`).
- Do not wrap `claude` or `codex`; they report for themselves. If something wraps them anyway,
  see "Nested emitters" below.

## Tests

```sh
mise run test              # everything
mise run test:presets      # replay captured tool output through every preset
mise run test:shell        # wrappers: TTY gating, opt-out, exit codes, signals, allowlist (bash, fish)
mise run test:ci-wait      # ci-wait against a fake gh on PATH
mise run test:golden       # Rex golden-file harness (needs a Rex server)
mise run test:golden:update   # rewrite golden files; review the diff
REX_STATUS_SKIP_GOLDEN=1 mise run test   # without Rex
```

The golden harness creates throwaway sessions labelled `spike-rex-status` (`--keep-open`), types
a wrapped command into each, records `rex events -s SESSION --json` and
`rex block call ... program_status`, and diffs the ordered `(id, state, progress, kind, app,
msg)` list against `tests/golden/*.txt`. It kills what it created, is safe to re-run, and never
touches your live sessions, `~/.config/rex/init.lua`, your rc files or `/tmp`. Scenarios:
success, failure, cancel (real Ctrl-C), blocked (terraform prompt, answered), nested (outer
`--id build` with a wrapped inner command, with and without `--pty`), and two nested-emitter
scenarios. Leftovers after a crash: `tests/golden.sh --cleanup`.

### Nested emitters, observed

A program that reports OSC 7501 itself, stand-in `tests/fake-bin/emitter` (not the real Claude
Code or Codex), under bellwether:

- `bellwether run --pty`: it **is demoted**. After the program's first report replaces the root
  record, bellwether moves to the child record `bellwether` and finishes there. The program's
  own final state survives on the root.
- `bellwether run` without `--pty`: it is **not**. Both write the root record and bellwether's
  `done` overwrites the program's last state.

The wrappers always use `--pty`. Details in [docs/DESIGN.md](docs/DESIGN.md#observed-nested-emitters-a-wrapped-claude-or-codex).

## What was verified, and against what

| Claim | Evidence |
|---|---|
| pytest, make (CMake `[ NN%]`), terraform prompt, git push, pnpm, bun, npm/npx prompt | **Real captured output** of pytest 9.2.0, cmake 4.4.4 + make, terraform 1.17.2, git, pnpm 10.23.0, bun 1.4.4, npm 11 (`tests/fixtures/*.raw`, regenerated by `tests/capture-fixtures.sh`), replayed through bellwether |
| docker `#N [M/K]`, nix `[N/M built]`, docker login, npm OTP, nix flake-config prompts | **Hand-written** fixtures (`*.synthetic.raw`): the docker daemon is not accessible here and nix is not installed. They follow documented formats and prove only that the regexes match those formats |
| Wrapper behaviour | `tests/shell.sh`, real bellwether in a pty, bash, fish 4.9.3 and zsh 5.8 (static build from `romkatv/zsh-bin` via mise). Covers TTY gating on all three fds, a broken bellwether shim, alias/function/bad-name handling. zsh on macOS (zsh 5.9, the real client) is not run |
| Rex receives the reports | `tests/golden.sh` against the local Linux Rex server: records and states as `rex events -s` and `program_status` return them. The harness uses **fake** make, pytest and terraform (`tests/fake-bin`), so it proves the protocol path, not that the real tools' output format is unchanged; the preset replays cover that |
| git push replay | **Shape check only** (working first, done last, percentages never go backwards, at least 5 values, reaches 100); not a golden file, because which intermediate percentages survive bellwether's throttle varies |
| nix presets | Two regexes (`[N/M built]` and one more format), **neither checked against real nix**; synthetic fixtures only |
| Replay timing | Golden replays invent the pause between output segments (0.3 s, retried once on a mismatch) and sit near bellwether's 200 ms progress throttle and 150 ms prompt-stability window. An overloaded machine can still drop records and fail a run; re-run before suspecting a preset |
| ci-wait | Fake `gh` only. Never run against GitHub |
| Nested emitters | Stand-in emitter only. Real `claude` / `codex` not run |

## Honest limits

- **Only shells that sourced the snippet are covered.** `make` inside a script, a Makefile, an
  editor task or an agent's non-interactive shell is not wrapped.
- **A killed bellwether can leave a stale `working` record.** `kill -9` (or an OOM kill or crash)
  of the bellwether process emits no final report, so the tab spinner stays on until something
  else reports on that id (the next wrapped command does). SIGHUP and SIGTERM do send `idle`
  and pass the status through. Not recovered by the wrapper; not covered by a test.
- **No job control under `--pty`**: Ctrl-Z does nothing in a wrapped command. Opt out with
  `BELLWETHER=0` for tools you suspend.
- **Percent only where the tool prints a total.** terraform, npm and plain Makefiles have none:
  the tab shows `working` without a percentage. pnpm's number is `added/resolved` and `resolved`
  grows while it runs, so it is an estimate. Structured parsers (cargo JSON, nextest, buildx
  rawjson, terraform `-json`) are designed in [docs/ROADMAP.md](docs/ROADMAP.md), not built.
- **terraform's apply prompt and its variable prompt look identical** (`Enter a value:`), so
  both show `blocked` with `kind=permission`.
- **docker in its default TTY mode** redraws a UI the preset cannot read; set
  `BUILDKIT_PROGRESS=plain` to get step counts.
- **Presets are chosen by command name only** (bellwether's rule), so `docker run` and
  `docker build` share one preset; the shell allowlist is what keeps `docker run` unwrapped.
- Prompt detection waits for output to pause and be stable for 150 ms (bellwether), so a
  `blocked` marker can lag a prompt by a fraction of a second.
- `ci-wait` has no per-job progress yet and uses `gh`'s own watch output unchanged.
- No LICENSE file: the author has not chosen one.

## Manual checklist for the Mac client (UNTESTED)

Everything below needs the Rex Mac (or iOS) app and was **not** verified; the Linux server only
shows that the protocol records are right, not how a client draws them. In a Rex tab on the Mac,
with the wrappers sourced and presets installed:

- [ ] `make ok`-style job (any CMake project): the tab header, when the tab is **unfocused**,
      shows an in-progress spinner; it changes to a done marker when finished.
- [ ] A progress **pie / percent** appears for a preset with `progress` (pytest `-v`, CMake make)
      and the value moves forward.
- [ ] `terraform apply` (or any program ending in `Enter a value:`): a **blocked** symbol shows,
      and clears after you answer.
- [ ] Ctrl-C in a wrapped command: the tab returns to rest (idle), no stuck spinner.
- [ ] Session picker shows the completed/blocked indicator for a session whose job finished or
      is waiting.
- [ ] **Dock badge**, **sound** or notification, if enabled in your Rex settings, fire on done
      and on blocked, and are not repeated on every progress update.
- [ ] Nested: `bellwether run --id build -- bash -c '. shell/rex-status.bash; make ok'` shows
      one parent and one child without the parent flipping to the child's state.
- [ ] `bellwether run --pty -- claude` (needs an account): Claude Code's own status stays on the
      root and bellwether's appears on the child record `bellwether`.
- [ ] `bellwether probe` in a Rex tab reports supported; in a plain terminal it reports
      unsupported and typing still works afterwards.
- [ ] zsh on macOS: source `shell/rex-status.zsh` and repeat the `make` check (the snippet is
      tested only with zsh 5.8 on Linux).
- [ ] `bin/ci-wait` against a real repository: working, then done or error, with the id
      `ci/<workflow>`.

## License

GPL-3.0-only (SPDX: `GPL-3.0-only`). See [LICENSE](LICENSE).
