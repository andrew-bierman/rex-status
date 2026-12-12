# Mac client checklist

The desktop release gate is open. The December 12, 2026 UTC attempt was blocked
before Mac session setup. The run record includes the pinned candidate, setup
commands, access results, and case dispositions. [macOS Rex desktop run](history/macos-rex-desktop.md)

## Core checks

Run these in Rex on macOS with system zsh, the wrappers sourced, and the presets
installed.

- [ ] An indeterminate job in an **unfocused** tab shows an in-progress spinner
      and then a done marker when it finishes.
- [ ] A progress **pie / percent** appears for a preset with `progress` (pytest `-v`, CMake make)
      and the value moves forward.
- [ ] The **blocked** symbol appears at the fixture's `Enter a value:` prompt
      during `terraform apply` and clears after the response.
- [ ] Ctrl-C in a wrapped command returns the tab to idle and clears the spinner.
- [ ] The nested workload shows independent `build` and `build/make` records.
      The parent stays working after the child finishes and completes on its own exit.

## Optional checks

- [ ] Session picker shows the completed/blocked indicator for a session whose job finished or
      is waiting.
- [ ] **Dock badge**, **sound** or notification, if enabled in your Rex settings, fire on done
      and on blocked, and are not repeated on every progress update.
- [ ] `bellwether run --pty -- claude` (needs an account): Claude Code's own status stays on the
      root and bellwether's appears on the child record `bellwether`.
- [ ] `bellwether probe` in a Rex tab reports supported; in a plain terminal it reports
      unsupported and typing still works afterwards.
- [ ] Repeat the `make` check in a fresh macOS system zsh tab.
- [ ] `bin/ci-wait` against a real repository: working, then done or error, with the id
      `ci/<workflow>`.
