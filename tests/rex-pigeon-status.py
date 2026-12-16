#!/usr/bin/env python3
"""Unit, schema-allowlist, and loopback HTTP tests for bin/rex-pigeon-status."""

import hashlib
import hmac
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
BIN = REPO / "bin" / "rex-pigeon-status"


def load_module():
    loader = importlib.machinery.SourceFileLoader("rex_pigeon_status", str(BIN))
    spec = importlib.util.spec_from_loader("rex_pigeon_status", loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


MOD = load_module()

TOXIC_STRINGS = (
    "IgniteIQ",
    "Lytho",
    "AIMS",
    "Latus",
    "lytho-unif-latus",
    "PR #2098",
    "2098",
    "secret-repo",
    "proprietary_handler",
    "/Users/dev/Code/lytho",
)


class PigeonCaptureHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        sig = self.headers.get("X-Pigeon-Signature", "")
        expected = "sha256=" + hmac.new(
            self.server.secret.encode("utf-8"), raw, hashlib.sha256
        ).hexdigest()
        if not hmac.compare_digest(sig, expected):
            self.send_response(401)
            self.end_headers()
            return
        code = self.server.next_status.pop(0) if self.server.next_status else 202
        self.server.deliveries.append(
            {"path": self.path, "raw": raw.decode("utf-8"), "sig": sig, "status": code}
        )
        body = json.dumps({"ok": code < 400}).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class AllowlistSchemaTests(unittest.TestCase):
    def test_valid_session_events_and_heartbeat(self):
        for state in ("working", "idle", "limit_hit", "limit_reset", "exited"):
            ev = {
                "kind": f"rex.session.{state}",
                "host": "mbp",
                "session_id": "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8",
                "harness": "claude-code",
                "state": state,
                "observed_at": "2026-12-16T17:30:00Z",
                "state_changed_at": "2026-12-16T17:29:00Z",
            }
            if state == "limit_hit":
                ev["reset_at"] = "2026-12-16T22:00:00Z"
            if state == "limit_reset":
                ev["previous_state"] = "limit_hit"
            self.assertEqual(MOD.validate_event_payload(ev), ev)

        hb = {
            "kind": "rex.session.heartbeat",
            "host": "mbp",
            "observed_at": "2026-12-16T17:30:00Z",
            "sessions": [
                {
                    "session_id": "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8",
                    "harness": "claude-code",
                    "state": "idle",
                    "state_changed_at": "2026-12-16T17:25:00Z",
                    "observed_at": "2026-12-16T17:30:00Z",
                }
            ],
        }
        self.assertEqual(MOD.validate_event_payload(hb), hb)

    def test_rejects_disallowed_fields_and_values(self):
        base = {
            "kind": "rex.session.idle",
            "host": "mbp",
            "session_id": "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8",
            "harness": "claude-code",
            "state": "idle",
            "observed_at": "2026-12-16T17:30:00Z",
            "state_changed_at": "2026-12-16T17:29:00Z",
        }
        for bad_key in ("label", "title", "msg", "summary", "screen", "cwd", "repo", "pr"):
            bad = dict(base, **{bad_key: "IgniteIQ PR #2098"})
            with self.subTest(bad_key=bad_key):
                with self.assertRaises(ValueError):
                    MOD.validate_event_payload(bad)

        for field, bad_val in (
            ("kind", "rex.session.unknown"),
            ("kind", "rex.session.working"),
            ("state", "blocked"),
            ("harness", "bash"),
            ("host", "bad host!"),
            ("session_id", "session with spaces"),
            ("observed_at", "2026-12-16 17:30:00"),
        ):
            bad = dict(base, **{field: bad_val})
            with self.subTest(field=field, bad_val=bad_val):
                with self.assertRaises(ValueError):
                    MOD.validate_event_payload(bad)

        hb_bad = {
            "kind": "rex.session.heartbeat",
            "host": "mbp",
            "observed_at": "2026-12-16T17:30:00Z",
            "sessions": [
                {
                    "session_id": "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8",
                    "harness": "claude-code",
                    "state": "idle",
                    "state_changed_at": "2026-12-16T17:25:00Z",
                    "observed_at": "2026-12-16T17:30:00Z",
                    "title": "AIMS #2098",
                }
            ],
        }
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(hb_bad)


class EmitterLifecycleTests(unittest.TestCase):
    def setUp(self):
        cache_base = Path.home() / ".cache" / "rex-status"
        cache_base.mkdir(parents=True, exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="pigeon-test-", dir=cache_base)
        self.root = Path(self.tmp.name)
        self.addCleanup(self.tmp.cleanup)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), PigeonCaptureHandler)
        self.server.secret = "pgn_src_test_secret_1234567890"
        self.server.deliveries = []
        self.server.next_status = []
        self.thread = threading.Thread(
            target=self.server.serve_forever, args=(0.05,), daemon=True
        )
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.thread.join)
        self.addCleanup(self.server.shutdown)

        self.url = f"http://127.0.0.1:{self.server.server_port}/api/sources/proj_test/rex-session-status"
        self.secret_file = self.root / "signing-secret"
        self.secret_file.write_text(self.server.secret + "\n", encoding="utf-8")
        os.chmod(self.secret_file, 0o600)
        self.state_dir = self.root / "state"
        self.fixture_file = self.root / "rex-fixture.json"
        self.fake_rex = self.root / "fake-rex"
        self.fake_rex.write_text(
            f"""#!/usr/bin/env python3
import json, sys
from pathlib import Path
doc = json.loads(Path({json.dumps(str(self.fixture_file))}).read_text())
args = [a for a in sys.argv[1:] if a != "--autostart=false"]
if args[:2] == ["ls", "--json"]:
    print(json.dumps({{"sessions": doc["sessions"]}}))
elif args[:2] == ["block", "ls"]:
    sid = args[args.index("-s") + 1]
    print(json.dumps({{"blocks": doc["blocks"].get(sid, [])}}))
elif args[:2] == ["api", "call"]:
    method = args[4]
    bid = json.loads(args[5])["block_id"]
    print(json.dumps(doc[method][bid]))
elif args[:2] == ["block", "capture"]:
    bid = args[args.index("-b") + 1]
    print(doc["capture"].get(bid, ""))
else:
    sys.exit(2)
""",
            encoding="utf-8",
        )
        os.chmod(self.fake_rex, 0o700)

    def write_fixture(
        self,
        *,
        present=True,
        ps_state="working",
        capture_text="working on PR #2098 in /Users/dev/Code/lytho",
        last_exit=None,
        fg_name="login",
    ):
        sid = "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8"
        bid = "block:01a251fd-26a8-7ad5-bfb2-08c4840dc404"
        sessions = (
            [{"session_id": sid, "label": "IgniteIQ PR Fleet Latus AIMS #2098"}]
            if present
            else []
        )
        blocks = (
            {
                sid: [
                    {
                        "block_id": bid,
                        "label": "lytho-unif-latus",
                        "creator_name": "com.superlogical.terminal",
                    }
                ]
            }
            if present
            else {}
        )
        records = (
            [
                {
                    "state": ps_state,
                    "app": "claude-code",
                    "effective_app": "claude-code",
                    "title": "Rebase AIMS PR #2098 in lytho-unif-latus",
                    "msg": "secret-repo proprietary_handler",
                    "updated_at": "2026-12-16T17:00:00Z",
                }
            ]
            if ps_state is not None
            else []
        )
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": sessions,
                    "blocks": blocks,
                    "com.superlogical.terminal.program_status": {
                        bid: {"records": records}
                    },
                    "com.superlogical.terminal.process": {
                        bid: {
                            "foreground": {
                                "name": fg_name,
                                "cwd": "/Users/dev/Code/lytho-unif-latus",
                            },
                            "child": {"name": "login"},
                            "last_exit": last_exit,
                        }
                    },
                    "capture": {bid: capture_text},
                }
            ),
            encoding="utf-8",
        )

    def run_emitter(self, *extra):
        env = dict(os.environ, REX_PIGEON_DISABLE_QUOTAS="1")
        return subprocess.run(
            [
                sys.executable,
                "-I",
                str(BIN),
                "--rex-bin",
                str(self.fake_rex),
                "--source-url",
                self.url,
                "--secret-file",
                str(self.secret_file),
                "--state-dir",
                str(self.state_dir),
                "--host",
                "mbp",
                "--heartbeat-interval",
                "3600",
                *extra,
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )

    def assert_no_toxic_leaks(self, text: str):
        for toxic in TOXIC_STRINGS:
            self.assertNotIn(toxic, text)

    def test_full_lifecycle_and_hard_boundary(self):
        # 1. Working + initial heartbeat
        self.write_fixture(ps_state="working")
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(len(self.server.deliveries), 2)
        first = json.loads(self.server.deliveries[0]["raw"])
        hb = json.loads(self.server.deliveries[1]["raw"])
        self.assertEqual(first["kind"], "rex.session.working")
        self.assertEqual(first["harness"], "claude-code")
        self.assertEqual(hb["kind"], "rex.session.heartbeat")
        self.assertEqual(len(hb["sessions"]), 1)

        # 2. Steady state within heartbeat window -> emits nothing
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(len(self.server.deliveries), 2)

        # 3. Idle
        self.write_fixture(ps_state="idle", capture_text="IgniteIQ AIMS prompt > ")
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(len(self.server.deliveries), 3)
        self.assertEqual(
            json.loads(self.server.deliveries[2]["raw"])["kind"], "rex.session.idle"
        )

        # 4. Limit hit detected from in-memory tail without leaking text
        self.write_fixture(
            ps_state="idle",
            capture_text="Latus PR #2098\nYou've hit your limit · resets 11am",
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(len(self.server.deliveries), 4)
        self.assertEqual(
            json.loads(self.server.deliveries[3]["raw"])["kind"],
            "rex.session.limit_hit",
        )

        # 5. Limit reset when banner clears / session becomes idle or working
        self.write_fixture(ps_state="idle", capture_text="Ready for next prompt")
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(len(self.server.deliveries), 5)
        reset_ev = json.loads(self.server.deliveries[4]["raw"])
        self.assertEqual(reset_ev["kind"], "rex.session.limit_reset")
        self.assertEqual(reset_ev["previous_state"], "limit_hit")

        # 6. Session exited
        self.write_fixture(present=False)
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(len(self.server.deliveries), 6)
        self.assertEqual(
            json.loads(self.server.deliveries[5]["raw"])["kind"], "rex.session.exited"
        )

        # Verify ALL payloads pass allowlist and zero toxic leaks exist anywhere.
        for d in self.server.deliveries:
            MOD.validate_event_payload(json.loads(d["raw"]))
            self.assert_no_toxic_leaks(d["raw"])
        state_text = (self.state_dir / "pigeon-state.json").read_text(encoding="utf-8")
        self.assert_no_toxic_leaks(state_text)

    def test_retry_on_503_and_401_and_404_drop_and_permissions(self):
        self.write_fixture(ps_state="working")
        self.server.next_status = [503, 401]
        res = self.run_emitter()
        self.assertEqual(res.returncode, 1)
        res_401 = self.run_emitter()
        self.assertEqual(res_401.returncode, 1)
        # Retry on next tick delivers original event and queued heartbeat.
        res2 = self.run_emitter()
        self.assertEqual(res2.returncode, 0, res2.stderr)
        self.assertEqual([d["status"] for d in self.server.deliveries], [503, 401, 202, 202])
        self.assertEqual(self.server.deliveries[0]["raw"], self.server.deliveries[2]["raw"])
        accepted = [json.loads(d["raw"])["kind"] for d in self.server.deliveries if d["status"] == 202]
        self.assertEqual(accepted, ["rex.session.working", "rex.session.heartbeat"])

        # 404 unregistered handler drops cleanly with exit 0.
        self.write_fixture(ps_state="idle", capture_text="prompt > ")
        self.server.next_status = [404]
        res_404 = self.run_emitter()
        self.assertEqual(res_404.returncode, 0, res_404.stderr)

        os.chmod(self.secret_file, 0o644)
        res_perm = self.run_emitter()
        self.assertEqual(res_perm.returncode, 1)

        self.secret_file.unlink()
        res_missing = self.run_emitter()
        self.assertEqual(res_missing.returncode, 0)
        res_req = self.run_emitter("--require-secret")
        self.assertEqual(res_req.returncode, 1)

    def test_interactive_shell_exit_script_ancestors_and_multiblock_resilience(self):
        # Node/Bun harness detected via script + ancestors while child tool runs.
        sid = "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8"
        b1 = "block:01a251fd-26a8-7ad5-bfb2-08c4840dc401"
        b2 = "block:01a251fd-26a8-7ad5-bfb2-08c4840dc402"
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "IgniteIQ"}],
                    "blocks": {
                        sid: [
                            {"block_id": b1, "creator_name": "com.superlogical.terminal"},
                            {"block_id": b2, "creator_name": "com.superlogical.terminal"},
                        ]
                    },
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": []},
                        b2: {"records": [{"state": "idle", "app": "claude-code"}]},
                    },
                    "com.superlogical.terminal.process": {
                        b1: {
                            "foreground": {"pid": 300, "name": "pytest"},
                            "ancestors": [{"pid": 200, "name": "node", "script": "/usr/local/bin/codex"}],
                            "child": {"pid": 100, "name": "zsh"},
                            "last_exit": None,
                        },
                        b2: {
                            "foreground": {"pid": 400, "name": "login"},
                            "child": {"pid": 400, "name": "login"},
                            "last_exit": None,
                        },
                    },
                    "capture": {b1: "", b2: ""},
                }
            ),
            encoding="utf-8",
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        kinds = [json.loads(d["raw"])["kind"] for d in self.server.deliveries]
        self.assertEqual(kinds, ["rex.session.working", "rex.session.heartbeat"])

        # Block 1 exits back to bare zsh prompt while Block 2 stays idle -> session stays idle (not exited).
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "IgniteIQ"}],
                    "blocks": {
                        sid: [
                            {"block_id": b1, "creator_name": "com.superlogical.terminal"},
                            {"block_id": b2, "creator_name": "com.superlogical.terminal"},
                        ]
                    },
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": [{"state": "done", "app": "codex"}]},
                        b2: {"records": [{"state": "idle", "app": "claude-code"}]},
                    },
                    "com.superlogical.terminal.process": {
                        b1: {
                            "foreground": {"pid": 100, "name": "zsh"},
                            "child": {"pid": 100, "name": "zsh"},
                            "last_exit": None,
                        },
                        b2: {
                            "foreground": {"pid": 400, "name": "login"},
                            "child": {"pid": 400, "name": "login"},
                            "last_exit": None,
                        },
                    },
                    "capture": {b1: "", b2: ""},
                }
            ),
            encoding="utf-8",
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(json.loads(self.server.deliveries[-1]["raw"])["kind"], "rex.session.idle")

        # Now Block 2 also exits back to bare zsh prompt with stale idle record -> emits exited.
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "IgniteIQ"}],
                    "blocks": {
                        sid: [
                            {"block_id": b1, "creator_name": "com.superlogical.terminal"},
                            {"block_id": b2, "creator_name": "com.superlogical.terminal"},
                        ]
                    },
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": [{"state": "done", "app": "codex"}]},
                        b2: {"records": [{"state": "idle", "app": "claude-code"}]},
                    },
                    "com.superlogical.terminal.process": {
                        b1: {"foreground": {"pid": 100, "name": "zsh"}, "child": {"pid": 100, "name": "zsh"}, "last_exit": None},
                        b2: {"foreground": {"pid": 500, "name": "zsh"}, "child": {"pid": 500, "name": "zsh"}, "last_exit": None},
                    },
                    "capture": {b1: "", b2: ""},
                }
            ),
            encoding="utf-8",
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(json.loads(self.server.deliveries[-1]["raw"])["kind"], "rex.session.exited")

        # Corrupted non-dict state file recovers cleanly without crashing.
        (self.state_dir / "pigeon-state.json").write_text("[]", encoding="utf-8")
        self.write_fixture(ps_state="working")
        res_corrupt = self.run_emitter()
        self.assertEqual(res_corrupt.returncode, 0, res_corrupt.stderr)

        # ISO timestamp parsing works for RFC3339Nano strings.
        self.assertIsNotNone(MOD.parse_iso_epoch("2026-12-16T17:30:00.123456789Z"))

        # macOS login -> zsh bare shell prompt with retained program_status transitions to exited.
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "IgniteIQ"}],
                    "blocks": {sid: [{"block_id": b1, "creator_name": "com.superlogical.terminal"}]},
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": [{"state": "idle", "app": "claude-code"}]}
                    },
                    "com.superlogical.terminal.process": {
                        b1: {
                            "foreground": {"pid": 101, "name": "zsh"},
                            "ancestors": None,
                            "child": {"pid": 100, "name": "login"},
                            "last_exit": None,
                        }
                    },
                    "capture": {b1: ""},
                }
            ),
            encoding="utf-8",
        )
        res_mac = self.run_emitter()
        self.assertEqual(res_mac.returncode, 0, res_mac.stderr)
        self.assertEqual(json.loads(self.server.deliveries[-1]["raw"])["kind"], "rex.session.exited")


if __name__ == "__main__":
    unittest.main(verbosity=2)
