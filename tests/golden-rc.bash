# rcfile for the interactive bash that the golden harness runs inside a throwaway Rex session.
# Not for your own shell. PATH and XDG_CONFIG_HOME are set by `env` in the session command.
PS1='$ '
HISTFILE=/dev/null
. "$REX_STATUS_ROOT/shell/rex-status.bash"
