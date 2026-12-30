# rex-status for fish. Source this from your own config.fish (shell/install.sh prints the line).
# Same behaviour as rex-status.bash; see that file for the full description.
#
# Opt out for one command:  BELLWETHER=0 make test     (or REX_STATUS=0)
# Change the allowlist:     set -g REX_STATUS_COMMANDS make pytest   (before sourcing)

# Unset or empty means the default list, as in bash and zsh.
string length -q -- $REX_STATUS_COMMANDS; or set -g REX_STATUS_COMMANDS pytest py.test make npm pnpm bun docker terraform nix git cargo

function _rex_status_takes_value
    switch "$argv[1]:$argv[2]"
        case 'git:-C' 'git:-c' 'git:--git-dir' 'git:--work-tree' 'git:--namespace' 'git:--config-env' 'git:--attr-source'
            return 0
        case 'docker:-H' 'docker:--host' 'docker:--context' 'docker:-c' 'docker:--config' 'docker:--log-level' 'docker:-l' 'docker:--tlscacert' 'docker:--tlscert' 'docker:--tlskey' 'docker:--builder'
            return 0
        case 'npm:--prefix' 'npm:-C' 'npm:-w' 'npm:--workspace' 'npm:--registry' 'npm:--loglevel' 'npm:--cache' 'npm:--userconfig' 'npm:--globalconfig'
            return 0
        case 'npm:--script-shell' 'npm:--omit' 'npm:--include' 'npm:--tag' 'npm:--node-options' 'npm:--otp'
            return 0
        case 'pnpm:--filter' 'pnpm:--filter-prod' 'pnpm:-F' 'pnpm:-C' 'pnpm:--dir' 'pnpm:--loglevel' 'pnpm:--reporter' 'pnpm:--registry' 'pnpm:--store-dir'
            return 0
        case 'pnpm:--lockfile-dir' 'pnpm:--modules-dir' 'pnpm:--virtual-store-dir' 'pnpm:--network-concurrency' 'pnpm:--child-concurrency'
            return 0
        case 'pnpm:--node-linker' 'pnpm:--package-import-method'
            return 0
        case 'bun:--cwd' 'bun:--filter' 'bun:-F'
            return 0
        case 'cargo:--color' 'cargo:--config' 'cargo:-Z' 'cargo:-C' 'cargo:--manifest-path' 'cargo:--target-dir'
            return 0
        case 'go:-C'
            return 0
        case 'uv:--directory' 'uv:--project' 'uv:--python' 'uv:-p' 'uv:--cache-dir' 'uv:--config-file' 'uv:--color' 'uv:--index' 'uv:--default-index' 'uv:-i' 'uv:--extra-index-url'
            return 0
        case 'nix:--option' 'nix:--experimental-features' 'nix:--extra-experimental-features' 'nix:--log-format' 'nix:--store' 'nix:--system'
            return 0
        case 'nix:-j' 'nix:--max-jobs' 'nix:--cores' 'nix:--builders' 'nix:--access-tokens' 'nix:--substituters' 'nix:--extra-substituters'
            return 0
        case 'nix:--trusted-public-keys' 'nix:--extra-trusted-public-keys'
            return 0
    end
    return 1
end

function _rex_status_wants
    set -l cmd $argv[1]
    switch $cmd
        case npm pnpm bun docker terraform tofu nix git cargo go uv
        case '*'
            return 0
    end
    set -e argv[1]
    set -l sub ''
    set -l sub2 ''
    set -l skip 0
    set -l n 0
    for a in $argv
        if test $skip -gt 0
            set skip (math $skip - 1)
            continue
        end
        if test "$a" = --
            break
        end
        if string match -q -- '-*' $a
            if _rex_status_takes_value $cmd $a
                set skip 1
            end
            # nix --option NAME VALUE
            if test "$cmd:$a" = nix:--option
                set skip 2
            end
            continue
        end
        # cargo +nightly build
        if test $cmd = cargo; and test $n = 0; and string match -q -- '+*' $a
            continue
        end
        set n (math $n + 1)
        if test $n = 1
            set sub $a
        else
            set sub2 $a
            break
        end
    end
    switch $cmd
        case pytest py.test make gmake ninja ninja-build
            return 0
        case npm pnpm bun
            switch $sub
                case install i ci add update up upgrade test t build publish pack
                    return 0
                case run run-script
                    switch $sub2
                        case build test lint typecheck check compile e2e verify bench
                            return 0
                    end
            end
        case docker
            switch $sub
                case build pull push
                    return 0
                case buildx
                    contains -- $sub2 build bake; and return 0
                case compose
                    contains -- $sub2 build pull push; and return 0
            end
        case terraform tofu
            contains -- $sub apply plan init destroy refresh import; and return 0
        case nix
            contains -- $sub build flake; and return 0
        case git
            switch $sub
                case push pull fetch clone gc repack
                    return 0
                case submodule
                    test "$sub2" = update; and return 0
            end
        case cargo
            contains -- $sub build b test t check c clippy install doc bench nextest fetch publish update; and return 0
        case go
            switch $sub
                case build test install get generate vet
                    return 0
                case mod
                    contains -- $sub2 download tidy vendor; and return 0
            end
        case uv
            contains -- $sub sync lock build publish pip run; and return 0
        case '*'
            return 0
    end
    return 1
