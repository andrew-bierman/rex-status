# Mac client checklist (untested)

These checks need the Rex Mac or iOS app and were not run. The Linux server only shows that the protocol records are right. In a Rex tab on the Mac, with the wrappers sourced and presets installed:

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
