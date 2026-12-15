---
title: Verify polling progress in Rex with a latched watch
date: 2026-12-14
category: design-patterns
module: tests
problem_type: design_pattern
component: testing_framework
severity: low
applies_when:
  - A polling reporter emits records during a command and clears them on exit
tags: [rex, golden-files, polling, protocol, teardown]
---

# Verify polling progress in Rex with a latched watch

## Context

A short-lived watch can finish before a poll, leaving a final-state test
green even if Rex never received the intermediate progress or job records.

## Guidance

1. Start a disposable Rex server with a private Unix socket on SSD scratch,
   fresh home and XDG directories, and restore and Tailscale disabled. Verify
   the server identity and empty session list before starting the test.
2. Seed a root record and hold the fake watch open. Wait for the last expected
   child event before capturing live `program_status` records. Publish the next
   synthetic response by renaming its completed fixture file into place, then
   wait for the next expected child event and capture the live records again.
3. Release the watch or send Ctrl-C through the PTY. Compare the event stream
   and the final snapshot. Check the watch and reporter processes, the shell
   exit status, the empty session list after teardown and the closed socket.

## Why This Matters

The event stream captures report order, while live and final snapshots show
which records Rex retains. Seeding a root catches accidental overwrites or
clears outside the workflow. Waiting on events keeps the checks independent
of when the reporter's next poll happens.

## When to Apply

Use this pattern for terminal reporters with intermediate measurements or
temporary child records. A private server verifies the OSC protocol and
record lifecycle. Desktop indicators need a separate client observation.

## Examples

The [workflow scenario](../../../tests/scenarios/ci-wait.sh) observes 33% and
66% progress across two job snapshots. Both the [normal exit golden](../../../tests/golden/ci-wait.txt)
and the [Ctrl-C golden](../../../tests/golden/ci-wait-cancel.txt) show the
three job records cleared before the final workflow report, with the seeded
root still present. The shell exits 0 on completion and 130 on Ctrl-C.

## Related

[Golden harness and portability pitfalls](../../history/golden-harness-and-portability-pitfalls-2026-11-24.md)
covers event-based waits, golden normalization and safe updates.
