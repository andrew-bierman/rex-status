#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  REAL_GH=$(command -v gh || true)
  if [[ "$REAL_GH" == */mise/shims/* ]]; then
    FOUND_GH=$(find "$HOME/.local/share/mise/installs/gh" -maxdepth 4 -type f -name gh 2>/dev/null | head -1 || true)
    if [[ -n "$FOUND_GH" ]]; then
      REAL_GH="$FOUND_GH"
    fi
  fi
  exec python3 -I "$here/isolated-rex.py" bash "$here/rex-pigeon-detectors-e2e.sh" --fixture "$HOME" "$REAL_GH" "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift
REAL_HOME="${1:?missing real home}"
REAL_GH="${2:?missing real gh}"
shift 2
REAL_REX=$(PATH="$REAL_HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" command -v rex)

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="$HOME/detectors-e2e"
mkdir -p "$WORK" "$HOME/.config/rex" "$HOME/.local/bin"
SECRET_FILE="$WORK/signing-secret"
STATE_DIR="$WORK/state"
printf 'pgn_src_detectors_e2e_secret_0123456789\n' > "$SECRET_FILE"
chmod 600 "$SECRET_FILE"

ln -sf "$ROOT/bin/rex-pigeon-status" "$HOME/.local/bin/rex-pigeon-status"

# Build an isolated init.lua from the host's live ~/.config/rex/init.lua (if present).
python3 -I - "$REAL_HOME" "$HOME/.config/rex/init.lua" <<'PY'
import pathlib
import sys

real_home = pathlib.Path(sys.argv[1])
init_lua = pathlib.Path(sys.argv[2])
real_init = real_home / ".config" / "rex" / "init.lua"

if real_init.is_file():
    content = real_init.read_text(encoding="utf-8", errors="replace")
    content = content.replace('os.getenv("HOME")', repr(str(real_home)))
    content = content.replace("os.getenv('HOME')", repr(str(real_home)))
    init_lua.write_text(content, encoding="utf-8")
else:
    init_lua.write_text("-- No host init.lua; clean init.lua\n", encoding="utf-8")
PY

mkdir -p "$WORK/atuin-cfg"
printf 'auto_sync = false\nupdate_check = false\n' > "$WORK/atuin-cfg/config.toml"
export ATUIN_CONFIG_DIR="$WORK/atuin-cfg"

python3 -I - "$ROOT" "$WORK" "$SECRET_FILE" "$STATE_DIR" "$REAL_HOME" "$REAL_REX" "$REAL_GH" <<'PY'
import hashlib
import hmac
import json
import os
import shutil
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

root = Path(sys.argv[1])
work = Path(sys.argv[2])
secret_file = Path(sys.argv[3])
state_dir = Path(sys.argv[4])
real_home = Path(sys.argv[5])
real_rex = sys.argv[6]
real_gh = sys.argv[7]
secret = secret_file.read_text().strip()
bin_path = root / "bin" / "rex-pigeon-status"
deliveries = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        sig = self.headers.get("X-Pigeon-Signature", "")
        expected = "sha256=" + hmac.new(secret.encode(), raw, hashlib.sha256).hexdigest()
        if not hmac.compare_digest(sig, expected):
            self.send_response(401)
            self.end_headers()
            return
        deliveries.append(json.loads(raw.decode()))
        self.send_response(202)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"runId":"run_detectors_e2e","duplicate":false}')


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
thread.start()
url = f"http://127.0.0.1:{server.server_port}/api/sources/proj_test/rex-session-status"
env = dict(os.environ, REX_PIGEON_DISABLE_QUOTAS="1")
# Ensure gh finds its config when HOME is isolated.
gh_cfg = real_home / ".config" / "gh"
if gh_cfg.is_dir():
    env["GH_CONFIG_DIR"] = str(gh_cfg)


def run_emitter(*extra):
    proc = subprocess.run(
        [
            sys.executable,
            "-I",
            str(bin_path),
            "--source-url",
            url,
            "--secret-file",
            str(secret_file),
            "--state-dir",
            str(state_dir),
            "--host",
            "e2e-box",
            "--heartbeat-interval",
            "3600",
            *extra,
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"rex-pigeon-status failed ({proc.returncode}): {proc.stderr}")


try:
    init_lua = Path.home() / ".config" / "rex" / "init.lua"
    bin_dir = Path.home() / ".local" / "bin"

    # 1. Real installed plugins healthy check -> zero rex.plugins.unhealthy events.
    run_emitter(
        "--disable-board-starved",
        "--plugins-check-interval", "0",
        "--plugins-init-lua", str(init_lua),
        "--plugins-bin-dir", str(bin_dir),
        "--plugins-rex-bin", real_rex,
    )
    unhealthy_1 = [d for d in deliveries if d["kind"] == "rex.plugins.unhealthy"]
    assert unhealthy_1 == [], f"Expected healthy plugins, got: {unhealthy_1}"

    # 2. Inject a deliberately broken Lua plugin -> must emit rex.plugins.unhealthy.
    broken_dir = Path.home() / ".config" / "rex" / "plugins" / "rex-broken"
    broken_dir.mkdir(parents=True, exist_ok=True)
    (broken_dir / "init.lua").write_text('error("deliberate plugin boom")\n', encoding="utf-8")
    with init_lua.open("a", encoding="utf-8") as fh:
        fh.write(f'dofile({str(broken_dir / "init.lua")!r})\n')

    run_emitter(
        "--disable-board-starved",
        "--plugins-check-interval", "0",
        "--plugins-reminder-interval", "1800",
        "--plugins-init-lua", str(init_lua),
        "--plugins-bin-dir", str(bin_dir),
        "--plugins-rex-bin", real_rex,
    )
    unhealthy_2 = [d for d in deliveries if d["kind"] == "rex.plugins.unhealthy"]
    assert len(unhealthy_2) == 1, f"Expected 1 rex.plugins.unhealthy, got {unhealthy_2}"
    failing_names = [f["plugin"] for f in unhealthy_2[0]["failing_plugins"]]
    assert "rex-broken" in failing_names, f"Expected rex-broken in {unhealthy_2[0]}"

    # 3. Repeat within reminder interval -> debounced.
    run_emitter(
        "--disable-board-starved",
        "--plugins-check-interval", "0",
        "--plugins-reminder-interval", "1800",
        "--plugins-init-lua", str(init_lua),
        "--plugins-bin-dir", str(bin_dir),
        "--plugins-rex-bin", real_rex,
    )
    unhealthy_3 = [d for d in deliveries if d["kind"] == "rex.plugins.unhealthy"]
    assert len(unhealthy_3) == 1, f"Expected debounce, got {len(unhealthy_3)} events"

    # 4. Real GitHub backlog vs isolated Rex server -> must emit rex.board.starved.
    gh_bin = real_gh
    assert gh_bin, "gh CLI required for real board.starved E2E"
    probe = subprocess.run(
        [gh_bin, "repo", "view", "andrew-bierman/rex-status", "--json", "name"],
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert probe.returncode == 0, f"gh not authenticated in E2E: {probe.stderr}"

    run_emitter(
        "--disable-plugins-health",
        "--gh-bin", gh_bin,
        "--board-repo", "andrew-bierman/shale",
        "--board-repo", "andrew-bierman/cirque",
        "--board-repo", "andrew-bierman/talus",
        "--board-repo", "andrew-bierman/pigeon",
        "--board-repo", "andrew-bierman/rex-status",
        "--board-debounce", "1800",
    )
    starved_1 = [d for d in deliveries if d["kind"] == "rex.board.starved"]
    assert len(starved_1) == 1, f"Expected 1 rex.board.starved, got {starved_1}"
    assert starved_1[0]["starved_repos"], f"Empty starved_repos: {starved_1[0]}"
    assert starved_1[0]["open_issue_counts"], f"Empty open_issue_counts: {starved_1[0]}"

    # Repeat within debounce -> no second emission.
    run_emitter(
        "--disable-plugins-health",
        "--gh-bin", gh_bin,
        "--board-repo", "andrew-bierman/shale",
        "--board-repo", "andrew-bierman/cirque",
        "--board-repo", "andrew-bierman/talus",
        "--board-repo", "andrew-bierman/pigeon",
        "--board-repo", "andrew-bierman/rex-status",
        "--board-debounce", "1800",
    )
    starved_2 = [d for d in deliveries if d["kind"] == "rex.board.starved"]
    assert len(starved_2) == 1, f"Expected debounce for board.starved, got {len(starved_2)}"

    print("SAMPLE_PLUGINS_UNHEALTHY=" + json.dumps(unhealthy_2[0], separators=(",", ":"), sort_keys=True))
    print("SAMPLE_BOARD_STARVED=" + json.dumps(starved_1[0], separators=(",", ":"), sort_keys=True))
    print("PASS rex-pigeon-detectors E2E (real Rex + real plugins + real GitHub)")
finally:
    server.shutdown()
    server.server_close()
    thread.join()
PY
