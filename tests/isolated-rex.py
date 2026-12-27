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

STOP_SIGNALS = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)


def signal_group(process, signum):
    """Signal every member of the process group; False when none is left."""
    try:
        os.killpg(process.pid, signum)
    except ProcessLookupError:
        return False
    except PermissionError:  # macOS: only zombies are left
        return False
    return True


def stop(process):
    # The leader may have exited already and left background children in its group.
    signal_group(process, signal.SIGTERM)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        process.poll()
        if not signal_group(process, 0):
            return
        time.sleep(0.05)
    signal_group(process, signal.SIGKILL)
    process.wait()


def kill_escaped(root):
    """Kill processes that left the fixture's process groups (setsid). Linux only.

    Everything the fixture or its server starts inherits the unique REX_TEST_SOCKET.
    """
    marker = os.fsencode(f"REX_TEST_SOCKET={root / 'rex.sock'}")
    for entry in Path("/proc").glob("[0-9]*"):
        try:
            if marker not in (entry / "environ").read_bytes().split(b"\0"):
                continue
            name = (entry / "comm").read_text().strip()
            os.kill(int(entry.name), signal.SIGKILL)
        except OSError:
            continue
        print(f"Killed leftover fixture process {entry.name} ({name})", file=sys.stderr)


def ignore_signals():
    # Cleanup is bounded; a (second) signal must not cut it short.
    for signum in STOP_SIGNALS:
        signal.signal(signum, signal.SIG_IGN)


def interrupted(signum, _frame):
    ignore_signals()
    raise SystemExit(128 + signum)


def fixture_timeout():
    raw = os.environ.get("REX_STATUS_FIXTURE_TIMEOUT") or "180"
    if not raw.isdecimal() or int(raw) == 0:
        raise SystemExit(f"REX_STATUS_FIXTURE_TIMEOUT must be a positive number of seconds: {raw!r}")
    return int(raw)


def save_artifacts(root):
    """Keep the server log and the golden runs of a failed fixture when a directory is given."""
    target = os.environ.get("REX_STATUS_ARTIFACT_DIR")
    if not target:
        return
    try:
        directory = Path(target).expanduser() / root.name
        directory.mkdir(parents=True, exist_ok=True)
        shutil.copy(root / "rex.log", directory)
        runs = root / ".cache/rex-status/golden-run"
        if runs.is_dir():
            shutil.copytree(runs, directory / "golden-run", ignore=shutil.ignore_patterns("shims", "xdg"))
        print(f"Saved fixture logs in {directory}", file=sys.stderr)
    except (OSError, shutil.Error) as exc:
        print(f"Cannot save fixture logs: {exc}", file=sys.stderr)


def scratch_directory():
    override = os.environ.get("REX_STATUS_SCRATCH_BASE")
    base = Path(override).expanduser() if override else Path.home() / ".cache" / "rsx"
    try:
        base = base.resolve()
        if base.is_relative_to(Path("/tmp").resolve()):
            raise SystemExit(f"Rex fixture cache must be outside /tmp: {base}")
        base.mkdir(mode=0o700, parents=True, exist_ok=True)
        return tempfile.TemporaryDirectory(prefix="r-", dir=base)
    except OSError as exc:
        raise SystemExit(
            f"Cannot prepare Rex scratch base {base}: {exc}. "
            "Set REX_STATUS_SCRATCH_BASE to a short, writable SSD directory."
        ) from exc


def run(root, binary, fixture, timeout):
    socket_path = root / "rex.sock"
    # sockaddr_un.sun_path also needs room for the terminating NUL.
    socket_limit = 107 if sys.platform.startswith("linux") else 103
    socket_length = len(os.fsencode(socket_path))
    if socket_length > socket_limit:
        raise SystemExit(
            f"Rex socket path is {socket_length} bytes (limit {socket_limit}): {socket_path}. "
            "Set REX_STATUS_SCRATCH_BASE to a shorter writable SSD directory."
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
    status = None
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
                status = process.wait(timeout=timeout)
            finally:
                stop(process)
            if status:
                print(f"The smoke fixture failed with status {status}", file=sys.stderr)
            elif json.loads(request("session", "ls", "--json").stdout)["sessions"]:
                raise RuntimeError("The smoke fixture left sessions behind")
        except subprocess.TimeoutExpired as exc:
            raise SystemExit(f"Timed out after {exc.timeout:g} s: {shlex.join(exc.cmd)}") from None
        except subprocess.CalledProcessError as exc:
            raise SystemExit(f"{shlex.join(exc.cmd)} exited {exc.returncode}: {exc.stderr}") from None
        except RuntimeError as exc:
            raise SystemExit(str(exc)) from None
        finally:
            ignore_signals()
            stop(server)
            kill_escaped(root)
            if status != 0 or sys.exc_info()[0]:
                log.seek(0)
                print(f"--- Rex server log\n{log.read()}---", file=sys.stderr)
                save_artifacts(root)
    require_unreachable()
    shim_result = subprocess.run([str(shim), "whoami"], env=env, capture_output=True)
    if shim_result.returncode != 4:
        raise RuntimeError("The fixture Rex shim did not refuse the stopped server")
    if status:
        return 128 - status if status < 0 else status
    print(f"Verified empty fixture session lists and shutdown of {endpoint}", flush=True)
    return status


if __name__ == "__main__":
    for signum in STOP_SIGNALS:
        signal.signal(signum, interrupted)
    rex = shutil.which("rex")
    if rex is None:
        raise SystemExit("Rex is required on PATH (verified with preview.25 / API 24)")
    limit = fixture_timeout()
    with scratch_directory() as tmp:
        raise SystemExit(run(Path(tmp), os.path.abspath(rex), sys.argv[1:], limit))
