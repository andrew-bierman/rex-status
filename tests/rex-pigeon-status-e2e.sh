#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/rex-pigeon-status-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="$HOME/pigeon-e2e"
mkdir -p "$WORK"
SECRET_FILE="$WORK/signing-secret"
STATE_DIR="$WORK/state"
SERVER_LOG="$WORK/server.json"
printf 'pgn_src_isolated_e2e_secret_0123456789\n' > "$SECRET_FILE"
chmod 600 "$SECRET_FILE"

python3 -I - "$ROOT" "$WORK" "$SECRET_FILE" "$STATE_DIR" "$SERVER_LOG" <<'PY'
import base64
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
server_log = Path(sys.argv[5])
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
        self.wfile.write(b'{"runId":"run_e2e","duplicate":false}')


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
thread.start()
url = f"http://127.0.0.1:{server.server_port}/api/sources/proj_test/rex-session-status"
env = dict(
    os.environ,
    REX_PIGEON_DISABLE_QUOTAS="1",
    REX_PIGEON_DISABLE_BOARD_STARVED="1",
    REX_PIGEON_DISABLE_PLUGINS_HEALTH="1",
)


def run_emitter(hb=3600):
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
            str(hb),
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"rex-pigeon-status failed: {proc.stderr}")


def wait_status(sid, bid, want_state, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        out = subprocess.check_output(
            ["rex", "api", "call", "-s", sid, "com.superlogical.terminal.program_status", json.dumps({"block_id": bid, "args": {}})],
            text=True,
        )
        recs = json.loads(out).get("records") or []
        if any(r.get("state") == want_state for r in recs):
            return
        time.sleep(0.1)
    raise RuntimeError(f"Timed out waiting for program_status={want_state}")


def b64(text: str) -> str:
    return base64.b64encode(text.encode()).decode()


sid = None
sid_agy = None
try:
    title_b64 = b64("Latus PR #2098")
    msg_work = b64("IgniteIQ working")
    msg_idle = b64("Waiting in AIMS")
    py_driver = (
        "import pathlib, sys, time\n"
        f"work = pathlib.Path({json.dumps(str(work))})\n"
        f"sys.stdout.write('\\033]7501;state=working:app=claude-code:title={title_b64}:msg={msg_work}\\033\\\\'); sys.stdout.flush()\n"
        "while not (work / 'go-idle').exists(): time.sleep(0.05)\n"
        "sys.stdout.write('IgniteIQ AIMS #2098 secret code\\n'); sys.stdout.flush()\n"
        f"sys.stdout.write('\\033]7501;state=idle:app=claude-code:title={title_b64}:msg={msg_idle}\\033\\\\'); sys.stdout.flush()\n"
        "while not (work / 'go-limit').exists(): time.sleep(0.05)\n"
        "sys.stdout.write(\"You've hit your limit\\n\"); sys.stdout.flush()\n"
        "while not (work / 'go-exit').exists(): time.sleep(0.05)\n"
    )
    created = json.loads(
        subprocess.check_output(
            ["rex", "session", "new", "Latus Secret PR #2098", "--keep-open", "--json", "--", sys.executable, "-c", py_driver],
            text=True,
        )
    )
    sid = created["session_id"]
    bid = json.loads(
        subprocess.check_output(["rex", "block", "ls", "-s", sid, "--json"], text=True)
    )["blocks"][0]["block_id"]

    wait_status(sid, bid, "working")
    run_emitter(hb=3600)

    (work / "go-idle").touch()
    wait_status(sid, bid, "idle")
    run_emitter(hb=3600)

    (work / "go-limit").touch()
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        cap = subprocess.check_output(["rex", "block", "capture", "-s", sid, "-b", bid], text=True)
        if "hit your limit" in cap:
            break
        time.sleep(0.05)
    run_emitter(hb=3600)

    (work / "go-exit").touch()
    subprocess.run(["rex", "wait", "--for=10s", bid], check=False)
    subprocess.run(["rex", "session", "kill", sid], check=True)
    sid = None
    run_emitter(hb=3600)

    # First-observation agy quota banner + non-spam steady-state poll.
    agy_driver = (
        "import pathlib, sys, time\n"
        f"work = pathlib.Path({json.dumps(str(work))})\n"
        "sys.stdout.write('IgniteIQ Latus PR #2098\\n'); sys.stdout.flush()\n"
        "sys.stdout.write('⚠ Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 162h45m28s.\\n'); sys.stdout.flush()\n"
        "sys.stdout.write('Error ID: fa97be9d-7bdc-43dc-93c8-d42fb7e8d7c1-121\\n'); sys.stdout.flush()\n"
        f"sys.stdout.write('\\033]7501;state=idle:app=antigravity:title={title_b64}\\033\\\\'); sys.stdout.flush()\n"
        "while not (work / 'go-agy-exit').exists(): time.sleep(0.05)\n"
    )
    created_agy = json.loads(
        subprocess.check_output(
            ["rex", "session", "new", "Latus Agy Quota #2098", "--keep-open", "--json", "--", sys.executable, "-c", agy_driver],
            text=True,
        )
    )
    sid_agy = created_agy["session_id"]
    bid_agy = json.loads(
        subprocess.check_output(["rex", "block", "ls", "-s", sid_agy, "--json"], text=True)
    )["blocks"][0]["block_id"]
    wait_status(sid_agy, bid_agy, "idle")
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        cap = subprocess.check_output(["rex", "block", "capture", "-s", sid_agy, "-b", bid_agy], text=True)
        if "Third-party quota reached" in cap:
            break
        time.sleep(0.05)
    run_emitter(hb=3600)
    # Repeat poll in steady limit_hit must emit nothing.
    run_emitter(hb=3600)

    (work / "go-agy-exit").touch()
    subprocess.run(["rex", "wait", "--for=10s", bid_agy], check=False)
    subprocess.run(["rex", "session", "kill", sid_agy], check=True)
    sid_agy = None
    run_emitter(hb=3600)
finally:
    if sid:
        subprocess.run(["rex", "session", "kill", sid], check=False)
    if sid_agy:
        subprocess.run(["rex", "session", "kill", sid_agy], check=False)
    server.shutdown()
    server.server_close()
    thread.join()

kinds = [d["kind"] for d in deliveries]
assert kinds == [
    "rex.session.working",
    "rex.session.heartbeat",
    "rex.session.idle",
    "rex.session.limit_hit",
    "rex.session.exited",
    "rex.session.limit_hit",
    "rex.session.exited",
], f"Unexpected kinds: {kinds}"
assert deliveries[5]["harness"] == "agy", f"Unexpected agy harness: {deliveries[5]}"
assert "previous_state" not in deliveries[5], f"Unexpected previous_state on first obs: {deliveries[5]}"
assert "reset_at" in deliveries[5], f"Missing reset_at on agy banner: {deliveries[5]}"

wire_dump = json.dumps(deliveries)
state_dump = (state_dir / "pigeon-state.json").read_text(encoding="utf-8")
for toxic in ("Latus", "Secret", "2098", "IgniteIQ", "AIMS", "secret code", "Third-party", "Gemini", "fa97be9d"):
    assert toxic not in wire_dump, f"Toxic leak detected in wire payload: {toxic}"
    assert toxic not in state_dump, f"Toxic leak detected in state file: {toxic}"

server_log.write_text(wire_dump)
print(f"PASS rex-pigeon-status E2E against isolated Rex ({len(deliveries)} signed events verified)")
PY
