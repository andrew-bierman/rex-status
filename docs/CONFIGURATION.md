# Configuration and PATH shims

## Configuration

| Variable | Where | Effect |
| --- | --- | --- |
| `REX_STATUS_COMMANDS` | before sourcing or installing shims | Space-separated replacement allowlist. Default commands retain their subcommand rules |
| `REX_STATUS=0` | before sourcing | Define no functions |
| `REX_STATUS=0` or `BELLWETHER=0` | per command | Skip wrapping for that command |
| `REX_STATUS_CI_WAIT_GRACE` | per `ci-wait` command | Longest wait, in whole seconds, for CI to start on a commit you just pushed. Default 30. `0` disables the wait |
| `~/.config/bellwether/presets.toml` | file | Progress and prompt patterns. Copy of `presets/presets.toml` |

The default Bash and shim allowlist lives in `shell/rex-status-policy.bash`.

## Commands and flags

| What | Effect |
| --- | --- |
| `make pytest npm pnpm bun docker terraform nix git cargo` | Wrapped, but only long-running subcommands (`git push` yes, `git log` no, `docker build` yes, `docker ps` no, `npm run build` yes, `npm run dev` no) |
| `bin/ci-wait` | Newest workflow run of this branch, with completed-job progress on `ci/<workflow>` and individual job records in Rex |
| `bin/ci-wait run <run-id> -R OWNER/REPO` | Watch a specific workflow run with the same job reporting |
| `bin/ci-wait pr` | Checks of this branch's PR, reported as `ci/pr-<N>` |
| `BELLWETHER=0 make` | Run one command unwrapped (bellwether's own switch). `REX_STATUS=0` does the same |
| `make \| tee log`, `make 2>err.log` | Not wrapped. Wrapping only happens when stdin, stdout and stderr are all terminals |
| `REX_STATUS_COMMANDS="make pytest"` | Set before sourcing to change the allowlist. Names must match `[A-Za-z0-9._+-]+` |

Presets add progress or prompt detection for pytest, make (`[ NN%]`), npm/npx, pnpm, bun, terraform/tofu, docker and nix.

## Opt in to PATH shims

Use shims for Rex terminal jobs started by editors, recipes, or scripts that inherit your PATH. From a Bash shell with Bellwether and make available, install the links and prepend the printed `bin` directory for this shell and its children. The installer defaults to `${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims`.

```bash
path_before_shims=$PATH
shim_bin=$("$HOME/.local/share/rex-status/shell/install-shims.sh") &&
  export PATH="$shim_bin:$PATH"
bash --noprofile --norc -p -c 'type -a make'
```

The first path printed should be the rex-status link. The next applicable executable is the one the shim runs. Keep your usual version-manager directory in its existing position relative to other tool directories.

To refresh the installed allowlist, install into a new destination and swap the PATH entry:

```bash
shim_next=$(REX_STATUS_COMMANDS="make pytest" \
  "$HOME/.local/share/rex-status/shell/install-shims.sh" \
  "${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims-next") &&
  export PATH="$shim_next:$path_before_shims"
```

Roll back with `export PATH="$shim_bin:$path_before_shims"` or restore `export PATH="$path_before_shims"`.

## Watch a GitHub Actions run in Rex

```sh
bin/ci-wait run 4242 -R OWNER/REPO
```

- The workflow record `ci/<workflow>` shows the completed/total job count and its percentage rounded down.
- Job records use `ci/<workflow>/<job-id>` (up to 48 jobs in numeric ID order) and are cleared when the watch exits.
- Python 3 enables job reporting; workflow watching and aggregate status still work without it. `bin/ci-wait pr` reports a single aggregate record, `ci/pr-<N>`.
- `git push && bin/ci-wait` waits up to `REX_STATUS_CI_WAIT_GRACE` seconds until the pushed commit has a run, then watches the branch's newest run. `bin/ci-wait pr` waits for the PR to show that commit with at least one check. If nothing appears, for example because path filters skip CI, `ci-wait` says so on stderr and watches the branch's newest run or the PR's current checks.
- That wait applies only when HEAD equals its upstream branch on a remote. It is skipped with a run ID, PR number, `-R` or `GH_REPO`, and when the branch has no upstream, tracks a local branch or has unpushed commits. `ci-wait` then watches the branch's newest run or the PR's current checks at once.
- The wait never changes which run is watched. In a checkout that has not fetched newer commits of its branch, HEAD already has a run, so `ci-wait` does not wait and watches the newest run, as before.
