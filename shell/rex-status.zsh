# rex-status for zsh. Source this from your own rc file (shell/install.sh prints the line).
# Same behaviour as rex-status.bash; see that file for the full description.
# Tested with zsh 5.8 (static build from romkatv/zsh-bin via mise) in tests/shell.sh.
#
# Opt out for one command:  BELLWETHER=0 make test     (or REX_STATUS=0)
# Change the allowlist:     REX_STATUS_COMMANDS="make pytest" before sourcing.

: "${REX_STATUS_COMMANDS:=pytest py.test make npm pnpm bun docker terraform nix git cargo}"

_rex_status_takes_value() {
  case "$1:$2" in
    git:-C | git:-c | docker:-H | docker:--host | docker:--context | docker:-c | docker:--config | docker:--log-level | docker:-l) return 0 ;;
  esac
  return 1
}

_rex_status_wants() {
  emulate -L zsh
  local cmd=$1 a sub= sub2= skip=0 n=0
  shift
  for a in "$@"; do
    if [[ $skip == 1 ]]; then skip=0; continue; fi
    case $a in
      --) break ;;
      -*)
        if _rex_status_takes_value "$cmd" "$a"; then skip=1; fi
        continue
        ;;
    esac
    n=$((n + 1))
    if [[ $n == 1 ]]; then sub=$a; else sub2=$a; break; fi
  done
  case $cmd in
    pytest | py.test | make) return 0 ;;
    npm | pnpm | bun)
      case $sub in
        install | i | ci | add | test | t | build) return 0 ;;
        run | run-script) case $sub2 in build | test | lint | typecheck | check | compile) return 0 ;; esac ;;
      esac
      ;;
    docker)
      case $sub in
        build | pull | push) return 0 ;;
        buildx) [[ $sub2 == build ]] && return 0 ;;
      esac
      ;;
    terraform) case $sub in apply | plan | init | destroy) return 0 ;; esac ;;
    nix) case $sub in build | flake) return 0 ;; esac ;;
    git) case $sub in push | pull | fetch | clone) return 0 ;; esac ;;
    cargo) case $sub in build | b | test | t | check | c | clippy | install | doc | bench) return 0 ;; esac ;;
    *) return 0 ;;
  esac
  return 1
}

# Wrap only when stdin, stdout and stderr are all terminals and bellwether actually runs
# (a mise shim with no active version exists on PATH but exits 1). See rex-status.bash.
_rex_status_run() {
  local cmd=$1 target resolved policy fresh
  shift
  target=$(builtin whence -p -- "$cmd" && printf '.') || target=
  target=${target%$'\n.'}
  if [[ -n $target && $target != */* ]]; then target=./$target; fi
  if [[ -L $target && -x $target ]]; then resolved=${target:A}; fi
  if [[ $resolved == */libexec/rex-status-shim.bash &&
        -f ${resolved:h}/rex-status-policy.bash && -d ${resolved:h}/../bin ]]; then
    if [[ -o posixbuiltins ]] && (( $+builtins[$cmd] )); then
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
  if [[ ${BELLWETHER-} == 0 || ${REX_STATUS-} == 0 || ! -t 0 || ! -t 1 || ! -t 2 ]] ||
    ! _rex_status_wants "$cmd" "$@" || ! command bellwether --version >/dev/null 2>&1; then
    command "$cmd" "$@"
    return
  fi
  if [[ -n $target ]] && (( $+commands[$cmd] )); then
    fresh=$(builtin unhash -- "$cmd" 2>/dev/null; builtin whence -p -- "$cmd" && printf '.') || fresh=
    if [[ $target != "${fresh%$'\n.'}" ]]; then
      command bellwether run --pty --msg="$cmd" -- "$target" "$@"
      return
    fi
  fi
  command bellwether run --pty -- "$cmd" "$@"
}

# Names are validated; an existing function of the same name is kept (source this file BEFORE
# lazy-loaders). Assigning through $functions needs no eval and no alias expansion.
if [[ ${REX_STATUS-} != 0 ]]; then
  for _rex_status_c in ${=REX_STATUS_COMMANDS}; do
    if [[ -z $_rex_status_c || $_rex_status_c == *[^A-Za-z0-9._+-]* ]]; then
      print -u2 "rex-status: ignoring invalid command name '$_rex_status_c'"
      continue
    fi
    if (( $+functions[$_rex_status_c] )); then
      [[ -o interactive ]] && print -u2 "rex-status: '$_rex_status_c' is already a function, not wrapping it"
      continue
    fi
    functions[$_rex_status_c]="_rex_status_run $_rex_status_c \"\$@\""
  done
  unset _rex_status_c
fi
