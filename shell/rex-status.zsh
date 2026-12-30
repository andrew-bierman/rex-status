# rex-status for zsh. Source this from your own rc file (shell/install.sh prints the line).
# See rex-status.bash for the shared wrapper behavior.
# Tested with zsh 5.8 (static build from romkatv/zsh-bin via mise) in tests/shell.sh.
#
# Bypass wrapping for one command: BELLWETHER=0 make test (or REX_STATUS=0)
# Change the allowlist:     REX_STATUS_COMMANDS="make pytest" before sourcing.
# Report slow unwrapped commands: REX_STATUS_SLOW_COMMANDS=1 before sourcing.

: "${REX_STATUS_COMMANDS:=pytest py.test make npm pnpm bun docker terraform nix git cargo}"

_rex_status_takes_value() {
  case "$1:$2" in
    git:-C | git:-c | git:--git-dir | git:--work-tree | git:--namespace | git:--config-env | git:--attr-source) return 0 ;;
    docker:-H | docker:--host | docker:--context | docker:-c | docker:--config | docker:--log-level | docker:-l | docker:--tlscacert | docker:--tlscert | docker:--tlskey | docker:--builder) return 0 ;;
    npm:--prefix | npm:-C | npm:-w | npm:--workspace | npm:--registry | npm:--loglevel | npm:--cache | npm:--userconfig | npm:--globalconfig) return 0 ;;
    npm:--script-shell | npm:--omit | npm:--include | npm:--tag | npm:--node-options | npm:--otp) return 0 ;;
    pnpm:--filter | pnpm:--filter-prod | pnpm:-F | pnpm:-C | pnpm:--dir | pnpm:--loglevel | pnpm:--reporter | pnpm:--registry | pnpm:--store-dir) return 0 ;;
    pnpm:--lockfile-dir | pnpm:--modules-dir | pnpm:--virtual-store-dir | pnpm:--network-concurrency | pnpm:--child-concurrency) return 0 ;;
    pnpm:--node-linker | pnpm:--package-import-method) return 0 ;;
    bun:--cwd | bun:--filter | bun:-F) return 0 ;;
    cargo:--color | cargo:--config | cargo:-Z | cargo:-C | cargo:--manifest-path | cargo:--target-dir) return 0 ;;
    go:-C) return 0 ;;
    uv:--directory | uv:--project | uv:--python | uv:-p | uv:--cache-dir | uv:--config-file | uv:--color | uv:--index | uv:--default-index | uv:-i | uv:--extra-index-url) return 0 ;;
    nix:--option | nix:--experimental-features | nix:--extra-experimental-features | nix:--log-format | nix:--store | nix:--system) return 0 ;;
    nix:-j | nix:--max-jobs | nix:--cores | nix:--builders | nix:--access-tokens | nix:--substituters | nix:--extra-substituters) return 0 ;;
    nix:--trusted-public-keys | nix:--extra-trusted-public-keys) return 0 ;;
  esac
  return 1
}

