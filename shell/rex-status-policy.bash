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
# `nix --option NAME VALUE` takes two; _rex_status_wants handles the second.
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

# Should this invocation be wrapped? Only the long-running subcommands are;
# `git log`, `npm config get`, `docker ps` and friends run untouched.
_rex_status_wants() {
  local cmd=$1 a sub= sub2= skip=0 n=0
  case $cmd in
    npm | pnpm | bun | docker | terraform | tofu | nix | git | cargo | go | uv) ;;
    *) return 0 ;; # make/pytest/ninja and custom commands wrap regardless of args
  esac
  shift
  for a in "$@"; do
    if [ "$skip" -gt 0 ]; then skip=$((skip - 1)); continue; fi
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
    if [ "$n" = 1 ]; then sub=$a; else sub2=$a; break; fi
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
        buildx) case $sub2 in build | bake) return 0 ;; esac ;;
        compose) case $sub2 in build | pull | push) return 0 ;; esac ;;
      esac
      ;;
    terraform | tofu) case $sub in apply | plan | init | destroy | refresh | import) return 0 ;; esac ;;
    nix) case $sub in build | flake) return 0 ;; esac ;;
    git)
      case $sub in
        push | pull | fetch | clone | gc | repack) return 0 ;;
        submodule) [ "$sub2" = update ] && return 0 ;;
      esac
      ;;
    cargo) case $sub in build | b | test | t | check | c | clippy | install | doc | bench | nextest | fetch | publish | update) return 0 ;; esac ;;
    go)
      case $sub in
        build | test | install | get | generate | vet) return 0 ;;
        mod) case $sub2 in download | tidy | vendor) return 0 ;; esac ;;
      esac
      ;;
    uv) case $sub in sync | lock | build | publish | pip | run) return 0 ;; esac ;;
    *) return 0 ;; # a command added through REX_STATUS_COMMANDS: wrap every call
  esac
  return 1
}
