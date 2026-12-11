# Roadmap

## Next release

[v0.1.0](https://github.com/andrew-bierman/rex-status/releases/tag/v0.1.0) is the published baseline at `853b804`. The [main CI run for that revision](https://github.com/andrew-bierman/rex-status/actions/runs/47907291341) passed hygiene, fake GitHub, and Omnigent loopback checks. The [Linux Rex golden suite](../tests/golden.sh) covers protocol events, and the [public `ci-wait` comparison](history/ci-wait-public-run.md) covers a successful workflow.

The next GitHub release should support the documented clone-and-source install with Bellwether 0.1.2, Linux Bash, zsh and fish, macOS desktop Rex with system zsh, and GitHub Actions workflow status through `ci-wait`. iOS, stock macOS Bash, real Docker and Nix preset validation, and structured parsers remain outside this release's verification scope.

On December 10, 2026, GitHub had no open [issues](https://github.com/andrew-bierman/rex-status/issues) or [milestones](https://github.com/andrew-bierman/rex-status/milestones). In the rig, `rxs-s47` overlaps the shipped public-run comparison, `rxs-2nfq` tracks the deferred Cargo parser, and `rxs-08a` tracks a separate city supervisor test. The failed live run below covers an outcome missing from the public comparison.

### Native macOS shell

`rxs-macos-shells` tracks the [native system zsh verification](history/macos-system-zsh.md). The record covers the clean install, wrapped success and failure, Ctrl-C, and unwrapped redirection on macOS. The release gate requires a merged delivery PR with green Release checks.

### macOS Rex desktop

`rxs-macos-client` records the client and server builds and the required observations from the [Mac client checklist](MAC-CHECKLIST.md). Observe working and done on an unfocused tab, increasing progress, blocked and clear, cancellation to idle, and nested parent and child status. Record any optional settings or checks that were skipped.

### Failed live GitHub Actions run

`rxs-ci-wait-live-failure` uses an already-failed public run. Record the run ID and attempt, observe `working` followed by `error` for `ci/<workflow>`, and compare the nonzero exit code with `gh run watch --exit-status`. Run the existing fake GitHub tests for regression coverage. See the [failed public run evidence](history/ci-wait-public-run.md#failed-public-run).

### Clean install and release rehearsal

`rxs-release-install` follows the three checks above. On Linux and macOS, use a fresh home and the same candidate revision to verify the documented setup, installer output with and without existing presets, and a wrapped command outside the checkout. The release checklist should link the green candidate CI, isolated Linux Rex golden result, Mac observations, and live run evidence. Document how to publish the GitHub release and reinstall the previous tag.

## Structured parsers (deferred design)

The parser designs below are unimplemented. Verify the named external formats against current tool documentation before implementing them.

### Why

A preset reads human text with one regex, so it cannot know a total (terraform, cargo's unit
count, nextest's test count) and breaks when the text changes. The tools themselves have
machine-readable modes. A parser turns those into exact `progress` and, for failures, a precise
`msg`.

### Shape

One small program, `rex-status-parse <format>`, reading the tool's JSON lines on stdin and
writing the stream through unchanged on stdout, reporting as a side effect:

```
cargo build --message-format=json | rex-status-parse cargo | cargo-pretty-or-jq...
```

- **Library, not another encoder.** Written in Rust against the `bellwether` crate
  (`Report::builder`, `Terminator`, `tty::Tty` for the `/dev/tty` write, and `RecordStore` if it
  wants to read back what it sent). No hand-written escape sequences. `nlopes/osc7501-rs` is
  the alternative and `buildkite/osc7501` the Go one; bellwether is preferred so there is one
  implementation of the spec (Rex docs: build/program-status).
- **Ids.** `<app>` for the root of the job, `<app>/<unit>` for children where the format has
  units (a crate, a test binary, a resource), parent state unaffected (*Records and ids*).
  `bellwether run` already sets `BELLWETHER_PARENT_ID`, so the parser reads it and nests under
  the wrapper's record. Limits: 8 levels, 32 characters per segment, 256 records per terminal
  (*Limits*), so per-unit children must be capped and cleared (`state=clear:id=...`) as units
  finish.
- **Exit.** The parser never decides the final state. `bellwether run` keeps that job (exit
  status), and the parser only reports `working` plus progress and `blocked` where the format
  says so.
- **Integration.** The wrapper functions would add the flag the format needs
  (`cargo ... --message-format=json`) only when the user opted in and stdout is a TTY, because
  JSON output replaces the human output the user is reading.

### Per format

| Tool | Machine format (to verify) | Total comes from | Reports |
|---|---|---|---|
| cargo | `--message-format=json`: `compiler-artifact`, `build-finished` lines | `cargo metadata` or `--unit-graph` (unstable, needs `-Z unstable-options`) gives the unit count up front. Without a total: indeterminate. | `working` with `done/total` of artifacts; `error` message from the first `compiler-message` at level `error`. Human output is lost with plain JSON mode, so the parser must render it (`--message-format=json-diagnostic-rendered-ansi` keeps rendered text inside the JSON). |
| nextest | experimental `libtest-json` / `libtest-json-plus` message format (gated behind an environment variable, name to be confirmed in nextest's docs) | `suite` start event carries the test count | `done/total` tests, child record per failing test, `blocked` never. |
| buildx | `--progress=rawjson`: BuildKit status stream | vertex count grows while the graph is solved, like pnpm's `resolved`: an estimate. | `done/total` of vertices, current vertex name as `msg`. Replaces the `#N [M/K]` text preset and works in TTY mode where the plain text mode is off. |
| terraform / tofu | `-json` machine-readable UI: `planned_change`, `change_summary`, `apply_start`, `apply_complete`, `apply_errored` | `change_summary` after the plan gives add+change+remove: an exact total. | True percent for apply, a child record per resource, `blocked` with `kind=permission` is not needed because `-json` apply requires `-auto-approve` (to verify): the interactive prompt does not exist in that mode. |

### Acceptance

For each parser: a captured real run committed as a fixture (same rules as `tests/fixtures/`:
real captures are `*.raw`, anything hand-written is `*.synthetic.*` and labelled), a golden file
for the reports, and a Rex golden scenario like `tests/scenarios/success.sh`.

## Other candidates, in rough priority order

1. **Job-count progress in `ci-wait`**: poll `gh run view --json jobs` for completed/total
   jobs and report `working` with `progress`, and one child record per job
   (`ci/<workflow>/<job>`).
2. **Opt-in "any slow command" hook** (the fish `done` / zsh-auto-notify pattern): `preexec`
   starts a timer, `precmd` reports `done` or `error` for commands slower than N seconds that are
   not wrapped. It must write a child id (for example `shell/<cmd>`), never the root record, for
   the overwrite reason in `docs/DESIGN.md`. Needs shell code written from scratch, since
   zsh-auto-notify is GPL-3.0.
3. **zsh on macOS.** `tests/shell.sh` runs the zsh snippet under zsh 5.8 (static build from
   `romkatv/zsh-bin`, installed by mise). Run the same table on the Mac's zsh 5.9.
4. **Wrapper without functions**: a `PATH` shim directory of tiny scripts for the allowlist,
   so editors, `make` recipes and agents' non-interactive shells are covered too. Trade-off:
   recursion guards and surprise when the shim shadows a version manager's shim.
5. **A bellwether preset-selection feature**: bellwether picks by command name only, so
   `docker compose build` and `docker run` share a preset. Upstream support for subcommand
   matching would let `presets.toml` express what `_rex_status_wants` does in shell.
6. **Mac checks automated**: the manual checklist in the README needs a way to read what the
   Rex Mac client shows. Nothing in the Rex CLI exposes tab rendering, so for now it stays
   manual.