_rex_status_wants() {
  emulate -L zsh
  local cmd=$1 a sub= sub2= skip=0 n=0
  case $cmd in
    npm | pnpm | bun | docker | terraform | tofu | nix | git | cargo | go | uv) ;;
    *) return 0 ;;
  esac
  shift
  for a in "$@"; do
    if (( skip )); then skip=$((skip - 1)); continue; fi
    case $a in
      --) break ;;
      -*)
        if _rex_status_takes_value "$cmd" "$a"; then skip=1; fi
        if [ "$cmd:$a" = nix:--option ]; then skip=2; fi
        continue
        ;;
      +*) if [ "$cmd" = cargo ] && [ "$n" = 0 ]; then continue; fi ;; # cargo +nightly build
    esac
    n=$((n + 1))
    if [[ $n == 1 ]]; then sub=$a; else sub2=$a; break; fi
  done
  case $cmd in
    pytest | py.test | make | gmake | ninja | ninja-build) return 0 ;;
    npm | pnpm | bun)
      case $sub in
        install | i | ci | add | update | up | upgrade | test | t | build | publish | pack) return 0 ;;
        run | run-script) case $sub2 in build | test | lint | typecheck | check | compile | e2e | verify | bench) return 0 ;; esac ;;
      esac
      ;;
    docker)
      case $sub in
        build | pull | push) return 0 ;;
        buildx) [[ $sub2 == (build|bake) ]] && return 0 ;;
        compose) [[ $sub2 == (build|pull|push) ]] && return 0 ;;
      esac
      ;;
    terraform | tofu) case $sub in apply | plan | init | destroy | refresh | import) return 0 ;; esac ;;
    nix) case $sub in build | flake) return 0 ;; esac ;;
    git)
      case $sub in
        push | pull | fetch | clone | gc | repack) return 0 ;;
        submodule) [[ $sub2 == update ]] && return 0 ;;
      esac
      ;;
    cargo) case $sub in build | b | test | t | check | c | clippy | install | doc | bench | nextest | fetch | publish | update) return 0 ;; esac ;;
    go)
      case $sub in
        build | test | install | get | generate | vet) return 0 ;;
        mod) [[ $sub2 == (download|tidy|vendor) ]] && return 0 ;;
      esac
      ;;
    uv) case $sub in sync | lock | build | publish | pip | run) return 0 ;; esac ;;
    *) return 0 ;;
  esac
  return 1
}

# Probe bellwether once per non-shim binary path so steady-state wrapped commands avoid an
# extra fork+exec before `bellwether run`, while version-manager shims and PATH updates re-probe.
_rex_status_has_bellwether() {
  local bw_path resolved_bw
  if (( ${+commands[bellwether]} )) && [[ -f ${commands[bellwether]} && -x ${commands[bellwether]} ]]; then
    bw_path=${commands[bellwether]}
  else
    bw_path=$(builtin whence -p -- bellwether && printf '.') || return 1
    bw_path=${bw_path%$'\n.'}
  fi
  [[ -n $bw_path ]] || return 1
  if [[ $bw_path == "${_rex_status_bw_verified-}" && -f $bw_path && -x $bw_path ]]; then
    return 0
  fi
  if ! command "$bw_path" --version >/dev/null 2>&1; then
    _rex_status_bw_verified=
    return 1
  fi
  resolved_bw=${bw_path:A}
  if [[ $bw_path != */shims/* && $resolved_bw != */shims/* ]]; then
    typeset -g _rex_status_bw_verified=$bw_path
  fi
  return 0
}

# Wrap only when stdin, stdout and stderr are all terminals and bellwether actually runs
# (a mise shim with no active version exists on PATH but exits 1). See rex-status.bash.
_rex_status_run() {
  local cmd=$1 target resolved policy fresh
  shift
  if [[ $cmd == bellwether || ! -t 0 || ! -t 1 || ! -t 2 ]]; then
    command "$cmd" "$@"
    return
  fi
  if (( ${+commands[$cmd]} )) && [[ -f ${commands[$cmd]} && -x ${commands[$cmd]} ]]; then
    target=${commands[$cmd]}
  else
    target=$(builtin whence -p -- "$cmd" && printf '.') || target=
    target=${target%$'\n.'}
  fi
  if [[ -n $target && $target != */* ]]; then target=./$target; fi
  if [[ -L $target && -x $target ]]; then resolved=${target:A}; fi
  if [[ $resolved == */libexec/rex-status-shim.bash &&
        -f ${resolved:h}/rex-status-policy.bash && -d ${resolved:h}/../bin ]]; then
    if [[ -o posixbuiltins ]] && (( ${+builtins[$cmd]} )); then
      command "$cmd" "$@"
      return
    fi
    policy=skip
    if [[ ${REX_STATUS-} != 0 && ${BELLWETHER-} != 0 ]] && _rex_status_wants "$cmd" "$@"; then
      policy=allow
      # A delegated terminal command already reports under the shim's child ID.
      if [[ -n ${_rex_status_slow_started-} ]]; then
        _rex_status_slow_wrapped=1
      fi
    fi
    _REX_STATUS_SHIM_POLICY=$policy command "$target" "$@"
    return
  fi
  if [[ ${BELLWETHER-} == 0 || ${REX_STATUS-} == 0 ]] ||
    ! _rex_status_wants "$cmd" "$@" || ! _rex_status_has_bellwether; then
    command "$cmd" "$@"
    return
  fi
  if [[ -n ${_rex_status_slow_started-} ]]; then
    _rex_status_slow_wrapped=1
  fi
  if [[ -n $target ]] && (( ${+commands[$cmd]} )); then
    fresh=$(builtin unhash -- "$cmd" 2>/dev/null; builtin whence -p -- "$cmd" && printf '.') || fresh=
    if [[ $target != "${fresh%$'\n.'}" ]]; then
      command bellwether run --pty --msg="$cmd" -- "$target" "$@"
      return
    fi
  fi
  command bellwether run --pty -- "$cmd" "$@"
}

