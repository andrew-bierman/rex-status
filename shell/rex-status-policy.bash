# Shared command names and subcommand policy for the Bash wrappers and PATH shims.

_rex_status_default_commands='pytest py.test make npm pnpm bun docker terraform nix git cargo'

_rex_status_valid_command_name() {
  local LC_ALL=C
  case $1 in
    '' | . | .. | *[!A-Za-z0-9._+-]*) return 1 ;;
  esac
}

# Does this option take a separate value for this command? (so it is not mistaken
# for the subcommand: `git -C dir push`, `docker -H host build`, `pnpm --filter web build`)
_rex_status_takes_value() {
  case "$1:$2" in
    git:-C | git:-c | git:--git-dir | git:--work-tree | git:--namespace) return 0 ;;
    docker:-H | docker:--host | docker:--context | docker:-c | docker:--config | docker:--log-level | docker:-l) return 0 ;;
    npm:--prefix | npm:-w | npm:--workspace | pnpm:--filter | pnpm:-F | pnpm:-C | pnpm:--dir | bun:--cwd | bun:--filter) return 0 ;;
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
      +*) if [ "$cmd" = cargo ] && [ "$n" = 0 ]; then continue; fi ;; # cargo +nightly build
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
    terraform | tofu) case $sub in apply | plan | init | destroy) return 0 ;; esac ;;
    nix) case $sub in build | flake) return 0 ;; esac ;;
    git) case $sub in push | pull | fetch | clone) return 0 ;; esac ;;
    cargo) case $sub in build | b | test | t | check | c | clippy | install | doc | bench) return 0 ;; esac ;;
    *) return 0 ;; # a command added through REX_STATUS_COMMANDS: wrap every call
  esac
  return 1
}
