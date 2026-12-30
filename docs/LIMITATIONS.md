# Verification, limitations, and untested areas

## What was verified

| Claim | Evidence |
| --- | --- |
| pytest, make (CMake `[ NN%]`), terraform prompt, git push, pnpm, bun, npm/npx prompt | Real captured output of pytest 9.2.0, cmake 4.4.4 + make, terraform 1.17.2, git, pnpm 10.23.0, bun 1.4.4, npm 11 (`tests/fixtures/*.raw`), replayed through bellwether |
| docker `#N [M/K]`, nix `[N/M built]`, docker login, npm OTP, nix flake prompts | Hand-written fixtures (`*.synthetic.raw`). Docker was not available and nix is not installed. They prove only that the regexes match the documented formats |
| Wrapper behaviour | `tests/shell.sh`: real bellwether in a pty, bash, fish 4.9.3, zsh 5.8 (static build). Covers TTY gating on all three fds, a broken bellwether shim, alias, function and bad-name handling |
| Native macOS system zsh | [Clean install and PTY results](history/macos-system-zsh.md) on macOS 15 arm64 with system zsh 5.9. Covers wrapped success, failure, Ctrl-C, and redirection of stdin, stdout and stderr |
| Rex receives the reports | `tests/golden.sh` against a local Linux Rex server. Uses fake make, pytest and terraform, so it proves the protocol path, not that real tool output is unchanged. The preset replays cover that |
| ci-wait against GitHub Actions | [Public run comparison](history/ci-wait-public-run.md) records the GitHub snapshots, Rex status events, and wrapper exit code for one completed run |
| git push replay | Shape check only (working first, done last, percentages never go backwards, reaches 100), because which intermediate values survive bellwether's throttle varies |
| Replay timing | Replays invent a 0.3 s pause between output segments and sit near bellwether's 200 ms progress throttle. An overloaded machine can drop records and fail a run. Re-run before blaming a preset |

## Limitations and what is untested

- **macOS Rex desktop indicators remain unverified.** The Mac-hosted Rex endpoint rejected the runner's identity before the desktop cases could start. iOS client behavior remains untested. [Mac desktop run record](history/macos-rex-desktop.md)
- **Native macOS shell coverage is limited to system zsh 5.9 on macOS 15 arm64.** See [macos-system-zsh.md](history/macos-system-zsh.md) for the install and `make` cases exercised.
- **nix presets are unchecked against real nix.** docker presets were never run against a real docker.
- **ci-wait job detail applies to workflow runs.** PR checks use a single aggregate record. Large runs show up to 48 job records, subject to Rex's shared record limit. To save GitHub API requests, jobs are polled every 3 seconds for the first minute, every 10 seconds until five minutes, then every 20 seconds, so job records and the completed count can lag by that much. The final result does not wait for a job poll. Set `REX_STATUS_CI_POLL_SECONDS` to a number from 1 to 300 for a fixed interval; other values are ignored.
- **Nested emitters were tested with a stand-in.** Real `claude` and `codex` were not run. With `--pty`, a program that reports OSC 7501 itself is demoted correctly; without `--pty` bellwether overwrites it. Wrappers always use `--pty`. `claude` and `codex` are not in the allowlist because they report for themselves.
- **Scripts, Makefiles, editor tasks, and non-interactive shells need the shim directory on PATH.** The terminal and reporting requirements still apply.
- **A killed bellwether can leave a stale `working` record.** `kill -9`, an OOM kill or a crash sends no final report, so the spinner stays until something else reports on that id. SIGHUP and SIGTERM do send `idle`. Not recovered, not tested.
- **No job control under `--pty`.** Ctrl-Z does nothing in a wrapped command. Use `BELLWETHER=0` for tools you suspend.
- **Percent only where the tool prints a total.** terraform, npm and plain Makefiles show `working` with no percent. pnpm's number is `added/resolved` and `resolved` grows, so it is an estimate.
- **terraform's apply prompt and variable prompt look the same** (`Enter a value:`). Both show `blocked` with `kind=permission`.
- **docker in default TTY mode** redraws a UI the preset cannot read. Set `BUILDKIT_PROGRESS=plain` for step counts.
- **Presets are chosen by command name only** (bellwether's rule). `docker run` and `docker build` share one preset. The shell allowlist keeps `docker run` unwrapped.
- **Blocked markers lag by a moment.** Prompt detection waits for output to be stable for 150 ms.
