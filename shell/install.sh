#!/usr/bin/env sh
# Prints what to add to your shell setup. It NEVER edits an rc file, config.fish, or
# ~/.config/bellwether/presets.toml: copy the lines yourself.
#
#   shell/install.sh [bash|zsh|fish]      (default: the shell named by $SHELL)
set -eu
case ${1-} in
  -h | --help)
    sed -n '2,/^set -eu/p' "$0" | sed '$d;s/^# \{0,1\}//'
    exit 0
    ;;
esac
[ "$#" -le 1 ] || { echo "rex-status: unexpected argument '$2'" >&2; exit 2; }
[ "$#" -eq 0 ] || [ -n "$1" ] || { echo "rex-status: shell name must not be empty" >&2; exit 2; }
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(dirname "$here")
sh_name=${1:-$(basename "${SHELL:-bash}")}
case $sh_name in
  bash) rc="$HOME/.bashrc" ;;
  zsh) rc="${ZDOTDIR:-$HOME}/.zshrc" ;;
  fish) rc="${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" ;;
  *) echo "rex-status: no snippet for '$sh_name' (have: bash, zsh, fish)" >&2; exit 2 ;;
esac

# Single-quote a path for the chosen shell. fish also reads \\ and \' inside single quotes.
quote() {
  if [ "$sh_name" = fish ]; then
    printf '%s\n' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/\\\\'/g" -e "1s/^/'/" -e "\$s/\$/'/"
  else
    printf '%s\n' "$1" | sed -e "s/'/'\\\\''/g" -e "1s/^/'/" -e "\$s/\$/'/"
  fi
}

printf 'rex-status: nothing was changed. To enable the wrappers, add this line to %s yourself:\n\n' "$rc"
printf '    source %s\n\n' "$(quote "$here/rex-status.$sh_name")"

printf 'For PATH shims in non-interactive commands, run %s and prepend the printed directory to PATH.\n\n' "$(quote "$here/install-shims.sh")"

# Check from outside the repo: mise shims resolve per directory, so a tool pinned by this
# repo's mise.toml works here but not in a new shell started elsewhere.
if (cd "${HOME:-/}" && command -v bellwether >/dev/null 2>&1 && bellwether --version >/dev/null 2>&1); then
  printf 'bellwether found: %s\n\n' "$(cd "${HOME:-/}" && command -v bellwether)"
else
  printf 'bellwether is not on PATH. Install it first, for example:\n    mise use -g "github:bscott/bellwether@0.1.2"\n    (or: brew install bscott/tap/bellwether)\n\n'
fi

presets="${XDG_CONFIG_HOME:-$HOME/.config}/bellwether/presets.toml"
printf 'Optional, for percent progress and prompt detection (bellwether reads one user file, %s):\n\n' "$presets"
if [ -e "$presets" ]; then
  printf '    # it already exists; merge by hand, names must not collide:\n    diff %s %s\n' "$(quote "$presets")" "$(quote "$root/presets/presets.toml")"
else
  printf '    mkdir -p %s\n    cp %s %s\n' "$(quote "$(dirname "$presets")")" "$(quote "$root/presets/presets.toml")" "$(quote "$presets")"
fi
printf '\nOpt out for one command with BELLWETHER=0 (e.g. BELLWETHER=0 make test), or set REX_STATUS=0 before sourcing.\n'
