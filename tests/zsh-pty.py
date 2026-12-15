#!/usr/bin/env python3
"""Exercise the Zsh completion hook in a fresh interactive PTY."""

from contextlib import contextmanager, suppress
import errno
import os
from pathlib import Path
import pty
import re
import select
import shlex
import shutil
import signal
import subprocess
import sys
import time


CHECKOUT = Path(__file__).resolve().parents[1]
SNIPPET = CHECKOUT / "shell/rex-status.zsh"
PROMPT = re.compile(rb"\x1eP:(\d+)\x1f")
OSC = re.compile(rb"\x1b\]7501;([^\x1b\x07]*)(?:\x07|\x1b\\)")
RAN = b"\x1eRAN\x1f"
RESUMED = b"\x1eRESUMED\x1f"
TIMEOUT = 20

PROMPT_HOOKS = r"""
precmd() { printf '\036N:%s\037' "$?"; }
later_prompt() { printf '\036L:%s\037' "$?"; }
"""

# Age a sample only after the production preexec hook has accepted the command.
# The exact cutoff and the real clock-to-prompt path are checked independently.
AGE_SAMPLE = r"""
age_sample() {
    if [[ -n ${_rex_status_slow_started-} ]]; then
        _rex_status_slow_started=$(( EPOCHREALTIME - 7 ))
    fi
    return 0
}
"""

PROGRAM = r"""#!/usr/bin/env python3
import os
import signal
import sys
import time

signal.signal(signal.SIGINT, signal.SIG_DFL)
# The harness may suspend us before the initial stdout flush has returned.
signal.signal(signal.SIGCONT, lambda *_: os.write(1, b"\x1eRESUMED\x1f\n"))
print("\x1eRAN\x1f", flush=True)
if len(sys.argv) > 1 and sys.argv[1] == "pause":
    time.sleep(30)
elif len(sys.argv) > 2 and sys.argv[1] == "delay":
    time.sleep(float(sys.argv[2]))
    sys.exit(int(sys.argv[3]))
"""


def expect(actual, expected, description):
    if actual != expected:
        raise AssertionError(f"{description}: expected {expected!r}, got {actual!r}")


class Terminal:
    def __init__(self, master, log):
        self.master = master
        self.log = log
        self.pending = bytearray()

    def send(self, data):
        expect(os.write(self.master, data), len(data), "PTY input length")

    def read_through(self, pattern, deadline):
        while True:
            match = pattern.search(self.pending)
            if match:
                end = match.end()
                data = bytes(self.pending[:end])
                del self.pending[:end]
                return data
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.master], [], [], remaining)[0]:
                raise TimeoutError(f"waiting for {pattern.pattern!r}, tail {self.pending[-600:]!r}")
            try:
                chunk = os.read(self.master, 65536)
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
                chunk = b""
            if not chunk:
                raise EOFError(f"Zsh exited while waiting for {pattern.pattern!r}")
            self.log.write(chunk)
            self.log.flush()
            self.pending.extend(chunk)

    def start(self, line, *, paste=False):
        data = line.encode()
        if paste:
            data = b"\x1b[200~" + data + b"\x1b[201~"
        self.send(data + b"\r")

    def prompt(self):
        return self.read_through(PROMPT, time.monotonic() + TIMEOUT)

    def observed(self, marker):
        return self.read_through(re.compile(re.escape(marker)), time.monotonic() + TIMEOUT)


@contextmanager
def interactive(zsh, directory, env):
    with (directory / "pty.log").open("wb") as log:
        pid, master = pty.fork()
        if pid == 0:
            try:
                os.chdir(directory)
                os.execve(zsh, [zsh, "-f", "-i"], env)
            except OSError as exc:
                os.write(2, f"Cannot start Zsh: {exc}\n".encode())
            finally:
                os._exit(126)

        try:
            yield Terminal(master, log)
        finally:
            # Closing the controlling terminal hangs up the shell and its jobs.
            os.close(master)
            deadline = time.monotonic() + 2
            while os.waitpid(pid, os.WNOHANG)[0] == 0:
                if time.monotonic() >= deadline:
                    with suppress(ProcessLookupError):
                        os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)
                    break
                time.sleep(0.02)


