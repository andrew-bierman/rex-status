#!/bin/bash -p
# Install an opt-in PATH directory without editing the caller's configuration.
set -e

die() {
  printf 'rex-status: %s\n' "$1" >&2
  exit 1
}

case ${1-} in
  -h | --help)
    printf 'usage: %s [destination]\n' "$0"
    printf 'Installs PATH shims for REX_STATUS_COMMANDS into a new directory and prints its bin path.\n'
    exit 0
    ;;
  -*) die "unknown option '$1' (usage: $0 [destination]; use ./$1 for a directory of that name)" ;;
esac
[ "$#" -le 1 ] || die "usage: $0 [destination]"
case $0 in */*) here=${0%/*}/ ;; *) here=. ;; esac
here=$(CDPATH= cd -P -- "$here" && printf '%s.' "$PWD")
here=${here%.}
. "$here/rex-status-policy.bash"

IFS=$' \t\n' read -r -d '' -a names <<< "${REX_STATUS_COMMANDS:-$_rex_status_default_commands}" || :
[ "${#names[@]}" -gt 0 ] || die 'no command names in REX_STATUS_COMMANDS'
for name in "${names[@]+"${names[@]}"}"; do
  _rex_status_valid_command_name "$name" || die "invalid command name '$name'"
done

destination=${1-${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims}
[ -n "$destination" ] || die 'destination is empty'
case $destination in /*) ;; *) destination=$PWD/$destination ;; esac
while [ "${destination%/}" != "$destination" ]; do
  destination=${destination%/}
done
leaf=${destination##*/}
case $leaf in '' | . | ..) die "invalid destination '$destination'" ;; esac
parent=${destination%/*}
parent=${parent:-/}
command -p mkdir -p -- "$parent"
parent=$(CDPATH= cd -P -- "$parent" && printf '%s.' "$PWD")
parent=${parent%.}
destination=${parent%/}/$leaf
case $destination in *:*) die "'$destination' contains ':', which PATH cannot hold; choose another destination" ;; esac

# Claim the destination before creating any files in it. Publish bin in one
# rename after its payload and all links are ready.
command -p mkdir -- "$destination" || die "could not claim '$destination'; choose a new destination"
trap '[ -d "$destination/bin" ] || command -p rm -rf -- "$destination"' EXIT
trap 'exit 1' HUP INT TERM
command -p mkdir -- "$destination/libexec" "$destination/.bin-staging"
command -p cp -- "$here/rex-status-shim.bash" "$here/rex-status-policy.bash" "$destination/libexec/"
command -p chmod +x -- "$destination/libexec/rex-status-shim.bash"
for name in "${names[@]+"${names[@]}"}"; do
  link=$destination/.bin-staging/$name
  # After validation, a symlink at this path represents a duplicate token.
  [ -L "$link" ] || command -p ln -s -- ../libexec/rex-status-shim.bash "$link"
done
command -p mv -- "$destination/.bin-staging" "$destination/bin"
printf '%s\n' "$destination/bin"
