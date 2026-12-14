#!/usr/bin/env sh
# Prints what to add to your shell setup. It NEVER edits an rc file, config.fish, or
# ~/.config/bellwether/presets.toml: copy the lines yourself.
#
#   shell/install.sh [bash|zsh|fish]      (default: the shell named by $SHELL)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
sh_name=${1:-$(basename "${SHELL:-bash}")}
case $sh_name in
  bash) rc="$HOME/.bashrc" ;;
  zsh) rc="${ZDOTDIR:-$HOME}/.zshrc" ;;
  fish) rc="${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" ;;
  *) echo "rex-status: no snippet for '$sh_name' (have: bash, zsh, fish)" >&2; exit 2 ;;
esac

printf 'rex-status: nothing was changed. To enable the wrappers, add this line to %s yourself:\n\n' "$rc"
printf '    source "%s/rex-status.%s"\n\n' "$here" "$sh_name"

printf 'For PATH shims in non-interactive commands, run "%s/install-shims.sh" and prepend the printed directory to PATH.\n\n' "$here"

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
  printf '    # it already exists; merge by hand, names must not collide:\n    diff "%s" "%s/presets/presets.toml"\n' "$presets" "$root"
else
  printf '    mkdir -p "%s"\n    cp "%s/presets/presets.toml" "%s"\n' "$(dirname "$presets")" "$root" "$presets"
fi
printf '\nOpt out for one command with BELLWETHER=0 (e.g. BELLWETHER=0 make test), or set REX_STATUS=0 before sourcing.\n'
