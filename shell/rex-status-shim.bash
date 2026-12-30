#!/bin/bash -p
# Bash's privileged mode bypasses BASH_ENV and imported definitions. The
# selected command still inherits the caller's PATH and environment.

# Set resolved to the physical file for inspection. Keep the PATH candidate's spelling when
# executing it because version managers can select tools by that pathname.
_rex_status_resolve_file() {
  local path=$1 directory link hops=0
  case $path in /*) ;; *) path=./$path ;; esac
  while [ -L "$path" ]; do
    [ "$hops" -lt 40 ] || return 1
    directory=$(CDPATH= cd -P -- "${path%/*}/" && printf '%s.' "$PWD") || return 1
    directory=${directory%.}
    # Keep trailing newlines in a link target across command substitution.
    link=$(command -p readlink "${directory%/}/${path##*/}" && printf '.') || return 1
    link=${link%$'\n.'}
    case $link in /*) path=$link ;; *) path=${directory%/}/$link ;; esac
    hops=$((hops + 1))
  done
  directory=$(CDPATH= cd -P -- "${path%/*}/" && printf '%s.' "$PWD") || return 1
  directory=${directory%.}
  resolved=${directory%/}/${path##*/}
}

_rex_status_is_shim() {
  local candidate=$1 path directory link hops=0
  [ "$candidate" -ef "$dispatcher" ] && return 0
  [ -L "$candidate" ] || return 1
  path=$candidate
  case $path in /*) ;; *) path=./$path ;; esac
  while [ -L "$path" ]; do
    [ "$hops" -lt 40 ] || return 1
    directory=$(CDPATH= cd -P -- "${path%/*}/" && printf '%s.' "$PWD") || return 1
    directory=${directory%.}
    link=$(command -p readlink "${directory%/}/${path##*/}" && printf '.') || return 1
    link=${link%$'\n.'}
    case $link in /*) path=$link ;; *) path=${directory%/}/$link ;; esac
    hops=$((hops + 1))
  done
  [ "${path##*/}" = rex-status-shim.bash ] || return 1
  directory=$(CDPATH= cd -P -- "${path%/*}/" && printf '%s.' "$PWD") || return 1
  directory=${directory%.}
  case ${directory%/}/rex-status-shim.bash in
    */libexec/rex-status-shim.bash)
      [ -f "$directory/rex-status-policy.bash" ] && [ -d "${directory%/libexec}/bin" ]
      ;;
    *) return 1 ;;
  esac
}

# Set found to the first executable, preserving even the empty final PATH
# component. Remember a permission failure in case no later entry can run.
_rex_status_find() {
  local name=$1 rest=$PATH directory candidate
  found= denied=
  while :; do
    directory=${rest%%:*}
    candidate=${directory:-.}/$name
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      if ! _rex_status_is_shim "$candidate"; then
        found=$candidate
        return 0
      fi
    elif [ -z "$denied" ] && [ -e "$candidate" ] && [ ! -d "$candidate" ] &&
      ! _rex_status_is_shim "$candidate"; then
      denied=$candidate
    fi
    case $rest in *:*) rest=${rest#*:} ;; *) return 1 ;; esac
  done
}

_rex_status_valid_parent() {
  local LC_ALL=C rest=$1 segment levels=0
  [ -n "$rest" ] || return 0
  while :; do
    segment=${rest%%/*}
    case $segment in '' | *[!A-Za-z0-9._+-]*) return 1 ;; esac
    levels=$((levels + 1))
    [ "${#segment}" -le 32 ] && [ "$levels" -lt 8 ] || return 1
    case $rest in */*) rest=${rest#*/} ;; *) return 0 ;; esac
  done
}

_rex_status_child_id() {
  local LC_ALL=C name=$1 slug checksum
  slug=${name//[!A-Za-z0-9_-]/-}
  if [ "$slug" = "$name" ] && [ "${#slug}" -le 27 ]; then
    printf 'shim-%s\n' "$slug"
  else
    checksum=$(printf '%s' "$name" | command -p cksum) || return 1
    printf 'shim-%s-%s\n' "${slug:0:16}" "${checksum%% *}"
  fi
}

_rex_status_resolve_file "$0" || exit 126
dispatcher=$resolved
. "${dispatcher%/*}/rex-status-policy.bash" || exit 126
name=${0##*/}
# Sourced wrappers have already applied their policy and can see unexported opt-outs.
# Consume the handoff here so the target's own shim invocations decide independently.
wrapper_policy=${_REX_STATUS_SHIM_POLICY-}
unset _REX_STATUS_SHIM_POLICY
if ! _rex_status_find "$name"; then
  if [ -n "$denied" ]; then
    printf 'rex-status: %s: Permission denied\n' "$denied" >&2
    exit 126
  fi
  printf 'rex-status: %s: command not found\n' "$name" >&2
  exit 127
fi
target=$found

# A nonempty override further filters the installed names using literal tokens.
allowed=${REX_STATUS_COMMANDS-}
allowed=${allowed//$'\t'/ }
allowed=${allowed//$'\n'/ }
if [ -n "$allowed" ] && [[ " $allowed " != *" $name "* ]]; then
  exec -- "$target" "$@"
fi
if [ "$name" = bellwether ] || [ "${REX_STATUS-}" = 0 ] || [ "${BELLWETHER-}" = 0 ] ||
  [ ! -t 0 ] || [ ! -t 1 ] || [ ! -t 2 ] || [ "$wrapper_policy" = skip ] ||
  { [ "$wrapper_policy" != allow ] && ! _rex_status_wants "$name" "$@"; } ||
  ! _rex_status_valid_parent "${BELLWETHER_PARENT_ID-}" || ! _rex_status_find bellwether ||
  ! "$found" --version >/dev/null 2>&1 || ! child=$(_rex_status_child_id "$name"); then
  exec -- "$target" "$@"
fi

exec -- "$found" run --pty --id "$child" --msg="$name" -- "$target" "$@"