end

function _rex_status_has_bellwether
    set -l cur_path (builtin string join : -- $PATH)
    if test -n "$_rex_status_bw_verified"
        and test "$cur_path" = "$_rex_status_bw_path_env"
        and test -f "$_rex_status_bw_verified"
        and test -x "$_rex_status_bw_verified"
        return 0
    end
    set -l bw_path (command -s -- bellwether | builtin string collect)
    test -n "$bw_path"; or return 1
    if test "$bw_path" = "$_rex_status_bw_verified"; and test -f "$bw_path"; and test -x "$bw_path"
        set -g _rex_status_bw_path_env "$cur_path"
        return 0
    end
    if not command "$bw_path" --version >/dev/null 2>&1
        set -g _rex_status_bw_verified ''
        set -g _rex_status_bw_path_env ''
        return 1
    end
    set -l resolved_bw (builtin path resolve -- "$bw_path" | builtin string collect)
    if not builtin string match -q -- '*/shims/*' "$bw_path"
        and not builtin string match -q -- '*/shims/*' "$resolved_bw"
        set -g _rex_status_bw_verified "$bw_path"
        set -g _rex_status_bw_path_env "$cur_path"
    end
    return 0
end

# Wrap only when stdin, stdout and stderr are all terminals and bellwether actually runs
# (a mise shim with no active version exists on PATH but exits 1). See rex-status.bash.
function _rex_status_run
    set -l cmd $argv[1]
    set -e argv[1]
    if test "$cmd" = bellwether; or not isatty stdin; or not isatty stdout; or not isatty stderr
        command $cmd $argv
        return $status
    end
    set -l target (command -s -- "$cmd" | builtin string collect)
    if test -L "$target"; and test -x "$target"
        set -l resolved (builtin path resolve -- "$target" | builtin string collect)
        set -l directory (builtin path dirname -- "$resolved" | builtin string collect)
        if builtin string match -q -- '*/libexec/rex-status-shim.bash' "$resolved"
            and test -f "$directory/rex-status-policy.bash"
            and test -d "$directory/../bin"
            set -l policy skip
            if test "$REX_STATUS" != 0; and test "$BELLWETHER" != 0
                and _rex_status_wants $cmd $argv
                set policy allow
            end
            _REX_STATUS_SHIM_POLICY=$policy command "$target" $argv
            return $status
        end
    end
    if test "$BELLWETHER" = 0; or test "$REX_STATUS" = 0
        or not _rex_status_wants $cmd $argv
        or not _rex_status_has_bellwether
        command $cmd $argv
        return $status
    end
    command bellwether run --pty -- $cmd $argv
    return $status
end

# Names are validated; an existing function or alias of the same name is kept (source this
# file BEFORE lazy-loaders).
if test "$REX_STATUS" != 0
    # An inherited environment variable is one whitespace-separated element; a fish list is many.
    for c in (string match -ra '\S+' -- $REX_STATUS_COMMANDS)
        if contains -- $c . ..; or not string match -qr '^[A-Za-z0-9._+-]+$' -- $c
            echo "rex-status: ignoring invalid command name '$c'" >&2
            continue
        end
        if functions -q -- $c
            status is-interactive; and echo "rex-status: '$c' is already a function, not wrapping it" >&2
            continue
        end
        function $c --wraps $c --inherit-variable c
            _rex_status_run $c $argv
        end
    end
end