_rex_status_slow_enabled() {
  [[ ${REX_STATUS_SLOW_COMMANDS-} == 1 && ${REX_STATUS-} != 0 && ${BELLWETHER-} != 0 ]]
}

# The lexer leaves quoting intact. Walk each word without expanding it, so a
# quoted literal '$()' is harmless but a substitution in double quotes isn't.
_rex_status_slow_word() {
  local word=$1 literal=${2:-0} quote= char
  local -i i
  for (( i = 1; i <= ${#word}; ++i )); do
    char=${word[i]}
    case $quote:$char in
      single:"'" | ansi:"'" | double:'"') quote= ;;
      single:*) ;;
      ansi:\\ | double:\\ | :\\) (( ++i )) ;;
      ansi:*) ;;
      :"'") quote=single ;;
      :'"') quote=double ;;
      *:'`') return 1 ;;
      *:'$')
        case ${word[i+1]} in
          '(' | '[') return 1 ;;
          '{')
            # More complex parameter expansions can contain nested shell syntax.
            [[ ${word[i+2,-1]} == [A-Za-z_][A-Za-z0-9_]#\}* ]] || return 1
            (( literal )) && return 1
            ;;
          "'")
            if [[ -z $quote ]]; then
              quote=ansi
              (( ++i ))
            elif (( literal )); then
              return 1
            fi
            ;;
          *) (( literal )) && return 1 ;;
        esac
        ;;
      :[\(\)\<\>\;\|\&] | :$'\n') return 1 ;;
      :[\*\?\[\]\{\}\~=]) (( literal )) && return 1 ;;
    esac
  done
  [[ -z $quote ]]
}

