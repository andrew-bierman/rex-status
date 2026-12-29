# Troubleshooting

## Nothing shows in the tab

When something the wrappers need is missing, they run your command unwrapped and say nothing. `rex-status-doctor` checks each of those things and prints a fix. Run it in the Rex tab and the directory where the status is missing:

```sh
~/.local/share/rex-status/bin/rex-status-doctor
```

With an Amber install, the command is in the plugin's own `bin` directory, if the installed release includes it. The `rex_status_info` action returns that directory as `bin_dir` (`rex do rex_status_info --json`).

It checks the shell named by `$SHELL`. Pass `bash`, `zsh` or `fish` to check another. It edits nothing, and exits 0 when no check failed, 1 when one did, and 2 on a usage error.

To test the path to Rex, add `--emit-test`. It reports `working` for two seconds and then clears it, so the tab should show a spinner. If every check is `ok` and no spinner shows, the terminal is not passing reports on to Rex.

| Check | `warn` or `fail` means |
| --- | --- |
| `bellwether` | `fail`: it is not on PATH, or `bellwether --version` fails in this directory. A mise shim does that when no version is active here. `warn`: it is older than the tested 0.1.2, or its version is not readable |
| `wrapper-bellwether` | Shown only when `REX_STATUS_BELLWETHER` is set. `ci-wait` uses that variable, but the wrappers need a working `bellwether` on PATH |
| `opt-out` | `BELLWETHER=0` or `REX_STATUS=0` is exported, so nothing is wrapped |
| `terminal` | stdin, stdout or stderr is not a terminal. Wrapping needs all three |
| `snippet` | Your startup file has no line that sources `rex-status.<shell>`. The doctor prints the line to add |
| `allowlist` | `REX_STATUS_COMMANDS` is blank or has invalid names. Shown only when it is exported |
| `presets` | `presets.toml` is missing, so there is no percent or prompt detection, or it differs from this checkout. A difference is expected if you merged your own presets |
| `path-shims` | Another directory with the same command comes before the shim directory on PATH |
| `rex` | The `rex` command is missing or fails. Reports still work in a remote pane of a Rex running elsewhere |
| `gh`, `python3` | Missing. Only `ci-wait`, `rex-omni` and `rex-pigeon-status` use them |
| `emit-test` | `bellwether emit` failed, or the test was not sent because of an earlier problem |

The doctor sees only exported variables, and it reads your startup file as text. It cannot tell whether the shell you are in loaded the snippet. For that, run `type make`: it should say that `make` is a function. Open a new shell after changing the startup file.

If the checks pass and one command still shows nothing, that subcommand may not be wrapped. `git push` is and `git log` is not. See [Configuration](CONFIGURATION.md#commands-and-flags).

## Slow command completion in Zsh

In an interactive Zsh in Rex, set `REX_STATUS_SLOW_COMMANDS=1` before sourcing the snippet. To enable it for future shells, put the setting immediately above the `source` line in your `.zshrc`.

```zsh
REX_STATUS_SLOW_COMMANDS=1
source ~/.local/share/rex-status/shell/rex-status.zsh
sleep 6
unset REX_STATUS_SLOW_COMMANDS
sleep 6
```

The first `sleep` reports `done`. Unsetting the variable disables the hook immediately, so the second `sleep` emits no completion report. The hook is off by default and runs only in interactive Zsh.

An eligible unwrapped foreground command must take **more than five seconds**. When the prompt returns, the hook sends one `done` or `error` update to the fixed `shell/last` child record, leaving the root record untouched. Each completion replaces the previous `shell/last` update. Commands that actually run through a wrapper keep their usual reports. Bypassing the wrapper with `BELLWETHER=0 make test` can make that command eligible for the hook. `REX_STATUS=0` suppresses both paths. Background commands and pipelines are outside the hook's scope.
