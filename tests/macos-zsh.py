#!/usr/bin/env python3
"""Verify the installed rex-status wrapper in macOS system zsh.

Run from the configured checkout with python3 -I tests/macos-zsh.py.
"""

import argparse
from contextlib import suppress
import errno
import json
import math
import os
from pathlib import Path
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import time


OSC_PREFIX = b"\x1b]7501"
OSC_REPORT = re.compile(OSC_PREFIX + rb";([^\x1b\x07]*)(?:\x07|\x1b\\)")
FIRST_PROGRESS = re.compile(rb"\[ 25%\] Building C object CMakeFiles/demo\.dir/f\.c\.o\r*\n")
POLL_INTERVAL = 0.05

SETUP = r"""
emulate -L zsh
if (( ! $+functions[_rex_status_run] || ! $+functions[make] )) ||
    [[ $functions[make] != *'_rex_status_run make "$@"'* ]]; then
    print -u2 'Install the rex-status make function in .zshrc before running this fixture'
    exit 125
fi
if ! version=$(command bellwether --version 2>&1) || [[ $version != 'bellwether 0.1.2' ]]; then
    print -ru2 -- "Expected bellwether 0.1.2, got: $version"
    exit 125
fi
export PATH="$1:$PATH"
if [[ $(whence -p make) != "$1/make" ]]; then
    print -u2 'The checkout fixture must be the external make on PATH'
    exit 125
fi
print -r -- "$version" "$functions[make]" > setup.txt || exit 125
"""


class CaseError(Exception):
    pass


def reports(raw):
    return [
        dict(field.split(b"=", 1) for field in match.group(1).split(b":") if b"=" in field)
        for match in OSC_REPORT.finditer(raw)
    ]


def make_states(raw):
    return [
        report.get(b"state", b"").decode("ascii", errors="replace")
        for report in reports(raw)
        if report.get(b"app") == b"make"
    ]


def reap(pid, deadline):
    while True:
        waited, status = os.waitpid(pid, os.WNOHANG)
        if waited == pid:
            return status
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("shell did not exit after PTY EOF")
        time.sleep(min(remaining, POLL_INTERVAL))


def descendants(pid):
    # Bellwether's inner PTY can put make in a separate process group.
    result = subprocess.run(
        ["/bin/ps", "-axo", "pid=,ppid="], capture_output=True, check=True, timeout=1,
    )
    children = {}
    for line in result.stdout.splitlines():
        child, parent = map(int, line.split())
        children.setdefault(parent, []).append(child)
    owned = []
    pending = [pid]
    while pending:
        direct_children = children.get(pending.pop(), ())
        owned.extend(direct_children)
        pending.extend(direct_children)
    return list(reversed(owned))


def stop_shell(pid, master):
    # Snapshot descendants while the shell still owns them. Closing the PTY
    # can hang up their parent and reparent processes in the inner session.
    owned = []
    cleanup_error = None
    try:
        owned = descendants(pid)
    except (OSError, subprocess.SubprocessError) as exc:
        cleanup_error = f"could not inspect shell descendants: {exc}"
    finally:
        os.close(master)
        for child in owned:
            with suppress(ProcessLookupError):
                os.kill(child, signal.SIGKILL)
        with suppress(ProcessLookupError):
            os.killpg(pid, signal.SIGKILL)
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGKILL)
    return reap(pid, time.monotonic() + 2), cleanup_error


