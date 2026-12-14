# Used by the isolated golden harness as its .zshrc.
PROMPT='$ '
HISTFILE=/dev/null
# Keep the foreground process group stable so Rex's foreground cleanup does
# not retire the seeded record during the completion check.
unsetopt monitor
REX_STATUS_SLOW_COMMANDS=1
source "$REX_STATUS_ROOT/shell/rex-status.zsh"

precmd() {
  printf 'rc=%s\n' "$?" >> "$REX_STATUS_RC_LOG"
}
