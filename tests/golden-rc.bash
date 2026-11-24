# rcfile for the interactive bash that the golden harness runs inside a throwaway Rex session.
# Not for your own shell. PATH and XDG_CONFIG_HOME are set by `env` in the session command.
PS1='$ '
HISTFILE=/dev/null
. "$REX_STATUS_ROOT/shell/rex-status.bash"
# Record each command's exit status at the prompt (the harness reads this instead of typing
# into the shell, which could reach a still-running command).
[ -n "${REX_STATUS_RC_LOG:-}" ] && PROMPT_COMMAND='echo "rc=$?" >> "$REX_STATUS_RC_LOG"'
