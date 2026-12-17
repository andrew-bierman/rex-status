# Troubleshooting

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
