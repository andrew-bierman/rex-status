# macOS system zsh verification

On December 11, 2026 UTC, the clean install and all six PTY cases passed on
candidate `df9da7ffb88ab4f558169c530cae326f8c1362ec`. The GitHub-hosted `macos-15`
runner reported macOS 15.8.2 (24H232) on arm64, `/bin/zsh` 5.9
(`arm64-apple-darwin24.0`), Bellwether 0.1.2, mise 2026.11.15, and Python
3.15.2. [Native Actions run](https://github.com/andrew-bierman/rex-status/actions/runs/48710403851)

## Clean install

The job used a disposable home with clean startup files and `ZDOTDIR` unset.
It activated mise first in `~/.zshrc` and appended the source line printed by
the installer. It omitted the optional Bellwether presets. From the disposable
home, the job ran these steps.

```sh
mise use -g 'github:bscott/bellwether@0.1.2'
checkout="$HOME/.local/share/rex-status"
git clone https://github.com/andrew-bierman/rex-status "$checkout"
git -C "$checkout" checkout --detach df9da7ffb88ab4f558169c530cae326f8c1362ec
/bin/zsh -ic 'SHELL=/bin/zsh "$HOME/.local/share/rex-status/shell/install.sh"'
# Append the printed source line to ~/.zshrc after mise activation.
/bin/zsh -ic 'bellwether --version; type make'
```

The fresh shell started outside the checkout and printed `bellwether 0.1.2`
and `make is a shell function`.

## PTY results

From the pinned checkout the job ran
`nice -n 10 python3 -I tests/macos-zsh.py --run-dir "$EVIDENCE/cases"`.
The fixture uses Python's `pty.fork()` with system zsh. It compares each
redirected invocation against plain `make`. All six cases ran and passed.

| Case | Exit | OSC 7501 states | Observation |
| --- | --- | --- | --- |
| `make ok` | 0 | `working` → `done` | Wrapped success |
| `make fail` | 2 | `working` → `error` | Wrapped failure |
| `make slow`, then PTY Ctrl-C | 130 | `working` → `idle` | Ctrl-C sent after the first progress line and `working` |
| `make ok > out` | 0 | None | Nonempty output file matched plain `make` |
| `make ok 2> err` | 0 | None | Stdout matched plain `make` and the stderr file was empty |
| `make ok < input` | 0 | None | Output matched plain `make` |

A separate three-second timeout probe ran `make slow` without Ctrl-C. It
retained `working` and raw progress, reaped the shell after 3.14 seconds with
signal 9, and passed. An earlier run passed the six cases but exposed a
permission error during timeout cleanup. The verified fixture signals its
descendants before closing the PTY and reaps the shell.
[Earlier native run](https://github.com/andrew-bierman/rex-status/actions/runs/48709894295)

## Linux checks

On the same fixture revision, `nice -n 10 mise run test:shell` passed all
132 cases. `nice -n 10 mise run test` passed hygiene, shell wrappers,
`ci-wait`, `rex-omni`, preset replays, and the isolated golden harness.
The golden harness used Rex 1.0.2-preview.1 (API 37), verified an empty
session list, and stopped its private server. No suite was skipped. These
checks ran before the docs-only commit that adds this record.