# Classify the alias-expanded command line. REPLY is owned by the caller.
_rex_status_slow_classify() {
  local -a words=( "${(z)1}" )
  local word name= value
  local -i redirect=0 command_prefix=0
  for word in "${(@)words}"; do
    if (( redirect )); then
      _rex_status_slow_word "$word" || return 1
      redirect=0
      continue
    fi
    case $word in
      [0-9]#('<'|'>'|'>>'|'>|'|'>>|'|'>!'|'>>!'|'<>'|'<&'|'>&'|'>>&'|'<<<') | \
      '&>'|'&>>'|'&>|'|'&>>|'|'&>!'|'&>>!')
        redirect=1
        continue
        ;;
    esac
    if [[ -n $name ]]; then
      _rex_status_slow_word "$word" || return 1
      continue
    fi
    case $word in
      REX_STATUS+=*) return 1 ;;
      [A-Za-z_][A-Za-z0-9_]#(\+|)=*)
        (( command_prefix )) && return 1
        value=${word#*=}
        if [[ $word == REX_STATUS=* ]]; then
          _rex_status_slow_word "$value" 1 && [[ ${(Q)value} != 0 ]] || return 1
        else
          _rex_status_slow_word "$value" || return 1
        fi
        ;;
      command) command_prefix=1 ;;
      -p | --) (( command_prefix )) || return 1 ;;
      -* | '!' | '{' | '}' | '[[' | \
      if | then | elif | else | fi | for | foreach | while | until | repeat | do | done | \
      case | esac | select | function | time | coproc | noglob | nocorrect | builtin | exec)
        return 1
        ;;
      *)
        _rex_status_slow_word "$word" 1 || return 1
        name=${(Q)word}
        [[ -n $name ]] || return 1
        case $name in
          bg | fg | jobs | disown | wait | suspend | kill | eval | '%'*) return 1 ;;
        esac
        ;;
    esac
  done
  [[ -n $name && $redirect == 0 ]] || return 1
  name=${name:t}
  REPLY=command
  [[ $name == [A-Za-z0-9._+-]## ]] && REPLY=${name[1,64]}
  return 0
}

# A job number can be reused, and its current/previous marker can change.
# Retain the process IDs of suspended jobs as well as their job numbers.
_rex_status_slow_suspended_jobs() {
  local job state
  for job state in "${(@kv)jobstates}"; do
    [[ $state == suspended:* ]] || continue
    state=${state#*:*:}
    suspended_jobs[$job]=${state//=[^:]#/}
  done
}

_rex_status_slow_preexec() {
  emulate -L zsh
  setopt extendedglob
  _rex_status_slow_started=
  _rex_status_slow_wrapped=0
  _rex_status_slow_enabled || return 0
  local REPLY
  _rex_status_slow_classify "$3" || return 0
  local -A suspended_jobs
  _rex_status_slow_suspended_jobs
  _rex_status_slow_previous_jobs=( "${(@kv)suspended_jobs}" )
  _rex_status_slow_name=$REPLY
  _rex_status_slow_started=$EPOCHREALTIME
  return 0
}

_rex_status_slow_over_threshold() {
  local -F start=$1 end=$2
  (( end - start > 5.0 ))
}

_rex_status_slow_precmd() {
  local -i status_code=$?
  emulate -L zsh
  setopt extendedglob
  local end=$EPOCHREALTIME start=$_rex_status_slow_started
  _rex_status_slow_started=
  [[ -n $start && $_rex_status_slow_wrapped == 0 ]] || return 0
  _rex_status_slow_enabled && _rex_status_slow_over_threshold "$start" "$end" || return 0

  if (( status_code >= 128 )); then
    case ${signals[status_code - 127]} in
      STOP | TSTP | TTIN | TTOU)
        local -A suspended_jobs
        local job pids
        _rex_status_slow_suspended_jobs
        for job pids in "${(@kv)suspended_jobs}"; do
          [[ ${_rex_status_slow_previous_jobs[$job]-} == "$pids" ]] || return 0
        done
        ;;
    esac
  fi

  local state=done message
  printf -v message '%s finished in %.2fs' "$_rex_status_slow_name" "$(( end - start ))"
  if (( status_code )); then
    state=error
    message+=" (exit $status_code)"
  fi
  command bellwether emit "$state" --app shell --id shell/last --msg "$message" >/dev/null 2>&1 || :
  return 0
}

if [[ -o interactive ]] && _rex_status_slow_enabled &&
  zmodload zsh/datetime 2>/dev/null && zmodload zsh/parameter 2>/dev/null; then
  typeset -g _rex_status_slow_started _rex_status_slow_wrapped _rex_status_slow_name
  typeset -gA _rex_status_slow_previous_jobs
  typeset -ga preexec_functions precmd_functions
  [[ -n ${preexec_functions[(re)_rex_status_slow_preexec]} ]] || preexec_functions+=(_rex_status_slow_preexec)
  [[ -n ${precmd_functions[(re)_rex_status_slow_precmd]} ]] || precmd_functions+=(_rex_status_slow_precmd)
fi

# Names are validated; an existing function of the same name is kept (source this file BEFORE
# lazy-loaders). Assigning through $functions needs no eval and no alias expansion.
if [[ ${REX_STATUS-} != 0 ]]; then
  () {
    local IFS=$' \t\n'
    for _rex_status_c in ${=REX_STATUS_COMMANDS}; do
      if [[ -z $_rex_status_c || $_rex_status_c == (.|..) || $_rex_status_c == *[^A-Za-z0-9._+-]* ]]; then
        print -u2 "rex-status: ignoring invalid command name '$_rex_status_c'"
        continue
      fi
      if (( ${+functions[$_rex_status_c]} )); then
        [[ -o interactive ]] && print -u2 "rex-status: '$_rex_status_c' is already a function, not wrapping it"
        continue
      fi
      functions[$_rex_status_c]="_rex_status_run $_rex_status_c \"\$@\""
    done
  }
  unset _rex_status_c
fi