def check_prompt(raw, label, status=0, child=(), wrapper=(), *, hooks=(b"N", b"L")):
    expect(int(PROMPT.search(raw)[1]), status, f"{label} prompt status")
    for hook in hooks:
        seen = re.findall(rb"\x1e" + hook + rb":(\d+)\x1f", raw)
        expect(seen, [str(status).encode()], f"{label} {hook.decode()} hook status")

    child_states = []
    wrapper_states = []
    for payload in OSC.findall(raw):
        fields = dict(part.split(b"=", 1) for part in payload.split(b":") if b"=" in part)
        app, record, state = (fields.get(key) for key in (b"app", b"id", b"state"))
        if app == b"shell":
            expect(record, b"shell/last", f"{label} child ID")
            child_states.append(state)
        else:
            wrapper_states.append((app, record, state))
    expect(tuple(child_states), child, f"{label} raw completion reports")
    expect(tuple(wrapper_states), wrapper, f"{label} raw wrapper reports")


def exercise(zsh, run_dir):
    run_dir.mkdir()
    bin_dir = run_dir / "bin"
    bin_dir.mkdir()
    program = bin_dir / "plain"
    program.write_text(PROGRAM)
    program.chmod(0o755)
    for name in ("make", "npm"):
        (bin_dir / name).symlink_to(program.name)

    broken_bin = run_dir / "broken-bin"
    broken_bin.mkdir()
    emitter = broken_bin / "bellwether"
    emitter.write_text("#!/bin/sh\nprintf 'emit attempted\\n' >> emit-attempts\n"
                       "printf 'unexpected emitter stderr\\n' >&2\nexit 1\n")
    emitter.chmod(0o755)

    setup = run_dir / "setup.zsh"
    setup.write_text(PROMPT_HOOKS + AGE_SAMPLE + r"""
# A background job's completion can redraw PS1 without running precmd.
# Defer notifications until the next prompt so each marker ends a command.
unsetopt notify
pytest() { command plain; }
through_wrapper() { make ok; }
alias slow_alias='command make'
preexec_functions=(earlier_exec)
precmd_functions=(earlier_prompt)
earlier_exec() { return 0; }
earlier_prompt() { return 0; }
""")

    env = os.environ.copy()
    for name in ("REX_STATUS", "REX_STATUS_SLOW_COMMANDS", "REX_STATUS_COMMANDS",
                 "BELLWETHER", "BELLWETHER_PARENT_ID", "BELLWETHER_ID"):
        env.pop(name, None)
    for name, subdir in (("HOME", "home"), ("ZDOTDIR", "zdot"), ("TMPDIR", "tmp"),
                         ("XDG_CONFIG_HOME", "config"), ("XDG_CACHE_HOME", "cache"),
                         ("XDG_DATA_HOME", "data"), ("XDG_STATE_HOME", "state"),
                         ("XDG_RUNTIME_DIR", "runtime")):
        directory = run_dir / subdir
        directory.mkdir(mode=0o700)
        env[name] = str(directory)
    env.update(
        PATH=f"{bin_dir}{os.pathsep}{env['PATH']}", TERM="xterm",
        PS1="\x1eP:%?\x1f ", RPS1="", LC_ALL="C",
    )
    source = f"source {shlex.quote(str(SNIPPET))}"
    setup_source = f"source {shlex.quote(str(setup))}"
    registrations = (
        r"""printf '\036HOOKS:%s/%s\037' "${(j:,:)preexec_functions}" """
        r'''"${(j:,:)precmd_functions}"'''
    )

    def assert_registrations(raw, expected):
        match = re.search(rb"\x1eHOOKS:([^\x1f]*)\x1f", raw)
        expect(match[1] if match else None, expected, "hook registration order and count")

    with interactive(zsh, run_dir, env) as tty:
        check_prompt(tty.prompt(), "initial prompt", hooks=())
        hooks = (b"N",)

        def run(label, line, status=0, child=(), wrapper=(), *, paste=False, ran=None):
            tty.start(line, paste=paste)
            raw = tty.prompt()
            check_prompt(raw, label, status, child, wrapper, hooks=hooks)
            if ran is not None:
                expect(raw.count(RAN), ran, f"{label} command executions")
            return raw

        run("default source", f"{setup_source}; {source}")
        inactive = b"earlier_exec/earlier_prompt"
        assert_registrations(run("default registration", registrations), inactive)

        for flag in ("REX_STATUS", "BELLWETHER"):
            run(f"{flag} disabled at source",
                f"REX_STATUS_SLOW_COMMANDS=1; {flag}=0; {source}; unset {flag}")
            assert_registrations(run(f"{flag} source registration", registrations), inactive)

        hooks = (b"N", b"L")
        run("opt in and source twice", f"{source}; {source}; precmd_functions+=(later_prompt)")
        active = b"earlier_exec,_rex_status_slow_preexec/earlier_prompt,_rex_status_slow_precmd,later_prompt"
        assert_registrations(run("repeated source registration", registrations), active)
        run("idle prompt", "")
        run("fast success", "plain", ran=1)
        run("slow success", "plain delay 6.25 0", child=(b"done",), ran=1)
        run("idle prompt after report", "")
        run("slow exit 7", "plain delay 6.25 7", 7, (b"error",), ran=1)

        def next_status(expected):
            raw = run("next typed command", r"""printf '\036X:%s\037' "$?"; :""")
            expect(re.findall(rb"\x1eX:(\d+)\x1f", raw), [str(expected).encode()],
                   "exit status of preceding typed command")

        next_status(7)
        tty.start("plain pause")
        raw = tty.observed(RAN)
        time.sleep(6.25)
        tty.send(b"\x03")
        check_prompt(raw + tty.prompt(), "slow interrupt", 128 + signal.SIGINT, (b"error",))
        next_status(128 + signal.SIGINT)

        run("age samples for scope and job-control cases", "preexec_functions+=(age_sample)")
        run("unset opt-in", "unset REX_STATUS_SLOW_COMMANDS")
        run("unregistered sample when opt-in is unset", "plain", ran=1)
        run("restore opt-in", "REX_STATUS_SLOW_COMMANDS=1")
        for flag in ("REX_STATUS", "BELLWETHER"):
            run(f"{flag} disabled after opt-in", f"{flag}=0")
            run(f"runtime {flag} suppresses the hook", "plain", ran=1)
            run(f"restore {flag}", f"unset {flag}")

        for label, line in (
            ("subcommand bypass", "npm config get x"),
            ("explicit command bypass", "command make ok"),
            ("stderr redirection bypass", "make ok 2>/dev/null"),
            ("inline Bellwether disable", "BELLWETHER=0 make ok"),
            ("alias bypass", "slow_alias ok"),
            ("existing allowlisted function", "pytest"),
            ("quoted literal", "plain '$(literal)'"),
            ("descriptor duplication", "plain 2>&1"),
        ):
            run(label, line, child=(b"done",), ran=1)

        for label, line, executions in (
            ("inline Rex disable", "REX_STATUS=0 make ok", 1),
            ("quoted inline Rex disable", "REX_STATUS='0' make ok", 1),
            ("async", "plain >/dev/null &", 0),
            ("pipeline", "plain | cat", 1),
            ("command substitution", 'plain "$(print literal)"', 1),
            ("process substitution", "plain <(print literal)", 1),
        ):
            run(label, line, ran=executions)
        run("newline-separated list", "plain\nplain", paste=True, ran=2)

        reports = ((b"make", None, b"working"), (b"make", None, b"done"))
        run("wrapper executes", "make ok", wrapper=reports, ran=1)
        run("function calls wrapper", "through_wrapper", wrapper=reports, ran=1)

        shim_dir = run_dir / "shims"
        subprocess.run([CHECKOUT / "shell/install-shims.sh", shim_dir],
                       env={**env, "REX_STATUS_COMMANDS": "make"}, check=True,
                       stdout=subprocess.DEVNULL, timeout=TIMEOUT)
        run("enable shim", f"PATH={shlex.quote(str(shim_dir / 'bin'))}:$PATH")
        shim_reports = ((b"make", b"shim-make", b"working"), (b"make", b"shim-make", b"done"))
        run("wrapper delegates to shim", "make ok", wrapper=shim_reports, ran=1)
        run("redirected shim bypass", "make ok 2>/dev/null", child=(b"done",), ran=1)

        stop_status = 128 + signal.SIGTSTP
        tty.start("plain pause")
        raw = tty.observed(RAN)
        tty.send(b"\x1a")
        check_prompt(raw + tty.prompt(), "suspended job", stop_status)
        next_status(stop_status)
        tty.start("fg")
        raw = tty.observed(RESUMED)
        tty.send(b"\x03")
        check_prompt(raw + tty.prompt(), "resumed job", 128 + signal.SIGINT)
        next_status(128 + signal.SIGINT)
        run("ordinary exit with stop status", f"plain delay 0 {stop_status}", stop_status, (b"error",))
        next_status(stop_status)

        run("install failing emitter", f"PATH={shlex.quote(str(broken_bin))}:$PATH")
        raw = run("emission fails", "plain delay 0 7", 7, ran=1)
        expect((run_dir / "emit-attempts").read_text().splitlines(), ["emit attempted"],
               "failing emitter invocations")
        expect(b"unexpected emitter stderr" in raw, False, "emitter failure stays silent")
        next_status(7)

    noninteractive = r"""
preexec_functions=(existing_exec)
precmd_functions=(existing_prompt)
REX_STATUS_SLOW_COMMANDS=1
source "$1"
[[ ${(j:,:)preexec_functions} == existing_exec &&
   ${(j:,:)precmd_functions} == existing_prompt ]]
"""
    subprocess.run([zsh, "-f", "-c", noninteractive, "zsh", SNIPPET],
                   check=True, timeout=TIMEOUT, env=env, cwd=run_dir)

    zero_based = r"""
setopt ksharrays
REX_STATUS_COMMANDS=' '
REX_STATUS_SLOW_COMMANDS=1
preexec_functions=(_rex_status_slow_preexec existing_exec)
precmd_functions=(_rex_status_slow_precmd existing_prompt)
source "$1"
source "$1"
[[ "${(j:,:)preexec_functions[@]}" == _rex_status_slow_preexec,existing_exec &&
   "${(j:,:)precmd_functions[@]}" == _rex_status_slow_precmd,existing_prompt ]]
"""
    subprocess.run([zsh, "-f", "-i", "-c", zero_based, "zsh", SNIPPET],
                   check=True, timeout=TIMEOUT, env=env, cwd=run_dir)

    boundary = source + r"""
for sample in 104.999 105 105.001 99; do
    if _rex_status_slow_over_threshold 100 "$sample"; then
        print over
    else
        print within
    fi
done
"""
    samples = subprocess.check_output([zsh, "-f", "-c", boundary], text=True,
                                      timeout=TIMEOUT, env=env, cwd=run_dir)
    expect(samples.splitlines(), ["within", "within", "over", "within"], "five-second cutoff")


def main():
    run_dir = Path(sys.argv[1]).resolve()
    zsh = shutil.which("zsh")
    if zsh is None:
        print("SKIP interactive Zsh completion: zsh is unavailable")
        return 0
    version = subprocess.check_output([zsh, "--version"], text=True, timeout=TIMEOUT).strip()
    directory = run_dir / "interactive-zsh"
    try:
        exercise(zsh, directory)
    except (AssertionError, OSError, EOFError, subprocess.SubprocessError) as exc:
        print(f"FAIL {version}: {exc} (logs: {directory})", file=sys.stderr, flush=True)
        return 1
    print(f"PASS {version}: interactive completion and wrapper cases", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
