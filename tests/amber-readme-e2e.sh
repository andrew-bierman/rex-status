#!/usr/bin/env bash
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/amber-readme-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export TMPDIR=${TMPDIR:-$HOME}
export REX_SERVER="unix://$REX_TEST_SOCKET"

# Install Amber via its official installer into the throwaway $HOME.
# Redirect stdout so [ -t 1 ] is false and the installer runs non-interactively.
curl -fsSL https://raw.githubusercontent.com/rawnly/amber/main/install.sh -o "$HOME/install-amber.sh"
sh "$HOME/install-amber.sh" </dev/null >/dev/null

AMBER_HOME="$HOME/.local/share/rex/amber"
AMBER_BIN="$AMBER_HOME/bin/amber"
test -f "$AMBER_HOME/amber.lua" || { echo "Missing $AMBER_HOME/amber.lua" >&2; exit 1; }
test -x "$AMBER_BIN" || { echo "Missing $AMBER_BIN" >&2; exit 1; }
export PATH="$AMBER_HOME/bin:$PATH"

# Extract the verbatim Lua snippet under "### With Amber (recommended)" from README.md.
python3 -I - "$ROOT/README.md" "$HOME/init.lua" <<'PY'
import re
import sys

readme_path, out_path = sys.argv[1], sys.argv[2]
with open(readme_path, "r", encoding="utf-8") as fh:
    text = fh.read()

section_match = re.search(
    r"^### With Amber \(recommended\)\s*$(.*?)(?=^### |\Z)",
    text,
    flags=re.MULTILINE | re.DOTALL,
)
if not section_match:
    raise SystemExit("Could not find '### With Amber (recommended)' section in README.md")

lua_match = re.search(r"```lua\n(.*?)\n```", section_match.group(1), flags=re.DOTALL)
if not lua_match:
    raise SystemExit("Could not find ```lua code block in '### With Amber (recommended)'")

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(lua_match.group(1) + "\n")
PY

# Ensure both `rex config check` (no args) and the isolated Rex server's --config read $HOME/init.lua.
mkdir -p "$XDG_CONFIG_HOME/rex" "$HOME/.config/rex"
ln -sf "$HOME/init.lua" "$XDG_CONFIG_HOME/rex/init.lua"
ln -sf "$HOME/init.lua" "$HOME/.config/rex/init.lua"

# 1. Config check must succeed with no errors or diagnostics.
check_out=$(rex config check 2>&1) || {
  echo "$check_out" >&2
  exit 1
}
if echo "$check_out" | grep -qE "module amber not found|attempt to index a non-table object\(nil\)"; then
  echo "Unexpected error in rex config check:" >&2
  echo "$check_out" >&2
  exit 1
fi

check_json=$(rex config check --json)
python3 -I - "$check_json" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
assert data.get("exists") is True, f"expected exists=true, got {data.get('exists')}"
diags = data.get("diagnostics") or []
assert diags == [], f"unexpected diagnostics: {diags}"
PY

# 2. Reload config, install plugins via Amber, and verify plugin list + registered actions.
rex config reload
amber install --plain </dev/null

list_out=$(amber list --plain </dev/null)
echo "$list_out"
if echo "$list_out" | grep -q "No plugins declared"; then
  echo "amber list reported 'No plugins declared'" >&2
  exit 1
fi
if ! echo "$list_out" | grep -q "andrew-bierman/rex-status"; then
  echo "amber list did not show andrew-bierman/rex-status" >&2
  exit 1
fi

actions_out=$(rex actions)
if ! echo "$actions_out" | grep -q "rex_status_info"; then
  echo "rex actions did not include rex_status_info:" >&2
  echo "$actions_out" >&2
  exit 1
fi

# 3. Verify the Amber build step installed ci-wait, ci-wait-jobs, and rex-omni.
prefix_dir=""
for candidate in "${XDG_DATA_HOME:-$HOME/.local/share}/rex/plugins/.amber" "$HOME/.local/share/rex/plugins/.amber" "$HOME/.local/share/rex/amber"; do
  if [ -x "$candidate/bin/ci-wait" ]; then
    prefix_dir="$candidate"
    break
  fi
done
if [ -z "$prefix_dir" ]; then
  echo "Build step did not install ci-wait under expected Amber prefix" >&2
  find "$HOME/.local/share" -maxdepth 4 -type f 2>/dev/null >&2 || true
  exit 1
fi
for bin_name in ci-wait ci-wait-jobs rex-omni; do
  test -x "$prefix_dir/bin/$bin_name" || {
    echo "Missing built binary: $prefix_dir/bin/$bin_name" >&2
    exit 1
  }
done

echo "PASS rex-status README Amber E2E (verbatim snippet, real Rex + Amber install)"