def run_pty(case_dir, fake_bin, command, timeout, cancel=False):
    case_dir.mkdir()
    if " < input" in command:
        (case_dir / "input").write_bytes(b"redirected input\n")
    argv = ["/bin/zsh", "-i", "-c", SETUP + command + '\nrc=$?\nexit "$rc"\n', "zsh", str(fake_bin)]
    env = os.environ.copy()
    for name in ("BELLWETHER", "REX_STATUS", "REX_STATUS_COMMANDS", "BELLWETHER_PARENT_ID"):
        env.pop(name, None)
    env["TMPDIR"] = str(case_dir)

    raw = bytearray()
    status = None
    interrupted = False
    error = None
    deadline = time.monotonic() + timeout
    log_path = case_dir / "pty.raw"
    with log_path.open("wb") as log:
        pid, master = pty.fork()
        if pid == 0:
            try:
                os.chdir(case_dir)
                os.execve(argv[0], argv, env)
            except OSError as exc:
                os.write(2, f"Unable to start /bin/zsh: {exc}\n".encode())
            finally:
                os._exit(126)

        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                    raise TimeoutError("PTY did not reach EOF")
                try:
                    chunk = os.read(master, 65536)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
                if not chunk:
                    break
                log.write(chunk)
                raw.extend(chunk)
                if cancel and not interrupted and FIRST_PROGRESS.search(raw) and "working" in make_states(raw):
                    os.write(master, b"\x03")
                    interrupted = True
            status = reap(pid, deadline)
        except (OSError, ValueError) as exc:
            error = str(exc)
        finally:
            if status is None:
                try:
                    status, cleanup_error = stop_shell(pid, master)
                    if cleanup_error:
                        error = f"{error}; cleanup: {cleanup_error}" if error else cleanup_error
                except (OSError, ValueError) as exc:
                    error = f"{error}; cleanup: {exc}" if error else f"Cleanup: {exc}"
            else:
                os.close(master)

    states = make_states(raw)
    exit_code = os.WEXITSTATUS(status) if status is not None and os.WIFEXITED(status) else None
    exit_signal = os.WTERMSIG(status) if status is not None and os.WIFSIGNALED(status) else None
    result = {
        "command": command,
        "wait_status": status,
        "exit_code": exit_code,
        "signal": exit_signal,
        "make_states": states,
        "sent_ctrl_c": interrupted,
        "error": error,
    }
    (case_dir / "result.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    if error:
        raise CaseError(error)
    if exit_code in (125, 126):
        raise CaseError(f"shell setup failed with exit {exit_code}")
    if exit_signal is not None:
        raise CaseError(f"shell was killed by signal {exit_signal}")
    return bytes(raw), result


def check_wrapped(case_dir, fake_bin, timeout, argument, exit_code, final_state):
    cancel = argument == "slow"
    _, result = run_pty(case_dir, fake_bin, f"make {argument}", timeout, cancel=cancel)
    states = result["make_states"]
    if (
        result["exit_code"] != exit_code
        or states[-1:] != [final_state]
        or len(states) < 2
        or any(state != "working" for state in states[:-1])
        or (cancel and not result["sent_ctrl_c"])
    ):
        raise CaseError(f"expected exit {exit_code} and working → {final_state}, got {result}")
    return f"exit {exit_code}, {' → '.join(states)}"


def redirected_streams(case_dir, raw, redirect, result):
    streams = {"PTY": raw}
    for filename in ("out", "err"):
        target = case_dir / filename
        if target.is_file():
            streams[filename] = target.read_bytes()
    if any(OSC_PREFIX in data for data in streams.values()):
        raise CaseError(f"unexpected OSC 7501 prefix in {case_dir.name}")
    if result["exit_code"] != 0:
        raise CaseError(f"expected exit 0 in {case_dir.name}, got {result['exit_code']}")
    if redirect.startswith(">") and not streams.get("out"):
        raise CaseError(f"empty stdout redirect in {case_dir.name}")
    if redirect.startswith("2>") and streams.get("err") != b"":
        raise CaseError(f"expected an empty stderr redirect in {case_dir.name}")
    streams["PTY"] = raw.replace(b"\r\n", b"\n")
    return streams


def check_redirect(case_dir, fake_bin, timeout, redirect):
    observed_raw, observed = run_pty(case_dir, fake_bin, f"make ok {redirect}", timeout)
    plain_dir = case_dir.with_name(case_dir.name + "-plain")
    plain_raw, plain = run_pty(plain_dir, fake_bin, f"command make ok {redirect}", timeout)
    observed_streams = redirected_streams(case_dir, observed_raw, redirect, observed)
    plain_streams = redirected_streams(plain_dir, plain_raw, redirect, plain)
    if observed_streams != plain_streams:
        raise CaseError(f"streams differ from {plain_dir.name}")
    return "exit 0, streams match plain make, zero OSC 7501 prefixes"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", type=Path, default=Path.home() / ".cache/rex-status/macos-zsh",
                        help="SSD scratch directory for a new run and its raw logs")
    parser.add_argument("--timeout", type=float, default=20.0,
                        help="seconds allowed per shell invocation (default: %(default)s)")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.exit(2, "This fixture requires macOS and /bin/zsh.\n")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be a finite positive number")

    checkout = Path(__file__).resolve().parents[1]
    fake_bin = checkout / "tests/fake-bin"
    if not os.access(fake_bin / "make", os.X_OK):
        parser.error(f"fixture make is missing or not executable in {fake_bin}")
    run_parent = args.run_dir.resolve()
    if any(parent == run_parent or parent in run_parent.parents
           for parent in (checkout, Path("/tmp").resolve())):
        parser.error("--run-dir must be SSD scratch outside the checkout and /tmp")
    run_parent.mkdir(parents=True, exist_ok=True)
    run_dir = Path(tempfile.mkdtemp(prefix="run-", dir=run_parent))
    print(f"Logs in {run_dir}", flush=True)

    cases = (
        ("success", check_wrapped, ("ok", 0, "done")),
        ("failure", check_wrapped, ("fail", 2, "error")),
        ("cancel", check_wrapped, ("slow", 130, "idle")),
        ("stdout", check_redirect, ("> out",)),
        ("stderr", check_redirect, ("2> err",)),
        ("stdin", check_redirect, ("< input",)),
    )
    failed = False
    for name, check, params in cases:
        case_dir = run_dir / name
        try:
            detail = check(case_dir, fake_bin, args.timeout, *params)
        except (CaseError, OSError) as exc:
            print(f"FAIL {name}: {exc} (logs: {run_dir})", file=sys.stderr, flush=True)
            failed = True
        else:
            print(f"PASS {name}: {detail}", flush=True)
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
