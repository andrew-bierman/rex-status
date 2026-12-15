"""Run a smoke fixture against a fresh local Rex server (Python 3.9+)."""

import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def run(root, binary, fixture):
    socket_path = root / "rex.sock"
    # Leave space for the terminating NUL in sun_path (108 bytes on Linux,
    # 104 on macOS). Filesystem paths can contain multibyte characters.
    socket_limit = 107 if sys.platform == "linux" else 103
    if len(os.fsencode(socket_path)) > socket_limit:
        raise SystemExit(
            f"Rex fixture socket path exceeds {socket_limit} bytes: {socket_path}"
        )
    endpoint = f"unix://{socket_path}"
    config = root / "init.lua"
    config.write_text("-- Empty smoke configuration.\n")
    (root / "bin").mkdir()
    env = {
        "HOME": str(root),
        "REX_TEST_SOCKET": str(socket_path),
        "PATH": f"{root}/bin:{os.environ.get('PATH', os.defpath)}",
        "SHELL": "/bin/sh",
        "TMPDIR": str(root),
        "LC_ALL": "C",
    }
    for name in ("CONFIG", "CACHE", "DATA", "STATE", "RUNTIME"):
        directory = root / name.lower()
        directory.mkdir(mode=0o700)
        env[f"XDG_{name}_HOME" if name != "RUNTIME" else "XDG_RUNTIME_DIR"] = str(directory)

    cli = [binary, "--server", endpoint, "--autostart=false", "--timeout=5s"]
    shim = root / "bin/rex"
    guard = shlex.quote(str(socket_path))
    shim.write_text(f'#!/bin/sh\n[ -S {guard} ] || exit 4\nexec {shlex.join(cli)} "$@"\n')
    shim.chmod(0o700)

    def request(*args, check=True):
        return subprocess.run(
            [*cli, *args], env=env, cwd=root, check=check, text=True,
            stdin=subprocess.DEVNULL, capture_output=True, timeout=8,
        )

    def require_unreachable():
        result = request("whoami", "--json", check=False)
        if result.returncode == 0 or endpoint.removeprefix("unix://") not in result.stderr:
            raise RuntimeError("Rex did not refuse the missing fixture endpoint")

    require_unreachable()
    with (root / "rex.log").open("w+") as log:
        server = subprocess.Popen(
            [binary, "--autostart=false", "server", "run", "--listen", endpoint,
             "--config", str(config), "--state-dir", str(root / "server"),
             "--block-dir", str(root / "blocks"), "--restore=false", "--tailscale=false",
             "--no-fs", "--log-level=warn"],
            env=env, cwd=root, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 5
            while not socket_path.is_socket():
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Disposable Rex server did not start")
                time.sleep(0.05)
            identity = json.loads(request("whoami", "--json").stdout)
            if (identity.get("endpoint"), identity.get("pid"), identity.get("session_count"),
                    identity.get("tailscale", {}).get("state")) != (endpoint, server.pid, 0, "disabled"):
                raise RuntimeError(f"Unexpected Rex fixture identity: {identity}")
            if json.loads(request("session", "ls", "--json").stdout)["sessions"]:
                raise RuntimeError("The smoke fixture started with existing sessions")
            print(f"Isolated Rex {identity['rex_version']} (API {identity['api_revision']})", flush=True)
            process = subprocess.Popen(
                fixture, env=env, stdin=subprocess.DEVNULL, start_new_session=True,
            )
            try:
                status = process.wait(timeout=180)
            finally:
                stop(process)
            if json.loads(request("session", "ls", "--json").stdout)["sessions"]:
                raise RuntimeError("The smoke fixture left sessions behind")
        except (RuntimeError, subprocess.SubprocessError):
            log.seek(0)
            print(log.read(), file=sys.stderr, end="")
            raise
        finally:
            stop(server)
    require_unreachable()
    shim_result = subprocess.run([str(shim), "whoami"], env=env, capture_output=True)
    if shim_result.returncode != 4:
        raise RuntimeError("The fixture Rex shim did not refuse the stopped server")
    print(f"Verified empty fixture session lists and shutdown of {endpoint}", flush=True)
    return status


if __name__ == "__main__":
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    rex = shutil.which("rex")
    if rex is None:
        raise SystemExit("Rex is required on PATH (verified with preview.25 / API 24)")
    cache = (Path.home() / ".cache").resolve()
    if cache.is_relative_to(Path("/tmp").resolve()):
        raise SystemExit(f"Rex fixture cache must be outside /tmp: {cache}")
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="rex-", dir=cache) as scratch:
        raise SystemExit(run(Path(scratch).resolve(), os.path.abspath(rex), sys.argv[1:]))
