# Agent notes

- Check the published tag, the default-branch CI run, and merged PRs before using open beads to plan a release. An open bead can outlive the work it tracks. For example, `rxs-s47` still tracked the public `ci-wait` comparison after [PR #4](https://github.com/andrew-bierman/rex-status/pull/4) shipped in v0.1.0.
- Record the Rex server build and scope when reporting release evidence. The isolated golden harness verifies OSC 7501 records and exit codes. Visual tab, picker, and notification behavior requires a client observation recorded in [the Mac checklist](docs/MAC-CHECKLIST.md).
- Before queueing a release slice, check the stable bead IDs listed in [the roadmap](docs/ROADMAP.md). Reuse matching beads across watchdog retries. Keep implementation and tag publication evidence in the release work so its acceptance criteria can be verified.
