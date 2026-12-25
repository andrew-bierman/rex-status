# rex-status for fish. Source this from your own config.fish (shell/install.sh prints the line).
# Same behaviour as rex-status.bash; see that file for the full description.
#
# Opt out for one command:  BELLWETHER=0 make test     (or REX_STATUS=0)
# Change the allowlist:     set -g REX_STATUS_COMMANDS make pytest   (before sourcing)

set -q REX_STATUS_COMMANDS; or set -g REX_STATUS_COMMANDS pytest py.test make npm pnpm bun docker terraform nix git cargo

function _rex_status_takes_value
    switch "$argv[1]:$argv[2]"
        case 'git:-C' 'git:-c' 'git:--git-dir' 'git:--work-tree' 'git:--namespace'
            return 0
        case 'docker:-H' 'docker:--host' 'docker:--context' 'docker:-c' 'docker:--config' 'docker:--log-level' 'docker:-l'
            return 0
        case 'npm:--prefix' 'npm:-w' 'npm:--workspace' 'pnpm:--filter' 'pnpm:-F' 'pnpm:-C' 'pnpm:--dir' 'bun:--cwd' 'bun:--filter'
            return 0
    end
    return 1
end

function _rex_status_wants
    set -l cmd $argv[1]
    set -e argv[1]
    set -l sub ''
    set -l sub2 ''
    set -l skip 0
    set -l n 0
    for a in $argv
        if test $skip = 1
            set skip 0
            continue
        end
        if test "$a" = --
            break
        end
        if string match -q -- '-*' $a
            if _rex_status_takes_value $cmd $a
                set skip 1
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
        case pytest py.test make
            return 0
        case npm pnpm bun
            switch $sub
                case install i ci add test t build
                    return 0
                case run run-script
                    switch $sub2
                        case build test lint typecheck check compile
                            return 0
                    end
            end
        case docker
            switch $sub
                case build pull push
                    return 0
                case buildx
                    test "$sub2" = build; and return 0
            end
        case terraform tofu
            contains -- $sub apply plan init destroy; and return 0
        case nix
            contains -- $sub build flake; and return 0
        case git
            contains -- $sub push pull fetch clone; and return 0
        case cargo
            contains -- $sub build b test t check c clippy install doc bench; and return 0
        case '*'
            return 0
    end
    return 1
end

# Wrap only when stdin, stdout and stderr are all terminals and bellwether actually runs
# (a mise shim with no active version exists on PATH but exits 1). See rex-status.bash.
function _rex_status_run
    set -l cmd $argv[1]
    set -e argv[1]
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
        or not isatty stdin; or not isatty stdout; or not isatty stderr
        or not _rex_status_wants $cmd $argv
        or not command bellwether --version >/dev/null 2>&1
        command $cmd $argv
        return $status
    end
    command bellwether run --pty -- $cmd $argv
    return $status
end

# Names are validated; an existing function or alias of the same name is kept (source this
# file BEFORE lazy-loaders).
if test "$REX_STATUS" != 0
    # An inherited environment variable is one space-separated element; a fish list is many.
    for c in (string split -n ' ' -- $REX_STATUS_COMMANDS)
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
