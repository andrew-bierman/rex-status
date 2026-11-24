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

: "${REX_STATUS_COMMANDS:=pytest py.test make npm pnpm bun docker terraform nix git cargo}"

# Does this option take a separate value for this command? (so it is not mistaken
# for the subcommand: `git -C dir push`, `docker -H host build`)
_rex_status_takes_value() {
  case "$1:$2" in
    git:-C | git:-c | docker:-H | docker:--host | docker:--context | docker:-c | docker:--config | docker:--log-level | docker:-l) return 0 ;;
  esac
  return 1
}

# Should this invocation be wrapped? Only the long-running subcommands are;
# `git log`, `npm config get`, `docker ps` and friends run untouched.
_rex_status_wants() {
  local cmd=$1 a sub= sub2= skip=0 n=0
  shift
  for a in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case $a in
      --) break ;;
      -*)
        if _rex_status_takes_value "$cmd" "$a"; then skip=1; fi
        continue
        ;;
    esac
    n=$((n + 1))
    if [ "$n" = 1 ]; then sub=$a; else sub2=$a; break; fi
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
        buildx) [ "$sub2" = build ] && return 0 ;;
      esac
      ;;
    terraform) case $sub in apply | plan | init | destroy) return 0 ;; esac ;;
    nix) case $sub in build | flake) return 0 ;; esac ;;
    git) case $sub in push | pull | fetch | clone) return 0 ;; esac ;;
    cargo) case $sub in build | b | test | t | check | c | clippy | install | doc | bench) return 0 ;; esac ;;
    *) return 0 ;; # a command added through REX_STATUS_COMMANDS: wrap every call
  esac
  return 1
}

# Wrap only when stdin, stdout AND stderr are all terminals: `bellwether run --pty` gives the
# child a fresh pty for all three, so `make 2>err.log` or `tool </dev/null` would otherwise
# change behaviour. bellwether must also actually work here: a mise shim for a tool with no
# active version is found by `command -v` but exits 1 without running anything, so probe it.
_rex_status_run() {
  local cmd=$1
  shift
  if [ "${BELLWETHER-}" = 0 ] || [ "${REX_STATUS-}" = 0 ] || [ ! -t 0 ] || [ ! -t 1 ] || [ ! -t 2 ] ||
    ! _rex_status_wants "$cmd" "$@" || ! command bellwether --version >/dev/null 2>&1; then
    command "$cmd" "$@"
    return
  fi
  # bellwether looks up $cmd on PATH itself, so this cannot recurse into the function.
  command bellwether run --pty -- "$cmd" "$@"
}

# Define one wrapper per name. Names are validated (they go through eval), and a name that
# already has a function is skipped so a lazy-loader such as `npm()` is not overwritten:
# source this file BEFORE such loaders. The `function NAME` form is not alias-expanded, so an
# existing `alias make='make -j4'` neither breaks the definition nor is lost (it expands to
# the wrapper).
if [ "${REX_STATUS-}" != 0 ]; then
  for _rex_status_c in $REX_STATUS_COMMANDS; do
    case $_rex_status_c in
      *[!A-Za-z0-9._+-]* | '')
        echo "rex-status: ignoring invalid command name '$_rex_status_c'" >&2
        continue
        ;;
    esac
    if declare -F -- "$_rex_status_c" >/dev/null 2>&1; then
      case $- in *i*) echo "rex-status: '$_rex_status_c' is already a function, not wrapping it" >&2 ;; esac
      continue
    fi
    eval "function ${_rex_status_c} { _rex_status_run ${_rex_status_c} \"\$@\"; }"
  done
  unset _rex_status_c
fi
