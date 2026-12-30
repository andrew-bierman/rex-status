#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TMPBASE="${TMPDIR:-$HOME/.cache/rex-e2e}"
mkdir -p "$TMPBASE"
WORK=$(mktemp -d "$TMPBASE/amber-compat.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT

TMP_INIT="$WORK/init.lua"
cat > "$TMP_INIT" <<EOF
local plugin = { path = "$ROOT", main = "rex_status", opts = {} }
package.path = plugin.path .. "/lua/?.lua;" .. plugin.path .. "/lua/?/init.lua;" .. package.path

local mod = require(plugin.main)
assert(type(mod) == "table" and type(mod.setup) == "function", "missing setup(opts, ctx)")
assert(tostring(mod.version):match("^%d+%.%d+%.%d+$"), "unexpected version: " .. tostring(mod.version))

local ctx = { name = "andrew-bierman/rex-status", dir = plugin.path .. "///", module_dir = plugin.path .. "///" }
local info = mod.setup(plugin.opts, ctx)
assert(type(info) == "table" and info.plugin_dir == plugin.path, "ctx.module_dir trailing slashes not normalized")
EOF

for run in 1 2; do
  REPORT="$WORK/check-$run.json"
  rex config check "$TMP_INIT" --json > "$REPORT"

  python3 -I - "$REPORT" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)

assert data.get("exists") is True, f"expected exists=true, got {data.get('exists')}"
diags = data.get("diagnostics") or []
assert diags == [], f"unexpected diagnostics: {diags}"

actions = data.get("actions") or []
by_name = {a.get("name"): a for a in actions}
for expected in (
    "rex_status_info",
    "rex_status_shims_info",
    "rex_status_triage",
    "rex_status_reply",
    "rex_status_choose",
):
    assert expected in by_name, f"missing {expected} in {list(by_name)}"

for name, action in by_name.items():
    assert isinstance(action.get("title"), str) and action["title"].strip(), f"{name}: missing title"
    assert isinstance(action.get("description"), str) and action["description"].strip(), f"{name}: missing description"
    args = action.get("args") or {}
    props = args.get("properties") or {}
    assert isinstance(props, dict) and len(props) > 0, f"{name}: missing typed args"
    for arg_name, schema in props.items():
        assert isinstance(schema, dict) and isinstance(schema.get("type"), str) and schema["type"], (
            f"{name}.{arg_name}: missing type in {schema}"
        )
PY
done

# Direct Lua unit assertions for rex_status_info and rex_status_shims_info action handlers.
UNIT_INIT="$WORK/unit.lua"
cat > "$UNIT_INIT" <<'EOF'
local root = assert(os.getenv("REX_STATUS_ROOT"), "missing REX_STATUS_ROOT")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local registered = {}
local orig_action = rex.action
rex.action = function(spec)
  registered[spec.name] = spec
  return orig_action(spec)
end
local mod = require("rex_status")
local out = mod.setup({ dir = "/opt/rex's-plugin///" }, nil)
assert(out.plugin_dir == "/opt/rex's-plugin", "expected normalized opts.dir, got " .. tostring(out.plugin_dir))

local zsh_info = registered.rex_status_info.run({}, {})
assert(zsh_info.bin_dir == "/opt/rex's-plugin/bin", "unexpected bin_dir: " .. tostring(zsh_info.bin_dir))
assert(zsh_info.presets_file == "/opt/rex's-plugin/presets/presets.toml", "missing presets_file")
assert(zsh_info.tools and zsh_info.tools.ci_wait == "/opt/rex's-plugin/bin/ci-wait", "missing tools.ci_wait")
assert(zsh_info.rc_file == "${ZDOTDIR:-~}/.zshrc", "unexpected zsh rc_file")
assert(zsh_info.source_line == "source '/opt/rex'\\''s-plugin/shell/rex-status.zsh'", "unexpected zsh quote: " .. tostring(zsh_info.source_line))

local fish_info = registered.rex_status_info.run({}, { shell = "fish" })
assert(fish_info.source_line == "source '/opt/rex\\'s-plugin/shell/rex-status.fish'", "unexpected fish quote: " .. tostring(fish_info.source_line))

local shims_custom = registered.rex_status_shims_info.run({}, { shell = "fish", destination = "/opt/my'shims///" })
assert(shims_custom.shims_dir == "/opt/my'shims", "destination trailing slash not stripped")
assert(shims_custom.bin_dir == "/opt/my'shims/bin", "unexpected shims bin_dir")
assert(shims_custom.path_line == "fish_add_path --prepend '/opt/my\\'shims/bin'", "unexpected fish path_line: " .. tostring(shims_custom.path_line))

local shims_default = registered.rex_status_shims_info.run({}, { shell = "bash" })
assert(shims_default.path_line:find("rex%-status%-shims/bin"), "missing default bash path_line")

local ok_bad_dest = pcall(registered.rex_status_shims_info.run, {}, { destination = "bad\ndest" })
assert(not ok_bad_dest, "expected newline destination rejection")
EOF
REX_STATUS_ROOT="$ROOT" rex config check "$UNIT_INIT" --json > "$WORK/unit-check.json"
python3 -I - "$WORK/unit-check.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
assert data.get("diagnostics") in (None, []), f"unit assertions failed: {data.get('diagnostics')}"
PY

echo "PASS rex-status Amber compatibility check (rex config check idempotent, action metadata verified)"
