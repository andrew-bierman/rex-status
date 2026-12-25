#!/usr/bin/env bash
# The plugin-health and board-starved detectors of bin/rex-pigeon-status against real Rex servers.
# Hermetic: the plugin under test is this checkout, and `gh` is a fake with fixed answers, so
# neither your init.lua, your plugins nor your GitHub login affect the result.
set -euo pipefail
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  # The health check starts its own disposable server, so it needs the CLI without the fixture shim.
  real_rex=$(command -v rex) || { echo "rex not found on PATH" >&2; exit 2; }
  exec python3 -I "$here/isolated-rex.py" bash "$here/rex-pigeon-detectors-e2e.sh" --fixture "$real_rex" "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift
REAL_REX="${1:?missing real rex}"
shift

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="$HOME/detectors-e2e"
mkdir -p "$WORK" "$HOME/.config/rex" "$HOME/.local/bin"
SECRET_FILE="$WORK/signing-secret"
STATE_DIR="$WORK/state"
printf 'pgn_src_detectors_e2e_secret_0123456789\n' > "$SECRET_FILE"
chmod 600 "$SECRET_FILE"

ln -sf "$ROOT/bin/rex-pigeon-status" "$HOME/.local/bin/rex-pigeon-status"

# A healthy config: this checkout's Lua plugin.
cat > "$HOME/.config/rex/init.lua" <<LUA
package.path = "$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;" .. package.path
require("rex_status").setup({}, { dir = "$ROOT", module_dir = "$ROOT" })
LUA

# Fixed GitHub answers. worked: 1 issue, covered by a working Rex session. backlog: 5 issues, of which
# one is labelled blocked and one has an open pull request; the project board adds issue 6.
cat > "$WORK/gh" <<'GH'
#!/bin/sh
case "$1 $2 $4" in
  "issue list example/worked") echo '[{"number":1,"labels":[]}]' ;;
  "issue list example/backlog") echo '[{"number":1,"labels":[]},{"number":2,"labels":[{"name":"bug"}]},{"number":3,"labels":[{"name":"blocked"}]},{"number":4,"labels":[]},{"number":5,"labels":[]}]' ;;
  "issue list example/empty") echo '[]' ;;
  "pr list example/backlog") echo '[{"closingIssuesReferences":[{"number":4}]}]' ;;
  "pr list "*) echo '[]' ;;
  "project item-list "*) echo '{"items":[{"status":"Todo","content":{"type":"Issue","repository":"example/backlog","number":6}},{"status":"Done","content":{"type":"Issue","repository":"example/empty","number":7}}]}' ;;
  *) echo "fake gh: unhandled: $*" >&2; exit 99 ;;
esac
GH
chmod +x "$WORK/gh"

python3 -I - "$ROOT" "$WORK" "$SECRET_FILE" "$STATE_DIR" "$REAL_REX" <<'PY'
import hashlib
import hmac
import json
import os
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

root = Path(sys.argv[1])
work = Path(sys.argv[2])
secret_file = Path(sys.argv[3])
state_dir = Path(sys.argv[4])
real_rex = sys.argv[5]
gh_bin = work / "gh"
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


def detector_state():
    return json.loads((state_dir / "pigeon-detectors-state.json").read_text(encoding="utf-8"))


def rex_json(*args):
    return json.loads(subprocess.check_output(["rex", *args], text=True, timeout=10))


def wait_working(sid, bid):
    deadline = time.monotonic() + 10
    call = json.dumps({"block_id": bid, "args": {}})
    while time.monotonic() < deadline:
        doc = rex_json("api", "call", "-s", sid, "com.superlogical.terminal.program_status", call)
        if any(r.get("state") == "working" for r in doc.get("records") or []):
            return
        time.sleep(0.1)
    raise RuntimeError("The fixture session never reported working")


try:
    init_lua = Path.home() / ".config" / "rex" / "init.lua"
    bin_dir = Path.home() / ".local" / "bin"

    # 1. Healthy plugin -> the check runs and emits no rex.plugins.unhealthy event.
    run_emitter(
        "--disable-board-starved",
        "--plugins-check-interval", "0",
        "--plugins-init-lua", str(init_lua),
        "--plugins-bin-dir", str(bin_dir),
        "--plugins-rex-bin", real_rex,
    )
    unhealthy_1 = [d for d in deliveries if d["kind"] == "rex.plugins.unhealthy"]
    assert unhealthy_1 == [], f"Expected healthy plugins, got: {unhealthy_1}"
    health = detector_state()["plugins_health"]
    assert health["last_checked_at"] > 0 and health["failing_set"] == [], f"Health check did not run: {health}"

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
    # rex-status may be listed as well: Rex drops every action when the config fails to load.
    errors = {f["plugin"]: f["error"] for f in unhealthy_2[0]["failing_plugins"]}
    assert "deliberate plugin boom" in errors.get("rex-broken", ""), f"Expected rex-broken in {unhealthy_2[0]}"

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

    # 4. Backlog in two repos, one of them worked on in a real Rex session -> rex.board.starved for the other.
    board_args = (
        "--disable-plugins-health",
        "--gh-bin", str(gh_bin),
        "--board-repo", "example/worked",
        "--board-repo", "example/backlog",
        "--board-repo", "example/empty",
        "--board-debounce", "1800",
    )
    report_working = "printf '\\033]7501;state=working:app=claude-code\\033\\\\'; exec sleep 120"
    sid = rex_json("session", "new", "fix worked", "--keep-open", "--json", "--cwd", str(work), "--", "sh", "-c", report_working)["session_id"]
    try:
        bid = rex_json("block", "ls", "-s", sid, "--json")["blocks"][0]["block_id"]
        wait_working(sid, bid)
        run_emitter(*board_args)
        starved_1 = [d for d in deliveries if d["kind"] == "rex.board.starved"]
        assert len(starved_1) == 1, f"Expected 1 rex.board.starved, got {starved_1}"
        seen = {k: starved_1[0][k] for k in ("starved_repos", "open_issue_counts", "idle_pane_count", "reason")}
        assert seen == {
            "starved_repos": ["example/backlog"],
            "open_issue_counts": {"example/backlog": 4, "example/worked": 1},
            "idle_pane_count": 0,
            "reason": "unworked_backlog",
        }, f"Unexpected rex.board.starved: {starved_1[0]}"

        # Repeat within debounce -> no second emission.
        run_emitter(*board_args)
        starved_2 = [d for d in deliveries if d["kind"] == "rex.board.starved"]
        assert len(starved_2) == 1, f"Expected debounce for board.starved, got {len(starved_2)}"
    finally:
        subprocess.run(["rex", "session", "kill", sid], check=True, timeout=10)

    # 5. The session is gone -> the repo it covered is starved too, which is news despite the debounce.
    run_emitter(*board_args)
    starved_3 = [d for d in deliveries if d["kind"] == "rex.board.starved"]
    assert [d["starved_repos"] for d in starved_3[1:]] == [["example/backlog", "example/worked"]], (
        f"Expected example/worked to become starved, got {starved_3[1:]}"
    )

    print("SAMPLE_PLUGINS_UNHEALTHY=" + json.dumps(unhealthy_2[0], separators=(",", ":"), sort_keys=True))
    print("SAMPLE_BOARD_STARVED=" + json.dumps(starved_1[0], separators=(",", ":"), sort_keys=True))
    print("PASS rex-pigeon-detectors E2E (real Rex, this checkout's plugin, fake gh)")
finally:
    server.shutdown()
    server.server_close()
    thread.join()
PY
