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

On pull requests and pushes to `main`, Release checks run the hygiene, fake GitHub and loopback HTTP suites, then [scripts/e2e](scripts/e2e): the Amber checks and the golden harness against a disposable Rex server. The shell wrapper and preset suites (`mise run test:shell`, `mise run test:presets`) run only on your machine.

# Releasing

Nobody edits a version number. When a merge to `main` contains a fix or a feature and Release checks pass on that commit, [version.yml](.github/workflows/version.yml) tags the next version and starts [release.yml](.github/workflows/release.yml), which publishes the GitHub release. So merge only what is ready to ship.

- A feature or a breaking change raises the minor number, and any other change that ships raises the patch. Merges with only docs, tests or CI commits release nothing. The commit subjects decide: see the [table](https://github.com/andrew-bierman/.github#versionyml).
- `M.version` in [lua/rex_status/init.lua](lua/rex_status/init.lua) reads `0.0.0` on branches, and the real number in the tag. A copy that reports `0.0.0` was installed from a branch.
- To choose the next number yourself, raise `start` in [version.json](.github/version.json) in a PR.
- Below 1.0, an Amber range such as `^0.2.0` picks up fixes in 0.2.x but not 0.3.0. After a minor release, raise the range in the README.
