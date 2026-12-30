# rex-status for bash. Source this from your own rc file (shell/install.sh prints the line).
#
# Defines wrapper functions for an allowlist of long-running dev commands. When
# stdout is a terminal, each wrapped call runs as `bellwether run --pty -- CMD ...`
# so the Rex tab shows OSC 7501 status (Rex docs: build/program-status).
# Otherwise (pipes, redirects, scripts, CI) it is a plain `command CMD ...`.
#
# Wrapped only when stdin, stdout and stderr are all terminals (and bellwether runs).
#
# Opt out for one command:  BELLWETHER=0 make test     (or REX_STATUS=0)
# Opt out entirely:         set REX_STATUS=0 before sourcing, or `unset -f make npm ...`
# Change the allowlist:     REX_STATUS_COMMANDS="make pytest" before sourcing.
#
# Exit codes and signals are bellwether's: it exits with the command's status and
# re-raises the command's fatal signal on itself. This file adds nothing on top.

_rex_status_dir=${BASH_SOURCE[0]}
case $_rex_status_dir in
  */*) _rex_status_dir=${_rex_status_dir%/*} ;;
  *) _rex_status_dir=. ;;
esac
. "$_rex_status_dir/rex-status-policy.bash" || return
unset _rex_status_dir
: "${REX_STATUS_COMMANDS:=$_rex_status_default_commands}"

# type -P bypasses functions and honors Bash's command hash. With checkhash or POSIX
# mode Bash retries invalid cached entries, but type -P still prints them.
_rex_status_command_path() {
  local cached
  if shopt -q checkhash || shopt -qo posix; then
    if cached=$(builtin hash -t -- "$1" 2>/dev/null && printf '.'); then
      cached=${cached%$'\n.'}
      if [[ ! -f $cached || ! -x $cached ]]; then
        builtin hash -d -- "$1"
      fi
    fi
  fi
  builtin type -P -- "$1"
}

_rex_status_is_managed_shim() {
  local path=$1 directory link hops=0
  while [[ -L $path ]]; do
    [[ $hops -lt 40 ]] || return 1
    # Resolve the directory before following a relative link within it.
    directory=$(CDPATH= builtin cd -P -- "${path%/*}/" && printf '%s.' "$PWD") || return 1
    directory=${directory%.}
    link=$(command -p readlink "${directory%/}/${path##*/}" && printf '.') || return 1
    link=${link%$'\n.'}
    case $link in
      /*) path=$link ;;
      *) path=${directory%/}/$link ;;
    esac
    hops=$((hops + 1))
  done
  directory=$(CDPATH= builtin cd -P -- "${path%/*}/" && printf '%s.' "$PWD") || return 1
  directory=${directory%.}
  [[ ${directory%/}/${path##*/} == */libexec/rex-status-shim.bash &&
     -f $directory/rex-status-policy.bash && -d $directory/../bin ]]
}

