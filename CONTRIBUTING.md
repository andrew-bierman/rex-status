# Tests

Only needed to work on `rex-status`. `mise install` fetches the full test toolchain (terraform, cmake, pnpm, fish, a static zsh, pytest, jq, bellwether), which is large.

```sh
cd ~/.local/share/rex-status
mise trust && mise install
mise run check                           # syntax and hygiene guards, no Rex needed
mise run test                            # everything
REX_STATUS_SKIP_GOLDEN=1 mise run test   # everything except the Rex golden harness
mise run test:rex-omni                   # loopback HTTP fixture tests
mise run test:golden                     # golden harness: starts a disposable Rex server
```

Run `bash tests/golden.sh` with Rex, Python 3.9+, Bellwether 0.1.2 and Zsh on PATH. It starts its own Rex server in a temporary directory with a private Unix socket, empty configuration and restore disabled.

Release checks run the fake GitHub and loopback HTTP suites on pull requests and pushes to main. The live Rex golden check is a separate local gate.

# Releasing

Bump `M.version` in [lua/rex_status/init.lua](lua/rex_status/init.lua) in a PR. After it merges and Release checks pass on `main`, the `release` job tags that commit `vX.Y.Z` and publishes a GitHub release with generated notes. Amber version ranges pick up the new tag, so merge a bump only when `main` is ready to ship.
