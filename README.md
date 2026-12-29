# rex-status

Long-running dev tools show their state in your Rex tab: a spinner while `make`, `pytest`, `npm` or `terraform` runs, a percent when the tool prints one, and a done or error mark when it ends. Output and exit codes don't change.

Rex can show a program's state in the tab header, but only if the program reports it, and most tools don't. [bellwether](https://github.com/bscott/bellwether) wraps a command and reports for it. `rex-status` sets that up for the tools you already run, so you never type `bellwether run`.

## Install

Needs Rex `1.0.1+`, [bellwether](https://github.com/bscott/bellwether), and `bash`, `zsh`, or `fish`.

### With Amber (recommended)

Add `rex-status` to `~/.config/rex/init.lua` (`main = "rex_status"` is required):

```lua
local amber = dofile(os.getenv("HOME") .. "/.local/share/rex/amber/amber.lua")

amber.setup({
  plugins = {
    {
      "andrew-bierman/rex-status",
      main = "rex_status",
      version = "^0.3.0",
      build = 'mkdir -p "$AMBER_PREFIX/bin" && install -m 755 bin/ci-wait bin/ci-wait-jobs bin/rex-omni bin/rex-pigeon-status "$AMBER_PREFIX/bin/"',
    },
  },
})
```

If you installed Amber with Homebrew, replace the `dofile` path with the path printed by `brew info amber-rex` (for example `/opt/homebrew/opt/amber-rex/libexec/amber.lua`). If your `init.lua` already loads `amber` earlier, omit the `local amber = ...` line.

Then reload Rex and install:

```sh
rex config reload
amber install andrew-bierman/rex-status
rex config check
mise use -g "github:bscott/bellwether@0.1.2"
```

<details>
<summary>Alternative: manual install without Amber</summary>

```sh
mise use -g "github:bscott/bellwether@0.1.2"
git clone https://github.com/andrew-bierman/rex-status ~/.local/share/rex-status
~/.local/share/rex-status/shell/install.sh   # prints the setup steps, edits nothing
```

Add the printed `source` line to your shell's startup file and open a new shell.

</details>

## Try it

In a Rex tab, in a shell that sourced the snippet:

```sh
mkdir -p ~/.cache/rex-status-demo && cd ~/.cache/rex-status-demo
printf 'test:\n\t@for i in 1 2 3; do echo "[ $$((i*30))%%] step $$i"; sleep 1; done\n' > Makefile
make test          # tab: working, 30%, 60%, 90%, done
```

What Rex receives for a wrapped `make` (recorded from a real Rex server, see `tests/golden/success.txt`):

```
state    progress  app   msg
working  -         make  make ok
working  25        make  make ok
working  50        make  make ok
working  75        make  make ok
working  100       make  make ok
done     -         make  Finished in <T>
```

## Also in the box

- `rex-status-doctor`: says why nothing shows in the tab. Run `~/.local/share/rex-status/bin/rex-status-doctor` (Amber: see [Troubleshooting](docs/TROUBLESHOOTING.md))
- `ci-wait` / `ci-wait-jobs`: watch GitHub Actions runs and individual job statuses from a Rex tab
- `rex-omni` / `rex-pigeon-status`: Omnigent and content-free Pigeon status integrations
- `lua/rex_status/triage.lua`: attention triage, away-note tracking, and TOCTOU-safe dispatch
- Presets for common tools in `presets/presets.toml`

## Docs

- Configuration, allowlist, PATH shims, and `ci-wait`: [docs/CONFIGURATION.md](docs/CONFIGURATION.md)
- Nothing shows in the tab, and the Zsh slow command hook: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)
- Omnigent and Pigeon integrations: [docs/INTEGRATIONS.md](docs/INTEGRATIONS.md)
- Verification matrix and limitations: [docs/LIMITATIONS.md](docs/LIMITATIONS.md)
- Design notes: [docs/DESIGN.md](docs/DESIGN.md)
- Tests: [CONTRIBUTING.md](CONTRIBUTING.md)

## License

GPL-3.0-only. See [LICENSE](LICENSE).