# Probe bellwether once per non-shim binary path so steady-state wrapped commands avoid an
# extra fork+exec before `bellwether run`, while version-manager shims and PATH updates re-probe.
_rex_status_has_bellwether() {
  local bw_path resolved_bw
  if [[ -n ${_rex_status_bw_verified-} && $PATH == "${_rex_status_bw_path_env-}" &&
        -f $_rex_status_bw_verified && -x $_rex_status_bw_verified ]]; then
    return 0
  fi
  bw_path=$(_rex_status_command_path bellwether && printf '.') || return 1
  bw_path=${bw_path%$'\n.'}
  [[ -n $bw_path ]] || return 1
  if [[ $bw_path == "${_rex_status_bw_verified-}" && -f $bw_path && -x $bw_path ]]; then
    _rex_status_bw_path_env=$PATH
    return 0
  fi
  if ! command "$bw_path" --version >/dev/null 2>&1; then
    _rex_status_bw_verified=
    _rex_status_bw_path_env=
    return 1
  fi
  resolved_bw=$bw_path
  if [[ -L $bw_path ]]; then
    resolved_bw=$(command -p readlink "$bw_path" 2>/dev/null || printf '%s' "$bw_path")
  fi
  if [[ $bw_path != */shims/* && $resolved_bw != */shims/* ]]; then
    _rex_status_bw_verified=$bw_path
    _rex_status_bw_path_env=$PATH
  fi
  return 0
}

# Wrap only when stdin, stdout AND stderr are all terminals: `bellwether run --pty` gives the
# child a fresh pty for all three, so `make 2>err.log` or `tool </dev/null` would otherwise
# change behaviour. bellwether must also actually work here: a mise shim for a tool with no
# active version is found by `command -v` but exits 1 without running anything, so probe it.
_rex_status_run() {
  local cmd=$1 target policy fresh
  shift
  # Non-TTY and bellwether calls never wrap (and managed shims check the same descriptors).
  if [ "$cmd" = bellwether ] || [ ! -t 0 ] || [ ! -t 1 ] || [ ! -t 2 ]; then
    command "$cmd" "$@"
    return
  fi
  # The subshell lets checkhash ignore stale entries without changing the caller's cache.
  target=$(_rex_status_command_path "$cmd" && printf '.') || target=
  target=${target%$'\n.'}
  if [[ -n $target && $target != */* ]]; then target=./$target; fi
  if [[ -L $target && -x $target ]] && _rex_status_is_managed_shim "$target" 2>/dev/null; then
    if [[ $'\n'$(builtin type -at -- "$cmd")$'\n' == *$'\nbuiltin\n'* ]]; then
      command "$cmd" "$@"
      return
    fi
    policy=skip
    if [[ ${REX_STATUS-} != 0 && ${BELLWETHER-} != 0 ]] && _rex_status_wants "$cmd" "$@"; then
      policy=allow
    fi
    _REX_STATUS_SHIM_POLICY=$policy command "$target" "$@"
    return
  fi
  if [ "${BELLWETHER-}" = 0 ] || [ "${REX_STATUS-}" = 0 ] ||
    ! _rex_status_wants "$cmd" "$@" || ! _rex_status_has_bellwether; then
    command "$cmd" "$@"
    return
  fi
  # Keep Bellwether's usual command name unless Bash selected a different cached path.
  if [[ -n $target ]] && builtin hash -t -- "$cmd" >/dev/null 2>&1; then
    fresh=$(builtin hash -d -- "$cmd"; builtin type -P -- "$cmd" && printf '.') || fresh=
    if [[ $target != "${fresh%$'\n.'}" ]]; then
      command bellwether run --pty --msg="$cmd" -- "$target" "$@"
      return
    fi
  fi
  command bellwether run --pty -- "$cmd" "$@"
}

# Define one wrapper per name. Names are validated (they go through eval), and a name that
# already has a function is skipped so a lazy-loader such as `npm()` is not overwritten:
# source this file BEFORE such loaders. The `function NAME` form is not alias-expanded, so an
# existing `alias make='make -j4'` neither breaks the definition nor is lost (it expands to
# the wrapper).
if [ "${REX_STATUS-}" != 0 ]; then
  IFS=$' \t\n' read -r -d '' -a _rex_status_names <<< "$REX_STATUS_COMMANDS" || :
  for _rex_status_c in "${_rex_status_names[@]+"${_rex_status_names[@]}"}"; do
    if ! _rex_status_valid_command_name "$_rex_status_c"; then
      echo "rex-status: ignoring invalid command name '$_rex_status_c'" >&2
      continue
    fi
    if declare -F -- "$_rex_status_c" >/dev/null 2>&1; then
      case $- in *i*) echo "rex-status: '$_rex_status_c' is already a function, not wrapping it" >&2 ;; esac
      continue
    fi
    eval "function ${_rex_status_c} { _rex_status_run ${_rex_status_c} \"\$@\"; }"
  done
  unset _rex_status_c _rex_status_names
fi
