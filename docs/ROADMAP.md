# Roadmap

v1 is what the README describes: presets, shell wrappers, `ci-wait`, tests. Nothing below is
built. The structured parsers are **design only**, and every external format named here must be
re-checked against the tool's current docs before any code is written (they are from memory of
those tools' documentation and were not run here).

## Structured parsers (v1 stretch, design only)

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
3. **A tested zsh snippet.** `shell/rex-status.zsh` is written but untested: zsh is not
   installed on the development machine and mise has no zsh. Add a CI job or a one-off machine
   that has it, and run the same table as `tests/shell.sh`.
4. **Wrapper without functions**: a `PATH` shim directory of tiny scripts for the allowlist,
   so editors, `make` recipes and agents' non-interactive shells are covered too. Trade-off:
   recursion guards and surprise when the shim shadows a version manager's shim.
5. **A bellwether preset-selection feature**: bellwether picks by command name only, so
   `docker compose build` and `docker run` share a preset. Upstream support for subcommand
   matching would let `presets.toml` express what `_rex_status_wants` does in shell.
6. **Mac checks automated**: the manual checklist in the README needs a way to read what the
   Rex Mac client shows. Nothing in the Rex CLI exposes tab rendering, so for now it stays
   manual.
