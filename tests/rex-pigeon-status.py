#!/usr/bin/env python3
"""Unit, schema-allowlist, and loopback HTTP tests for bin/rex-pigeon-status."""

import hashlib
import hmac
import importlib.machinery
import importlib.util
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
BIN = REPO / "bin" / "rex-pigeon-status"


def load_module():
    prev_dont_write = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        loader = importlib.machinery.SourceFileLoader("rex_pigeon_status", str(BIN))
        spec = importlib.util.spec_from_loader("rex_pigeon_status", loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        return mod
    finally:
        sys.dont_write_bytecode = prev_dont_write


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
        if 300 <= code < 400:
            self.send_header("Location", "/login")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


    def do_GET(self):
        self.server.gets.append(self.path)
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()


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


class LimitDetectionTests(unittest.TestCase):
    AGY_BANNER_SINGLE = (
        "⚠ Third-party quota reached. Please switch to Gemini models or upgrade "
        "your subscription to increase your limits. Resets in 162h45m28s.\n"
        "Error ID: fa97be9d-7bdc-43dc-93c8-d42fb7e8d7c1-121"
    )
    AGY_BANNER_WRAPPED = (
        "⚠ Third-party quota reached. Please switch to\n"
        "Gemini models or upgrade your subscription to\n"
        "increase your limits. Resets in 162h45m28s.\n"
        "Error ID: fa97be9d-7bdc-43dc-93c8-d42fb7e8d7c1-\n"
        "121"
    )
    CODEX_BANNER = (
        "■ You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to\n"
        "purchase more credits or try again at Dec 21st, 2026 3:56 PM."
    )

    def test_limit_regex_matches_agy_claude_gemini_and_codex_banners(self):
        positives = [
            self.AGY_BANNER_SINGLE,
            self.AGY_BANNER_WRAPPED,
            "Third-party quota reached.",
            "Please switch to Gemini models",
            "Please switch to\nGemini models or upgrade your subscription",
            "Quota reached.",
            "Model quota reached — try again later",
            self.CODEX_BANNER,
            "You've hit your usage limit",
            "You've hit your 5-hour limit",
            "You've hit your weekly limit",
            "You have hit your limit",
            "You exceeded your current quota, please check your plan and billing details.",
            "Usage limit reached",
            "You've hit your limit · resets 11am",
            "Claude AI usage limit reached",
            "You've reached your 5-hour limit",
            "You have reached your daily quota",
            "You're out of extra usage",
            "Rate limit exceeded",
            "Rate limit reached",
            "Quota exhausted",
            "Quota exceeded",
            "API Error 429: RESOURCE_EXHAUSTED",
            "You have exhausted your capacity on this model",
            "Out of credits",
        ]
        for sample in positives:
            with self.subTest(sample=sample):
                self.assertIsNotNone(MOD.LIMIT_RE.search(sample))

    def test_limit_regex_avoids_ordinary_prose_false_positives(self):
        negatives = [
            "*(Note: worker hit the weekly Claude third-party quota after already finishing)*",
            "> You hit the Claude third-party quota and are now on Gemini 4 Neon.",
            "Check your quota settings in the dashboard",
            "Increase your disk quota before running builds",
            "We switched to Gemini models for faster reviews",
            "The API enforces a rate limit of 60 requests per minute",
            "Retry limit reached on background worker",
            "OSError: [Errno 122] Disk quota exceeded",
            "check quota\n\nreached the milestone",
            "quota_status = ok",
        ]
        for sample in negatives:
            with self.subTest(sample=sample):
                self.assertIsNone(MOD.LIMIT_RE.search(sample))

    def test_parse_reset_in_seconds(self):
        self.assertEqual(
            MOD.parse_reset_in_seconds(self.AGY_BANNER_SINGLE),
            162 * 3600 + 45 * 60 + 28,
        )
        self.assertEqual(
            MOD.parse_reset_in_seconds(self.AGY_BANNER_WRAPPED),
            162 * 3600 + 45 * 60 + 28,
        )
        self.assertEqual(MOD.parse_reset_in_seconds("Resets in 2h 30m"), 9000)
        self.assertEqual(MOD.parse_reset_in_seconds("Resets in\n1d 4h 5m 6s"), 101106)
        self.assertEqual(
            MOD.parse_reset_in_seconds("Resets in 162h\n45m28s."),
            162 * 3600 + 45 * 60 + 28,
        )
        self.assertEqual(
            MOD.parse_reset_in_seconds("Resets in 1d\n4h\n5m\n6s"),
            101106,
        )
        self.assertEqual(
            MOD.parse_reset_in_seconds("Resets in 162h46m8s.\nResets in 162h44m43s."),
            162 * 3600 + 44 * 60 + 43,
        )
        self.assertIsNone(MOD.parse_reset_in_seconds("Resets in 5 months"))
        self.assertIsNone(MOD.parse_reset_in_seconds("Resets in 0s"))
        self.assertIsNone(MOD.parse_reset_in_seconds(self.CODEX_BANNER))

    def test_parse_reset_in_seconds_bounds_untrusted_digit_runs(self):
        self.assertIsNone(MOD.parse_reset_in_seconds("Resets in " + "9" * 5000 + "s"))
        self.assertIsNone(MOD.parse_reset_in_seconds("Resets in " + "9" * 10 + "h"))
        self.assertEqual(MOD.parse_reset_in_seconds("Resets in " + "0" * 5000 + "1s"), 1)
        self.assertEqual(MOD.parse_reset_in_seconds("Resets in 365d"), 365 * 86400)
        self.assertIsNone(MOD.parse_reset_in_seconds("Resets in 365d 1s"))
        self.assertIsNone(MOD.parse_reset_in_seconds("Resets in"))
        self.assertIsNone(MOD.parse_reset_in_seconds(""))
        self.assertIsNone(MOD.parse_reset_in_seconds(None))

    def test_resolve_banner_reset_at_canonicalizes_and_prevents_drift(self):
        t0 = 1797485000
        delta = 162 * 3600 + 45 * 60 + 28
        first = MOD.resolve_banner_reset_at(delta, None, None, t0)
        self.assertEqual(first, MOD.utc_iso(t0 + delta))
        # 60s later while still in limit_hit: must stay pinned to t0 + delta, not drift.
        prev = {"state": "limit_hit", "reset_at": first}
        second = MOD.resolve_banner_reset_at(delta, None, prev, t0 + 60)
        self.assertEqual(second, first)
        # Non-canonical ISO stored in state is canonicalized to UTC Z format.
        non_canonical = {"state": "limit_hit", "reset_at": "2026-12-23T12:00:00.123456+00:00"}
        canon = MOD.resolve_banner_reset_at(delta, None, non_canonical, t0)
        self.assertEqual(canon, "2026-12-23T12:00:00Z")
        # Once previous reset_at is in the past, recompute from now + delta.
        expired = {"state": "limit_hit", "reset_at": MOD.utc_iso(t0 - 10)}
        recomputed = MOD.resolve_banner_reset_at(3600, None, expired, t0)
        self.assertEqual(recomputed, MOD.utc_iso(t0 + 3600))

    def test_fold_program_status_split_title_msg_and_effective_app_fallback(self):
        state, harness, limit_hit, all_done, reset_in_s = MOD.fold_program_status(
            [
                {
                    "state": "error",
                    "effective_app": "node",
                    "app": "antigravity",
                    "title": "Third-party quota reached",
                    "msg": "Resets in 162h45m28s.",
                }
            ]
        )
        self.assertEqual(state, "idle")
        self.assertEqual(harness, "agy")
        self.assertTrue(limit_hit)
        self.assertFalse(all_done)
        self.assertEqual(reset_in_s, 162 * 3600 + 45 * 60 + 28)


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
        self.server.gets = []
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
        # Keep the developer's own pigeon.json and REX_PIGEON_* settings out of the run.
        env = {k: v for k, v in os.environ.items() if not k.startswith("REX_PIGEON_")}
        env.update(
            XDG_CONFIG_HOME=str(self.root / "xdg-config"),
            XDG_STATE_HOME=str(self.root / "xdg-state"),
            REX_PIGEON_DISABLE_QUOTAS="1",
            REX_PIGEON_DISABLE_BOARD_STARVED="1",
            REX_PIGEON_DISABLE_PLUGINS_HEALTH="1",
        )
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
        self.assertIn("expected 0600", res_perm.stderr)
        self.assertNotIn(self.server.secret, res_perm.stderr)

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

        # The shell stays open: exited is reported once, not on every later poll.
        delivered = len(self.server.deliveries)
        for _ in range(2):
            res_again = self.run_emitter()
            self.assertEqual(res_again.returncode, 0, res_again.stderr)
        self.assertEqual(len(self.server.deliveries), delivered)

    def write_two_block_fixture(self, *, b1_status, b1_process, b2_status, b2_process):
        """One session, two blocks. A None document makes that RPC exit nonzero."""
        sid = "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8"
        b1, b2 = "block:one", "block:two"
        rpc = {
            "com.superlogical.terminal.program_status": {b1: b1_status, b2: b2_status},
            "com.superlogical.terminal.process": {b1: b1_process, b2: b2_process},
        }
        doc = {
            "sessions": [{"session_id": sid}],
            "blocks": {sid: [{"block_id": b1}, {"block_id": b2}]},
            "capture": {},
        }
        for method, by_block in rpc.items():
            doc[method] = {bid: d for bid, d in by_block.items() if d is not None}
        self.fixture_file.write_text(json.dumps(doc), encoding="utf-8")

    def delivered_kinds(self):
        return [json.loads(d["raw"])["kind"] for d in self.server.deliveries]

    def test_malformed_tracked_timestamps_do_not_wedge_every_run(self):
        sid = "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8"
        good = "2026-12-16T17:00:00Z"
        self.state_dir.mkdir(parents=True)
        self.write_fixture(ps_state="working")
        for field, bad in (("state_changed_at", None), ("state_changed_at", "yesterday")):
            with self.subTest(field=field, bad=bad):
                entry = {"harness": "claude-code", "state": "working", "state_changed_at": good, field: bad}
                (self.state_dir / "pigeon-state.json").write_text(
                    json.dumps({"last_heartbeat_at": 0, "sessions": {sid: entry}, "pending": []}),
                    encoding="utf-8",
                )
                res = self.run_emitter()
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(self.delivered_kinds()[-1], "rex.session.heartbeat")

    def test_unreadable_block_does_not_report_the_session_exited(self):
        claude = {"foreground": {"pid": 2, "name": "claude"}, "child": {"pid": 1, "name": "zsh"}}
        shell = {"foreground": {"pid": 9, "name": "zsh"}, "child": {"pid": 9, "name": "zsh"}}
        working = {"records": [{"state": "working", "app": "claude-code"}]}
        self.write_two_block_fixture(
            b1_status=working, b1_process=claude, b2_status={"records": []}, b2_process=shell
        )
        self.assertEqual(self.run_emitter().returncode, 0)
        before = self.delivered_kinds()
        self.assertEqual(before, ["rex.session.working", "rex.session.heartbeat"])

        # Both queries for the harness block fail while the plain shell beside it answers.
        self.write_two_block_fixture(
            b1_status=None, b1_process=None, b2_status={"records": []}, b2_process=shell
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.delivered_kinds(), before)

        # Once it answers again, a real exit is still reported.
        self.write_two_block_fixture(
            b1_status={"records": []}, b1_process=shell, b2_status={"records": []}, b2_process=shell
        )
        self.assertEqual(self.run_emitter().returncode, 0)
        self.assertEqual(self.delivered_kinds(), [*before, "rex.session.exited"])

    def test_failed_program_status_query_does_not_flap_a_tracked_session(self):
        claude = {"foreground": {"pid": 2, "name": "claude"}, "child": {"pid": 1, "name": "zsh"}}
        shell = {"foreground": {"pid": 9, "name": "zsh"}, "child": {"pid": 9, "name": "zsh"}}
        for msg, first in (("", "rex.session.idle"), ("Usage limit reached", "rex.session.limit_hit")):
            with self.subTest(first=first):
                self.server.deliveries.clear()
                state_file = self.state_dir / "pigeon-state.json"
                state_file.unlink(missing_ok=True)
                self.write_two_block_fixture(
                    b1_status={"records": [{"state": "idle", "app": "claude-code", "msg": msg}]},
                    b1_process=claude, b2_status={"records": []}, b2_process=shell,
                )
                self.assertEqual(self.run_emitter().returncode, 0)
                before = self.delivered_kinds()
                self.assertEqual(before, [first, "rex.session.heartbeat"])
                self.write_two_block_fixture(
                    b1_status=None, b1_process=claude, b2_status={"records": []}, b2_process=shell
                )
                self.assertEqual(self.run_emitter().returncode, 0)
                self.assertEqual(self.delivered_kinds(), before)

    def test_unparseable_source_url_is_a_usage_error(self):
        self.write_fixture(ps_state="working")
        for url in ("http://[::1/x", "http://127.0.0.1:port/x", "https://:443/x", "http://127.0.0.1/\u00e9"):
            with self.subTest(url=url):
                res = self.run_emitter("--source-url", url)
                self.assertEqual(res.returncode, 2, res.stderr)
                self.assertEqual(res.stderr, "rex-pigeon-status: invalid source URL\n")

    def test_detector_event_survives_a_failed_state_write(self):
        self.write_fixture(present=False)
        bin_dir = self.root / "plugin-bin"
        bin_dir.mkdir()
        broken = bin_dir / "rex-omni"
        broken.write_text("#!/bin/sh\nexit 2\n", encoding="utf-8")
        broken.chmod(0o700)
        argv = [
            "--rex-bin", str(self.fake_rex), "--source-url", self.url,
            "--secret-file", str(self.secret_file), "--state-dir", str(self.state_dir),
            "--host", "mbp", "--disable-board-starved",
            "--plugins-bin-dir", str(bin_dir), "--plugins-init-lua", str(self.root / "none.lua"),
        ]
        env = {
            "PATH": os.environ["PATH"], "HOME": str(self.root),
            "XDG_CONFIG_HOME": str(self.root / "xdg-config"), "REX_PIGEON_DISABLE_QUOTAS": "1",
        }
        blocker = self.state_dir / "pigeon-state.new"
        blocker.mkdir(parents=True)
        run = [sys.executable, "-I", str(BIN), *argv]
        first = subprocess.run(run, env=env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(first.returncode, 0)
        blocker.rmdir()
        # The debounce record must not claim an alert that was never queued.
        second = subprocess.run(run, env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertIn("rex.plugins.unhealthy", self.delivered_kinds())

    def test_unreadable_block_beside_a_shell_is_not_an_exit(self):
        # The harness pane's queries fail for one poll (timeout) while a plain shell pane in the
        # same session answers. The shell must not make the session look exited.
        self.write_fixture(ps_state="working", fg_name="claude")
        doc = json.loads(self.fixture_file.read_text(encoding="utf-8"))
        (sid,) = doc["blocks"]
        (harness_bid,) = doc["capture"]
        shell_bid = "block:01a251fd-26a8-7ad5-bfb2-08c4840dc405"
        shell = {"pid": 7, "name": "zsh"}
        doc["blocks"][sid].append({"block_id": shell_bid, "creator_name": "com.superlogical.terminal"})
        doc["com.superlogical.terminal.program_status"][shell_bid] = {"records": []}
        doc["com.superlogical.terminal.process"][shell_bid] = {
            "foreground": shell, "child": shell, "last_exit": None,
        }
        self.fixture_file.write_text(json.dumps(doc), encoding="utf-8")
        self.assertEqual(self.run_emitter().returncode, 0)
        kinds = [json.loads(d["raw"])["kind"] for d in self.server.deliveries]
        self.assertEqual(kinds, ["rex.session.working", "rex.session.heartbeat"])

        broken = json.loads(json.dumps(doc))
        for method in ("program_status", "process"):
            # The fake exits nonzero for a block it has no answer for.
            del broken[f"com.superlogical.terminal.{method}"][harness_bid]
        for step in (broken, doc):
            self.fixture_file.write_text(json.dumps(step), encoding="utf-8")
            res = self.run_emitter()
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(len(self.server.deliveries), 2, self.server.deliveries[2:])
    def test_never_tracked_exited_shell_is_not_reported(self):
        self.write_fixture(ps_state="idle", last_exit=0)
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        kinds = [json.loads(d["raw"])["kind"] for d in self.server.deliveries]
        self.assertEqual(kinds, ["rex.session.heartbeat"])
        self.assertEqual(json.loads(self.server.deliveries[0]["raw"])["sessions"], [])

    def test_redirect_is_retried_without_following(self):
        self.write_fixture(ps_state="working")
        for code in (301, 302, 303):
            self.server.next_status = [code]
            res = self.run_emitter()
            self.assertEqual(res.returncode, 1, res.stderr)
            self.assertIn(f"HTTP {code}", res.stderr)
        self.assertEqual(self.server.gets, [])
        state = json.loads((self.state_dir / "pigeon-state.json").read_text(encoding="utf-8"))
        self.assertEqual(
            [ev["kind"] for ev in state["pending"]],
            ["rex.session.working", "rex.session.heartbeat"],
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            [d["status"] for d in self.server.deliveries], [301, 302, 303, 202, 202]
        )

    def test_poisoned_state_file_recovers(self):
        gone = "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d0aaa"
        self.state_dir.mkdir(parents=True)
        (self.state_dir / "pigeon-state.json").write_text(
            json.dumps(
                {
                    "last_heartbeat_at": 0,
                    "sessions": {
                        "s1": "x",
                        gone: {"harness": "gemini", "state": "working"},
                        "bad id!": {"harness": "codex", "state": "idle"},
                    },
                    "pending": [
                        {
                            "kind": "rex.session.idle",
                            "host": "mbp",
                            "session_id": gone,
                            "harness": [],
                            "state": "idle",
                            "observed_at": "2026-12-16T17:00:00Z",
                            "state_changed_at": "2026-12-16T17:00:00Z",
                        },
                        "not an event",
                    ],
                }
            ),
            encoding="utf-8",
        )
        self.write_fixture(ps_state="working")
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("Traceback", res.stderr)
        self.assertEqual(res.stderr.count("schema rejection"), 2)
        kinds = [json.loads(d["raw"])["kind"] for d in self.server.deliveries]
        self.assertEqual(kinds, ["rex.session.working", "rex.session.heartbeat"])
        state = json.loads((self.state_dir / "pigeon-state.json").read_text(encoding="utf-8"))
        self.assertEqual(state["pending"], [])
        self.assertEqual(len(state["sessions"]), 1)

    def test_missing_rex_and_missing_explicit_config_fail_loudly(self):
        self.write_fixture(ps_state="working")
        res = self.run_emitter("--rex-bin", str(self.root / "no-such-rex"))
        self.assertEqual(res.returncode, 1)
        self.assertIn("rex not found", res.stderr)

        res = self.run_emitter("--config", str(self.root / "no-such.json"))
        self.assertEqual(res.returncode, 2)
        self.assertIn("config file not found", res.stderr)
        self.assertEqual(self.server.deliveries, [])

    def test_negative_intervals_are_usage_errors(self):
        self.write_fixture(ps_state="working")
        cases = (
            (("--triage", "--stale-days", "-1"), "negative triage interval"),
            (("--triage", "--away-min-seconds", "-1"), "negative triage interval"),
            (("--heartbeat-interval", "-1"), "negative heartbeat interval"),
            (("--board-idle-threshold", "-1"), "--board-idle-threshold must be non-negative"),
            (("--board-debounce", "-1"), "--board-debounce must be non-negative"),
            (("--board-cache-ttl", "-1"), "--board-cache-ttl must be non-negative"),
            (("--plugins-check-interval", "-1"), "--plugins-check-interval must be non-negative"),
            (("--plugins-reminder-interval", "-1"), "--plugins-reminder-interval must be non-negative"),
        )
        for extra, message in cases:
            with self.subTest(extra=extra):
                res = self.run_emitter(*extra)
                self.assertEqual(res.returncode, 2, res.stderr)
                self.assertIn(message, res.stderr)
                self.assertNotIn("Traceback", res.stderr)
        self.assertEqual(self.server.deliveries, [])

    def test_mistyped_config_values_fall_back_with_a_warning(self):
        self.write_fixture(ps_state="working")
        config = self.root / "pigeon.json"
        config.write_text(
            json.dumps(
                {
                    "state_dir": 7,
                    "secret_file": ["x"],
                    "rex_bin": {"a": 1},
                    "board_starved": {"project_number": "five", "idle_threshold_s": None},
                    "plugins_health": {"timeout_s": "8s", "check_interval_s": -1, "init_lua": 3},
                }
            ),
            encoding="utf-8",
        )
        res = self.run_emitter("--config", str(config))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("Traceback", res.stderr)
        self.assertEqual(len(self.server.deliveries), 2)

        config.write_text("{not json", encoding="utf-8")
        res = self.run_emitter("--config", str(config))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("ignoring unreadable config", res.stderr)

        with mock.patch("sys.stderr"):
            self.assertEqual(MOD._cfg_int({"k": "15m"}, "k", 900), 900)
            self.assertEqual(MOD._cfg_int({"k": None}, "k", 900), 900)
            self.assertEqual(MOD._cfg_int({"k": True}, "k", 900), 900)
        self.assertEqual(MOD._cfg_int({"k": 60}, "k", 900), 60)
        self.assertEqual(MOD._cfg_int({}, "k", 900), 900)
        self.assertEqual(MOD.sanitize_host("build.box.example"), "build")
        self.assertTrue(MOD.HOST_RE.fullmatch(MOD.sanitize_host(5)))

    def test_sigterm_unwinds_and_stops_the_rex_child(self):
        pid_file = self.root / "rex.pid"
        slow_rex = self.root / "slow-rex"
        slow_rex.write_text(
            "#!/usr/bin/env python3\n"
            "import os, time\n"
            f"open({json.dumps(str(pid_file))}, 'w').write(str(os.getpid()))\n"
            "time.sleep(30)\n",
            encoding="utf-8",
        )
        os.chmod(slow_rex, 0o700)
        proc = subprocess.Popen(
            [
                sys.executable, "-I", str(BIN), "--dry-run",
                "--rex-bin", str(slow_rex), "--state-dir", str(self.state_dir),
                "--disable-board-starved", "--disable-plugins-health",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 8
            while not (pid_file.exists() and pid_file.read_text()) and time.monotonic() < deadline:
                time.sleep(0.05)
            rex_pid = int(pid_file.read_text())
            proc.send_signal(signal.SIGTERM)
            _, stderr = proc.communicate(timeout=8)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
        # 143, not -15: the handler exits through finally blocks instead of dying in place.
        self.assertEqual(proc.returncode, 143, stderr)
        self.assertNotIn("Traceback", stderr)
        deadline = time.monotonic() + 3
        alive = True
        while alive and time.monotonic() < deadline:
            try:
                os.kill(rex_pid, 0)
                time.sleep(0.05)
            except ProcessLookupError:
                alive = False
        self.assertFalse(alive, "rex child outlived SIGTERM")

    def test_agy_first_observation_and_no_repeat_spam_or_reset_drift(self):
        sid = "session:01a27b2c-9a8d-7e6a-a7c3-765343b3bcb8"
        bid = "block:01a27b2c-9a8e-7189-b78d-de84ba10b135"
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "IgniteIQ agy-e2e"}],
                    "blocks": {
                        sid: [{"block_id": bid, "creator_name": "com.superlogical.terminal"}]
                    },
                    "com.superlogical.terminal.program_status": {
                        bid: {
                            "records": [
                                {
                                    "state": "idle",
                                    "app": "antigravity",
                                    "effective_app": "antigravity",
                                }
                            ]
                        }
                    },
                    "com.superlogical.terminal.process": {
                        bid: {
                            "foreground": {"pid": 4035820, "name": "antigravity"},
                            "child": {"pid": 4035820, "name": "antigravity"},
                            "last_exit": None,
                        }
                    },
                    "capture": {
                        bid: (
                            "Latus PR #2098\n"
                            "⚠ Third-party quota reached. Please switch to\n"
                            "Gemini models or upgrade your subscription to\n"
                            "increase your limits. Resets in 162h45m28s.\n"
                            "Error ID: fa97be9d-7bdc-43dc-93c8-d42fb7e8d7c1-\n"
                            "121\n"
                            ">\n"
                        )
                    },
                }
            ),
            encoding="utf-8",
        )

        # First observation directly in limit_hit emits rex.session.limit_hit + heartbeat.
        res1 = self.run_emitter()
        self.assertEqual(res1.returncode, 0, res1.stderr)
        self.assertEqual(len(self.server.deliveries), 2)
        ev1 = json.loads(self.server.deliveries[0]["raw"])
        self.assertEqual(ev1["kind"], "rex.session.limit_hit")
        self.assertEqual(ev1["harness"], "agy")
        self.assertEqual(ev1["state"], "limit_hit")
        self.assertNotIn("previous_state", ev1)
        self.assertIn("reset_at", ev1)
        expected_delta = 162 * 3600 + 45 * 60 + 28
        obs_epoch = MOD.parse_iso_epoch(ev1["observed_at"])
        reset_epoch = MOD.parse_iso_epoch(ev1["reset_at"])
        self.assertIsNotNone(obs_epoch)
        self.assertIsNotNone(reset_epoch)
        self.assertLessEqual(abs((reset_epoch - obs_epoch) - expected_delta), 2)
        MOD.validate_event_payload(ev1)
        self.assert_no_toxic_leaks(self.server.deliveries[0]["raw"])

        state_after_first = json.loads(
            (self.state_dir / "pigeon-state.json").read_text(encoding="utf-8")
        )
        first_reset_at = state_after_first["sessions"][sid]["reset_at"]
        self.assertEqual(first_reset_at, ev1["reset_at"])

        # Subsequent poll while banner persists must NOT emit repeat limit_hit.
        res2 = self.run_emitter()
        self.assertEqual(res2.returncode, 0, res2.stderr)
        self.assertEqual(len(self.server.deliveries), 2)

        # Deterministic clock-advancing check (+60s) proves reset_at does not drift.
        t0 = 1797485000
        mem_state = {"sessions": {}, "pending": [], "last_heartbeat_at": t0}
        prev_disable = os.environ.get("REX_PIGEON_DISABLE_QUOTAS")
        os.environ["REX_PIGEON_DISABLE_QUOTAS"] = "1"
        try:
            evs_t0 = MOD.evaluate_once(
                str(self.fake_rex), mem_state, "omarchy", t0, heartbeat_interval=3600
            )
            self.assertEqual([e["kind"] for e in evs_t0], ["rex.session.limit_hit"])
            self.assertEqual(evs_t0[0]["reset_at"], MOD.utc_iso(t0 + expected_delta))
            evs_t1 = MOD.evaluate_once(
                str(self.fake_rex), mem_state, "omarchy", t0 + 60, heartbeat_interval=3600
            )
            self.assertEqual(evs_t1, [])
            self.assertEqual(
                mem_state["sessions"][sid]["reset_at"], MOD.utc_iso(t0 + expected_delta)
            )
        finally:
            if prev_disable is None:
                os.environ.pop("REX_PIGEON_DISABLE_QUOTAS", None)
            else:
                os.environ["REX_PIGEON_DISABLE_QUOTAS"] = prev_disable

    def test_idle_and_working_to_limit_hit_for_agy_and_codex_and_multiblock(self):
        sid_agy = "session:01a27b2c-9b3d-7062-af40-dd07a52d62f9"
        bid_agy_idle = "block:01a27b2c-9b3d-7211-a53f-5dea44d47ae1"
        bid_agy_quota = "block:01a27b2c-9b3d-7211-a53f-5dea44d47ae2"
        sid_codex = "session:01a2786c-5e34-75f4-abcd-4d1f48b0ec5d"
        bid_codex = "block:01a2786c-5e34-75f4-abcd-4d1f48b0ec5e"

        # Seed existing state with agy already tracked as idle and codex tracked as working.
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "pigeon-state.json").write_text(
            json.dumps(
                {
                    "last_heartbeat_at": int(time.time()),
                    "pending": [],
                    "sessions": {
                        sid_agy: {
                            "harness": "agy",
                            "state": "idle",
                            "state_changed_at": "2026-12-17T03:39:42Z",
                            "observed_at": "2026-12-17T05:28:00Z",
                        },
                        sid_codex: {
                            "harness": "codex",
                            "state": "working",
                            "state_changed_at": "2026-12-17T03:39:42Z",
                            "observed_at": "2026-12-17T05:28:00Z",
                        },
                    },
                }
            ),
            encoding="utf-8",
        )

        # Multi-block agy session: block 1 is idle, block 2 has agy quota error in program_status.
        # Codex session: idle in program_status, Codex curly-apostrophe banner in capture tail.
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [
                        {"session_id": sid_agy, "label": "IgniteIQ agy-pr-review"},
                        {"session_id": sid_codex, "label": "AIMS codex-worker"},
                    ],
                    "blocks": {
                        sid_agy: [
                            {"block_id": bid_agy_idle, "creator_name": "com.superlogical.terminal"},
                            {"block_id": bid_agy_quota, "creator_name": "com.superlogical.terminal"},
                        ],
                        sid_codex: [
                            {"block_id": bid_codex, "creator_name": "com.superlogical.terminal"},
                        ],
                    },
                    "com.superlogical.terminal.program_status": {
                        bid_agy_idle: {
                            "records": [{"state": "idle", "app": "antigravity"}]
                        },
                        bid_agy_quota: {
                            "records": [
                                {
                                    "state": "error",
                                    "app": "antigravity",
                                    "effective_app": "antigravity",
                                    "msg": (
                                        "Third-party quota reached. Please switch to Gemini models "
                                        "or upgrade your subscription to increase your limits. "
                                        "Resets in 162h44m43s."
                                    ),
                                }
                            ]
                        },
                        bid_codex: {
                            "records": [{"state": "idle", "app": "codex"}]
                        },
                    },
                    "com.superlogical.terminal.process": {
                        bid_agy_idle: {
                            "foreground": {"pid": 1001, "name": "antigravity"},
                            "child": {"pid": 1001, "name": "antigravity"},
                            "last_exit": None,
                        },
                        bid_agy_quota: {
                            "foreground": {"pid": 1002, "name": "antigravity"},
                            "child": {"pid": 1002, "name": "antigravity"},
                            "last_exit": None,
                        },
                        bid_codex: {
                            "foreground": {"pid": 1003, "name": "codex"},
                            "child": {"pid": 1003, "name": "codex"},
                            "last_exit": None,
                        },
                    },
                    "capture": {
                        bid_agy_idle: "Ready >",
                        bid_agy_quota: "",
                        bid_codex: (
                            "Latus PR #2098\n"
                            "■ You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to\n"
                            "purchase more credits or try again at Dec 21st, 2026 3:56 PM.\n"
                        ),
                    },
                }
            ),
            encoding="utf-8",
        )

        res1 = self.run_emitter()
        self.assertEqual(res1.returncode, 0, res1.stderr)
        events = [json.loads(d["raw"]) for d in self.server.deliveries]
        self.assertEqual(len(events), 2)
        by_sid = {ev["session_id"]: ev for ev in events}

        self.assertEqual(by_sid[sid_agy]["kind"], "rex.session.limit_hit")
        self.assertEqual(by_sid[sid_agy]["previous_state"], "idle")
        self.assertEqual(by_sid[sid_agy]["harness"], "agy")
        self.assertIn("reset_at", by_sid[sid_agy])

        self.assertEqual(by_sid[sid_codex]["kind"], "rex.session.limit_hit")
        self.assertEqual(by_sid[sid_codex]["previous_state"], "working")
        self.assertEqual(by_sid[sid_codex]["harness"], "codex")
        self.assertNotIn("reset_at", by_sid[sid_codex])

        for d in self.server.deliveries:
            MOD.validate_event_payload(json.loads(d["raw"]))
            self.assert_no_toxic_leaks(d["raw"])

        # Steady-state poll must not spam repeat events.
        res2 = self.run_emitter()
        self.assertEqual(res2.returncode, 0, res2.stderr)
        self.assertEqual(len(self.server.deliveries), 2)

        # When agy switches models and reports working, emit limit_reset even if old banner remains.
        doc = json.loads(self.fixture_file.read_text(encoding="utf-8"))
        doc["com.superlogical.terminal.program_status"][bid_agy_quota] = {
            "records": [{"state": "working", "app": "antigravity"}]
        }
        doc["capture"][bid_agy_quota] = LimitDetectionTests.AGY_BANNER_WRAPPED
        self.fixture_file.write_text(json.dumps(doc), encoding="utf-8")

        res3 = self.run_emitter()
        self.assertEqual(res3.returncode, 0, res3.stderr)
        self.assertEqual(len(self.server.deliveries), 3)
        reset_ev = json.loads(self.server.deliveries[2]["raw"])
        self.assertEqual(reset_ev["session_id"], sid_agy)
        self.assertEqual(reset_ev["kind"], "rex.session.limit_reset")
        self.assertEqual(reset_ev["previous_state"], "limit_hit")

    def test_no_program_status_foreground_harness_vs_child_tool(self):
        sid_fg = "session:01a27b2c-9a8d-7e6a-a7c3-765343b30001"
        bid_fg = "block:01a27b2c-9a8e-7189-b78d-de84ba100001"
        sid_child = "session:01a27b2c-9a8d-7e6a-a7c3-765343b30002"
        bid_child = "block:01a27b2c-9a8e-7189-b78d-de84ba100002"
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [
                        {"session_id": sid_fg, "label": "agy-no-osc"},
                        {"session_id": sid_child, "label": "codex-running-pytest"},
                    ],
                    "blocks": {
                        sid_fg: [{"block_id": bid_fg, "creator_name": "com.superlogical.terminal"}],
                        sid_child: [{"block_id": bid_child, "creator_name": "com.superlogical.terminal"}],
                    },
                    "com.superlogical.terminal.program_status": {
                        bid_fg: {"records": []},
                        bid_child: {"records": []},
                    },
                    "com.superlogical.terminal.process": {
                        bid_fg: {
                            "foreground": {"pid": 5001, "name": "antigravity"},
                            "child": {"pid": 5001, "name": "antigravity"},
                            "last_exit": None,
                        },
                        bid_child: {
                            "foreground": {"pid": 5003, "name": "pytest"},
                            "ancestors": [{"pid": 5002, "name": "node", "script": "/usr/local/bin/codex"}],
                            "child": {"pid": 5000, "name": "zsh"},
                            "last_exit": None,
                        },
                    },
                    "capture": {
                        bid_fg: LimitDetectionTests.AGY_BANNER_SINGLE,
                        bid_child: "AssertionError: Third-party quota reached. Please switch to Gemini models",
                    },
                }
            ),
            encoding="utf-8",
        )

        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        events = [
            json.loads(d["raw"])
            for d in self.server.deliveries
            if json.loads(d["raw"])["kind"] != "rex.session.heartbeat"
        ]
        by_sid = {ev["session_id"]: ev for ev in events}
        self.assertEqual(by_sid[sid_fg]["kind"], "rex.session.limit_hit")
        self.assertEqual(by_sid[sid_fg]["harness"], "agy")
        self.assertEqual(by_sid[sid_child]["kind"], "rex.session.working")
        self.assertEqual(by_sid[sid_child]["harness"], "codex")

    def test_multiblock_limit_hit_tie_breaker_prefers_reset_at(self):
        sid = "session:01a27b2c-9a8d-7e6a-a7c3-765343b30009"
        b1 = "block:01a27b2c-9a8e-7189-b78d-de84ba100009"
        b2 = "block:01a27b2c-9a8e-7189-b78d-de84ba100010"
        self.fixture_file.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "multi-limit"}],
                    "blocks": {
                        sid: [
                            {"block_id": b1, "creator_name": "com.superlogical.terminal"},
                            {"block_id": b2, "creator_name": "com.superlogical.terminal"},
                        ]
                    },
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": [{"state": "idle", "app": "codex"}]},
                        b2: {"records": [{"state": "idle", "app": "antigravity"}]},
                    },
                    "com.superlogical.terminal.process": {
                        b1: {
                            "foreground": {"pid": 6001, "name": "codex"},
                            "child": {"pid": 6001, "name": "codex"},
                            "last_exit": None,
                        },
                        b2: {
                            "foreground": {"pid": 6002, "name": "antigravity"},
                            "child": {"pid": 6002, "name": "antigravity"},
                            "last_exit": None,
                        },
                    },
                    "capture": {
                        b1: LimitDetectionTests.CODEX_BANNER,
                        b2: LimitDetectionTests.AGY_BANNER_SINGLE,
                    },
                }
            ),
            encoding="utf-8",
        )
        res = self.run_emitter()
        self.assertEqual(res.returncode, 0, res.stderr)
        ev = json.loads(self.server.deliveries[0]["raw"])
        self.assertEqual(ev["kind"], "rex.session.limit_hit")
        self.assertEqual(ev["harness"], "agy")
        self.assertIn("reset_at", ev)


class StateFilePermissionTests(unittest.TestCase):
    def test_save_state_is_private_before_any_chmod(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            path = Path(tmp) / "state.json"
            old_umask = os.umask(0o022)
            try:
                # Without the later chmod, the file must already be owner-only.
                with mock.patch.object(MOD.os, "chmod", lambda *a, **k: None):
                    MOD.save_state(path, {"sessions": {}})
            finally:
                os.umask(old_umask)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(path.read_text()), {"sessions": {}})

    def test_save_state_tightens_a_stale_staging_file_and_cleans_up_on_failure(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            path = Path(tmp) / "state.json"
            stale = path.with_suffix(".new")
            stale.write_text("old")
            os.chmod(stale, 0o644)
            MOD.save_state(path, {"a": 1})
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(TypeError):
                MOD.save_state(path, {"a": object()})
            self.assertFalse(stale.exists())
            self.assertEqual(json.loads(path.read_text()), {"a": 1})


class UntrustedInputTests(unittest.TestCase):
    def test_parse_iso_epoch_rejects_non_finite_and_out_of_range_numbers(self):
        self.assertEqual(MOD.parse_iso_epoch(1798000500), 1798000500)
        self.assertEqual(MOD.parse_iso_epoch(1798000500.9), 1798000500)
        for bad in (1798000500000, float("inf"), float("-inf"), float("nan"), -1, 0, True):
            self.assertIsNone(MOD.parse_iso_epoch(bad), bad)

    def test_parse_iso_epoch_bounds_apply_to_iso_strings(self):
        self.assertEqual(MOD.parse_iso_epoch("2001-01-01T00:00:00Z"), MOD.MIN_EPOCH_S)
        self.assertEqual(MOD.parse_iso_epoch("2099-12-31T23:59:59Z"), MOD.MAX_EPOCH_S - 1)
        self.assertEqual(MOD.parse_iso_epoch(" 2026-01-01T00:00:00.123456789+05:30 "), 1767205800)
        for bad in (
            "2000-12-31T23:59:59Z",
            "2100-01-01T00:00:00Z",
            "9999-12-31T23:59:59Z",
            "0001-01-01T00:00:00Z",
            "2001-01-01T00:00:00+05:30",
            "not-a-timestamp",
            "",
        ):
            with self.subTest(bad=bad):
                self.assertIsNone(MOD.parse_iso_epoch(bad))

    def test_parse_iso_epoch_rejects_nan_in_elapsed_helper(self):
        self.assertEqual(MOD._elapsed(100, float("nan")), float("inf"))
        self.assertEqual(MOD._elapsed(100, float("inf")), float("inf"))
        self.assertEqual(MOD._elapsed(100, True), float("inf"))
        self.assertEqual(MOD._elapsed(100, 40), 60)
        huge = 10**400
        self.assertIsNone(MOD.parse_iso_epoch(huge))
        self.assertIsNone(MOD.parse_iso_epoch(-huge))
        self.assertEqual(MOD._elapsed(100, huge), float("inf"))
        self.assertEqual(MOD._elapsed(100, -huge), float("inf"))
        self.assertEqual(MOD._safe_epoch_int(huge), 0)
        self.assertEqual(MOD._safe_epoch_int(float("inf")), 0)
        self.assertEqual(MOD._safe_epoch_int(100), 100)
        self.assertFalse(MOD._is_percentage(huge))
        self.assertTrue(MOD._is_percentage(100))

    def test_malformed_tracked_sessions_do_not_crash_evaluate_once(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            state_path = Path(tmp) / "state.json"
            state = {
                "sessions": {
                    "session:bad": "not-a-dict",
                    "session:garbage": {
                        "harness": ["x"],
                        "state": ["weird"],
                        "state_changed_at": 5,
                        "observed_at": None,
                        "reset_at": "nope",
                    },
                    "bad id": {},
                },
                "last_heartbeat_at": 1798000500,
            }
            with mock.patch.object(MOD, "run_rex_json", return_value={"sessions": []}):
                events = MOD.evaluate_once("rex", state, "mbp", 1798000500)
            self.assertEqual([e["kind"] for e in events], ["rex.session.exited"])
            self.assertEqual(events[0]["session_id"], "session:garbage")
            self.assertNotIn("previous_state", events[0])
            self.assertEqual(events[0]["harness"], "unknown")
            self.assertEqual(state["sessions"], {})

            # A live idle session with poisoned timestamps still yields a schema-valid heartbeat.
            state = {
                "sessions": {
                    "session:garbage": {
                        "harness": ["x"],
                        "state": "idle",
                        "state_changed_at": 5,
                        "observed_at": None,
                        "reset_at": "nope",
                    }
                },
                "last_heartbeat_at": 0,
            }
            with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
                    mock.patch.object(
                        MOD, "run_rex_json",
                        return_value={"sessions": [{"session_id": "session:garbage"}]},
                    ), \
                    mock.patch.object(
                        MOD, "inspect_session",
                        return_value=("claude-code", "idle", None),
                    ):
                events = MOD.evaluate_once("rex", state, "mbp", 1798000500)
            self.assertEqual([e["kind"] for e in events], ["rex.session.heartbeat"])
            hb_entry = events[0]["sessions"][0]
            self.assertEqual(hb_entry["harness"], "claude-code")
            self.assertEqual(hb_entry["state"], "idle")
            self.assertEqual(hb_entry["state_changed_at"], MOD.utc_iso(1798000500))
            self.assertEqual(hb_entry["observed_at"], MOD.utc_iso(1798000500))
            self.assertNotIn("reset_at", hb_entry)

    def test_malformed_detector_state_health_summary_is_sanitized(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            state_dir = Path(tmp)
            (state_dir / "pigeon-detectors-state.json").write_text(
                json.dumps(
                    {
                        "board_starved": {"is_starved": "false", "last_repos": "o/a"},
                        "plugins_health": {
                            "failing_set": [["rex-omni", "err"], "bad", [5]]
                        },
                    }
                ),
                encoding="utf-8",
            )
            health = MOD._summarize_persisted_health(state_dir)
        self.assertEqual(
            health,
            {
                "board_starved": False,
                "starved_repos": [],
                "plugins_unhealthy": True,
                "failing_plugins": ["rex-omni"],
            },
        )

    def test_malformed_board_cache_is_ignored_or_filtered(self):
        now = 1797538000

        def gh(cmd, **_):
            if cmd[1] == "issue":
                return [{"number": 1, "labels": []}]
            return []

        det_state = {
            "board_cache": {
                "cached_at": now,
                "repos": [["o/a"]],
                "counts": {},
                "failing_since": {"o/a": float("inf")},
            }
        }
        with mock.patch.object(MOD, "_run_cmd_json", gh):
            counts = MOD.collect_github_backlog("gh", ["o/a"], det_state, now)
        self.assertEqual(counts, {"o/a": 1})

        cached_bool = {
            "board_cache": {
                "cached_at": now,
                "repos": ["o/a"],
                "counts": {"o/a": True},
            }
        }
        with mock.patch.object(MOD, "_run_cmd_json", gh):
            self.assertEqual(
                MOD.collect_github_backlog("gh", ["o/a"], cached_bool, now), {}
            )

        failing_nan = {
            "board_cache": {
                "cached_at": now - 9999,
                "repos": ["o/a", "o/b", "o/c"],
                "counts": {"o/a": 5, "o/b": True},
                "failing_since": {"o/a": float("inf"), "o/b": True},
            }
        }

        def partial_fail(cmd, **_):
            if cmd[1] == "issue":
                return [] if "o/c" in cmd else None
            return []

        with mock.patch.object(MOD, "_run_cmd_json", partial_fail):
            counts = MOD.collect_github_backlog(
                "gh", ["o/a", "o/b", "o/c"], failing_nan, now, cache_ttl_s=600
            )
        self.assertEqual(counts, {"o/a": 5})
        self.assertEqual(failing_nan["board_cache"]["failing_since"], {"o/a": now, "o/b": now})

    def run_quotas(self, outputs, now=1798000000.0):
        """outputs maps a tool name to its stdout; absent tools are not on PATH."""

        def fake_run(argv, **_):
            return subprocess.CompletedProcess(argv, 0, outputs[argv[0]], "")

        with mock.patch.object(MOD.shutil, "which", lambda name: name if name in outputs else None), \
                mock.patch.object(MOD.subprocess, "run", fake_run):
            return MOD.collect_quotas(now)

    def test_collect_quotas_survives_unexpected_tool_output(self):
        for payload in (
            "[]",
            "5",
            '"text"',
            '{"providers": 5}',
            '{"providers": [7, {"ProviderID": 3, "Primary": []}]}',
            '{"providers": [{"ProviderID": "claude", "Primary": {"usedPercentage": 100, "resetsAt": 1e999}}]}',
            '{"providers": [{"ProviderID": "claude", "Primary": {"usedPercentage": 100, "resetsAt": 1798000500000}}]}',
            '{"providers": [{"ProviderID": "claude", "Primary": {"usedPercentage": NaN, "resetsAt": 1798000500}}]}',
            '{"providers": [{"ProviderID": "claude", "Primary": {"usedPercentage": '
            + "9" * 400
            + ', "resetsAt": 1798000500}}]}',
            '{"providers": [{"ProviderID": "claude", "Primary": {"usedPercentage": 100, "resetsAt": '
            + "9" * 400
            + "}}]}",
            "not json",
        ):
            self.assertEqual(self.run_quotas({"usagebar": payload}), {}, payload)
        for payload in ('{"a": 1}', '[3, {"provider": "codex", "usage": [1]}]', "not json"):
            self.assertEqual(self.run_quotas({"codexbar": payload}), {}, payload)

    def test_collect_quotas_picks_worst_window_and_falls_back_to_codexbar(self):
        usagebar = json.dumps(
            {
                "providers": [
                    {
                        "ProviderID": "Claude",
                        "Primary": {"usedPercentage": 40, "resetsAt": "2026-12-23T00:00:00Z"},
                        "Secondary": {"usedPercentage": 100, "resetsAt": 1798000500},
                        "Tertiary": {"usedPercentage": 100, "resetsAt": 1797000000},
                    }
                ]
            }
        )
        codexbar = json.dumps(
            [{"provider": "codex", "usage": {"weekly": {"usedPercent": 100, "resetsAt": 1798000900}}}]
        )
        now = 1798000000.0
        quotas = self.run_quotas({"usagebar": usagebar, "codexbar": codexbar}, now)
        self.assertEqual(quotas, {"claude": (100.0, 1798000500)})
        self.assertEqual(
            MOD.quota_limit_for_harness("claude-code", quotas, now),
            (True, MOD.utc_iso(1798000500)),
        )
        self.assertEqual(MOD.quota_limit_for_harness("codex", quotas, now), (False, None))
        self.assertEqual(
            self.run_quotas({"usagebar": "{}", "codexbar": codexbar}, now),
            {"codex": (100.0, 1798000900)},
        )

    def test_error_text_carries_no_terminal_control_sequences(self):
        raw = "\x1b[31mboom\x1b[0m\t\x07\x1b]0;title\x07 \x9b2J end\r\nnext"
        cleaned = MOD._sanitize_error_text(raw)
        self.assertIsNone(MOD.CONTROL_CHARS_RE.search(cleaned))
        self.assertTrue(cleaned.startswith("[31mboom"))
        self.assertTrue(cleaned.endswith("end next"))
        self.assertEqual(MOD._sanitize_error_text("\x1b\x07"), "unknown error")

        event = {
            "kind": "rex.plugins.unhealthy",
            "host": "omarchy",
            "observed_at": "2026-12-17T13:30:00Z",
            "failing_plugins": [{"plugin": "rex-broken", "error": cleaned, "check": "lua"}],
        }
        self.assertEqual(MOD.validate_event_payload(event), event)
        for bad in ("\x1b[31mred", "bell\x07", "tab\tbed", "c1 \x9b"):
            event["failing_plugins"][0]["error"] = bad
            with self.assertRaises(ValueError):
                MOD.validate_event_payload(event)

    def test_unhashable_allowlist_values_are_schema_errors(self):
        session = {
            "kind": "rex.session.idle",
            "host": "mbp",
            "session_id": "session:01a1dcc6-8b3e-7cf8-ba05-7b1a070d02b8",
            "harness": "codex",
            "state": "idle",
            "observed_at": "2026-12-16T17:00:00Z",
            "state_changed_at": "2026-12-16T17:00:00Z",
        }
        self.assertEqual(MOD.validate_event_payload(session), session)
        for key in ("harness", "previous_state"):
            for bad in ([], {}):
                with self.assertRaises(ValueError):
                    MOD.validate_event_payload(dict(session, **{key: bad}))
        heartbeat = {
            "kind": "rex.session.heartbeat",
            "host": "mbp",
            "observed_at": "2026-12-16T17:00:00Z",
            "sessions": [dict({k: session[k] for k in ("session_id", "state", "observed_at", "state_changed_at")}, harness={})],
        }
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(heartbeat)

    def test_load_sessions_keeps_only_well_formed_entries(self):
        good = {"harness": "codex", "state": "idle"}
        self.assertEqual(
            MOD.load_sessions(
                {
                    "session:ok": good,
                    "session:str": "x",
                    "session:harness": {"harness": "gemini", "state": "idle"},
                    "session:state": {"harness": "codex", "state": []},
                    "bad id!": good,
                }
            ),
            {"session:ok": good},
        )
        self.assertEqual(MOD.load_sessions([]), {})

    def test_load_sessions_drops_only_the_malformed_timestamps(self):
        good = "2026-12-16T17:00:00Z"
        entry = {"harness": "codex", "state": "limit_hit", "observed_at": good}
        bad = dict(entry, state_changed_at=5, reset_at="soon")
        self.assertEqual(MOD.load_sessions({"session:a": bad}), {"session:a": entry})
        for field in ("state_changed_at", "observed_at", "reset_at"):
            for value in (None, 1797538000, "yesterday"):
                sample = {"harness": "codex", "state": "limit_hit", "state_changed_at": good,
                          "observed_at": good, "reset_at": good, field: value}
                loaded = MOD.load_sessions({"session:a": sample})["session:a"]
                self.assertNotIn(field, loaded)

    def test_quota_reset_is_the_last_exhausted_window(self):
        # Both windows are spent: work resumes when the later one resets.
        now = 1797538000
        soon, late = MOD.utc_iso(now + 3600), MOD.utc_iso(now + 3 * 86400)
        outputs = {
            "usagebar": {"providers": [{
                "ProviderID": "claude",
                "Primary": {"usedPercentage": 104, "resetsAt": soon},
                "Secondary": {"usedPercentage": 100, "resetsAt": late},
            }]},
            "codexbar": [{"provider": "claude", "usage": {
                "primary": {"usedPercent": 104, "resetsAt": soon},
                "secondary": {"usedPercent": 100, "resetsAt": late},
            }}],
        }
        for tool, doc in outputs.items():
            with self.subTest(tool=tool), mock.patch.object(
                MOD.shutil, "which", lambda name, tool=tool: name if name == tool else None
            ), mock.patch.object(
                MOD.subprocess, "run",
                return_value=subprocess.CompletedProcess([], 0, json.dumps(doc), ""),
            ):
                self.assertEqual(
                    MOD.quota_limit_for_harness("claude-code", MOD.collect_quotas(now), now),
                    (True, late),
                )


class ClockStepTests(unittest.TestCase):
    """A timestamp saved while the clock ran ahead must not mute anything until time catches up."""

    NOW = 1797538000
    AHEAD = NOW + 90 * 86400

    def test_heartbeat(self):
        state = {"sessions": {}, "last_heartbeat_at": self.AHEAD}
        with mock.patch.object(MOD, "run_rex_json", return_value={"sessions": []}):
            events = MOD.evaluate_once("rex", state, "mbp", self.NOW)
        self.assertEqual([e["kind"] for e in events], ["rex.session.heartbeat"])
        self.assertEqual(state["last_heartbeat_at"], self.NOW)

    def test_plugin_checks_and_reminders(self):
        failure = {"plugin": "rex-omni", "error": "boom", "check": "cli"}
        det_state = {
            "plugins_health": {
                "last_checked_at": self.AHEAD,
                "last_emitted_at": self.AHEAD,
                "failing_set": [["rex-omni", "boom"]],
            }
        }
        with mock.patch.object(MOD, "run_plugin_health_checks", return_value=[failure]):
            events = MOD.evaluate_plugins_health(
                "rex", det_state, "mbp", self.NOW,
                init_lua_path=Path("x"), bin_dir=Path("x"), cache_dir=Path("x"),
            )
        self.assertEqual(len(events), 1)

    def test_board_cache_reminder_and_idle_timer(self):
        repo = "o/shale"
        det_state = {
            "board_cache": {"cached_at": self.AHEAD, "repos": [repo], "counts": {repo: 9}},
            "board_starved": {"is_starved": True, "last_repos": [repo], "last_emitted_at": self.AHEAD},
            "block_idle_since": {"block:one": self.AHEAD},
        }

        def gh(cmd, **_):
            return [{"number": 1, "labels": []}] if cmd[1] == "issue" else []

        def rex(_bin, *args):
            if args[0] == "ls":
                return {"sessions": [{"session_id": "session:a"}]}
            if args[0] == "block":
                return {"blocks": [{"block_id": "block:one"}]}
            return {}

        with mock.patch.object(MOD, "_run_cmd_json", gh), mock.patch.object(MOD, "run_rex_json", rex):
            events = MOD.evaluate_board_starved(
                "rex", "gh", det_state, {}, "mbp", self.NOW, repos=[repo], discover_rex=False
            )
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["open_issue_counts"], {repo: 1})
        self.assertEqual(det_state["block_idle_since"], {"block:one": self.NOW})


class BoardStarvedAndPluginsSchemaTests(unittest.TestCase):
    def test_valid_and_invalid_board_starved(self):
        ev = {
            "kind": "rex.board.starved",
            "host": "omarchy",
            "observed_at": "2026-12-17T13:30:00Z",
            "starved_repos": ["andrew-bierman/shale", "andrew-bierman/cirque"],
            "open_issue_counts": {"andrew-bierman/shale": 3, "andrew-bierman/cirque": 1},
            "idle_pane_count": 4,
            "idle_over_threshold_count": 2,
            "reason": "both",
        }
        self.assertEqual(MOD.validate_event_payload(ev), ev)

        bad_empty = dict(ev, starved_repos=[])
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(bad_empty)

        bad_extra = dict(ev, secret_note="nope")
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(bad_extra)

        bad_bool = dict(ev, idle_pane_count=True)
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(bad_bool)

    def test_valid_and_invalid_plugins_unhealthy(self):
        ev = {
            "kind": "rex.plugins.unhealthy",
            "host": "omarchy",
            "observed_at": "2026-12-17T13:30:00Z",
            "failing_plugins": [
                {"plugin": "rex-atuin", "error": "atuin binary missing", "check": "dependency"},
                {"plugin": "rex-broken", "error": "module not found", "check": "lua"},
            ],
        }
        self.assertEqual(MOD.validate_event_payload(ev), ev)

        bad_empty = dict(ev, failing_plugins=[])
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(bad_empty)

        bad_multiline = dict(ev, failing_plugins=[{"plugin": "rex-broken", "error": "line1\nline2"}])
        with self.assertRaises(ValueError):
            MOD.validate_event_payload(bad_multiline)


class BoardStarvedDetectorTests(unittest.TestCase):
    def setUp(self):
        cache_base = Path.home() / ".cache" / "rex-status" / "tmp"
        cache_base.mkdir(parents=True, exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="bs-unit-", dir=cache_base)
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_repo_mapping_via_git_cwd_and_labels(self):
        repo_dir = self.root / "work-shale"
        repo_dir.mkdir()
        subprocess.run(["git", "init", "-q"], cwd=repo_dir, check=True)
        subprocess.run(
            ["git", "remote", "add", "origin", "https://github.com/andrew-bierman/shale.git"],
            cwd=repo_dir,
            check=True,
        )
        repos = [
            "andrew-bierman/shale",
            "andrew-bierman/cirque",
            "andrew-bierman/PackRat---The-Ultimate-Travel-App",
        ]
        git_cache = {}
        matched = MOD.map_block_to_repos(
            {"foreground": {"cwd": str(repo_dir)}}, "", "", repos, git_cache
        )
        self.assertEqual(matched, {"andrew-bierman/shale"})

        matched_lbl = MOD.map_block_to_repos(None, "PackRat QA", "cirque", repos, git_cache)
        self.assertEqual(
            matched_lbl,
            {"andrew-bierman/PackRat---The-Ultimate-Travel-App", "andrew-bierman/cirque"},
        )

    def test_unreachable_rex_is_not_reported_as_a_starved_board(self):
        repo = "o/shale"
        gh = lambda cmd, **_: [{"number": 1, "labels": []}] if cmd[1] == "issue" else []
        det_state = {"block_idle_since": {"block:one": 5}}
        with mock.patch.object(MOD, "_run_cmd_json", gh), mock.patch.object(
            MOD, "run_rex_json", return_value=None
        ):
            events = MOD.evaluate_board_starved(
                "rex", "gh", det_state, {}, "mbp", 1797538000, repos=[repo], discover_rex=False
            )
        self.assertEqual(events, [])
        self.assertEqual(det_state["block_idle_since"], {"block:one": 5})

    def test_git_output_that_is_not_utf8_does_not_abort_repo_mapping(self):
        fake_bin = self.root / "bin"
        fake_bin.mkdir()
        fake_git = fake_bin / "git"
        fake_git.write_text(
            f"#!{sys.executable}\n"
            "import sys\n"
            "if 'get-url' in sys.argv:\n"
            "    sys.stdout.buffer.write(b'https://github.com/o/shale.git\\n')\n"
            "else:\n"
            "    sys.stdout.buffer.write(b'caf\\xe9-branch\\n')\n",
            encoding="utf-8",
        )
        fake_git.chmod(0o755)
        work = self.root / "work"
        work.mkdir()
        with mock.patch.dict(os.environ, {"PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}"}):
            origin, branch = MOD._git_info_for_cwd(str(work), {})
        self.assertEqual(origin, "o/shale")
        self.assertTrue(branch.startswith("caf") and branch.endswith("-branch"))

    def _board_rex(self, block_ls_fails=(), both_rpcs_fail=()):
        def run(_rex, *args):
            if args[:1] == ("ls",):
                return {"sessions": [{"session_id": "s1"}, {"session_id": "s2"}]}
            if args[:2] == ("block", "ls"):
                sid = args[args.index("-s") + 1]
                if sid in block_ls_fails:
                    return None
                return {"blocks": [{"block_id": f"b-{sid}"}]}
            if args[:1] == ("api",):
                block = json.loads(args[-1])["block_id"]
                if block in both_rpcs_fail:
                    return None
                return {"records": [{"state": "idle"}]} if args[-2].endswith("program_status") else {}
            return None

        return run

    def test_failed_block_listing_keeps_idle_timers_of_that_session(self):
        now = 1797538000
        since = {"b-s1": now - 5000, "b-s2": now - 5000, "b-gone": now - 5000}
        det_state = {"block_idle_since": dict(since)}
        with mock.patch.object(MOD, "run_rex_json", self._board_rex(block_ls_fails=("s2",))):
            # Even past the unreadable-poll holdback, b-s2 belongs to the unlisted session and
            # b-gone cannot be told apart from it, so nothing is dropped until a complete listing.
            for _ in range(MOD.BOARD_MAX_UNREADABLE_POLLS + 1):
                MOD.inspect_board_sessions("rex", [], det_state, {}, now, 1800)
        self.assertEqual(det_state["block_idle_since"], since)
        with mock.patch.object(MOD, "run_rex_json", self._board_rex()):
            _, idle, over = MOD.inspect_board_sessions("rex", [], det_state, {}, now, 1800)
        self.assertEqual((idle, over), (2, 2))
        self.assertEqual(set(det_state["block_idle_since"]), {"b-s1", "b-s2"})

    def test_block_with_both_rpcs_failing_is_not_counted_idle_or_reset(self):
        now = 1797538000
        det_state = {"block_idle_since": {"b-s1": now - 5000}}
        with mock.patch.object(MOD, "run_rex_json", self._board_rex(both_rpcs_fail=("b-s1",))):
            for _ in range(MOD.BOARD_MAX_UNREADABLE_POLLS):
                self.assertIsNone(MOD.inspect_board_sessions("rex", [], det_state, {}, now, 1800))
                self.assertEqual(det_state["block_idle_since"]["b-s1"], now - 5000)
            _, idle, over = MOD.inspect_board_sessions("rex", [], det_state, {}, now, 1800)
        self.assertEqual((idle, over), (1, 0))  # only b-s2, which has no timer yet
        self.assertEqual(det_state["block_idle_since"]["b-s1"], now - 5000)

    def test_project_board_does_not_restore_blocked_or_in_review_issues(self):
        repo = "o/shale"

        def gh(cmd, **_):
            if cmd[1] == "issue":
                return [
                    {"number": 1, "labels": []},
                    {"number": 2, "labels": [{"name": "blocked"}]},
                    {"number": 3, "labels": []},
                ]
            if cmd[1] == "pr":
                return [{"closingIssuesReferences": [{"number": 3}]}]
            return {
                "items": [
                    {"status": "Ready", "content": {"type": "Issue", "repository": repo, "number": n}}
                    for n in (1, 2, 3, 4)
                ]
            }

        with mock.patch.object(MOD, "_run_cmd_json", gh):
            counts = MOD.collect_github_backlog("gh", [repo], {}, 1797538000)
        self.assertEqual(counts, {repo: 2})  # 1 and 4

    def test_one_failed_issue_query_keeps_that_repos_last_known_count(self):
        now = 1797538000
        det_state = {
            "board_cache": {"cached_at": now - 9999, "repos": ["o/a", "o/b"], "counts": {"o/a": 4, "o/b": 7}}
        }

        def gh(cmd, **_):
            if cmd[1] == "issue":
                return None if "o/a" in cmd else []
            return []

        with mock.patch.object(MOD, "_run_cmd_json", gh):
            counts = MOD.collect_github_backlog("gh", ["o/a", "o/b"], det_state, now)
        self.assertEqual(counts, {"o/a": 4})
        self.assertEqual(det_state["board_cache"]["counts"], {"o/a": 4})

    def test_backlog_filtering_debounce_and_clear(self):
        fake_gh = self.root / "gh"
        fake_rex = self.root / "rex"
        state_dir = self.root / "state"
        state_dir.mkdir()
        gh_data = self.root / "gh.json"
        rex_data = self.root / "rex.json"

        fake_gh.write_text(
            f"""#!{sys.executable}
import json, sys
doc = json.loads(open({json.dumps(str(gh_data))}).read())
args = sys.argv[1:]
if args[:2] == ["repo", "list"]:
    print("[]")
elif args[:2] == ["issue", "list"]:
    repo = args[args.index("-R") + 1]
    print(json.dumps(doc.get("issues", {{}}).get(repo, [])))
elif args[:2] == ["pr", "list"]:
    repo = args[args.index("-R") + 1]
    print(json.dumps(doc.get("prs", {{}}).get(repo, [])))
elif args[:2] == ["project", "item-list"]:
    if doc.get("project_fail"):
        sys.exit(1)
    print(json.dumps(doc.get("project", {{"items": []}})))
""",
            encoding="utf-8",
        )
        fake_gh.chmod(0o700)

        fake_rex.write_text(
            f"""#!{sys.executable}
import json, sys
doc = json.loads(open({json.dumps(str(rex_data))}).read())
args = [a for a in sys.argv[1:] if a != "--autostart=false"]
if args == ["ls", "--json"]:
    print(json.dumps({{"sessions": doc.get("sessions", [])}}))
elif args[:2] == ["block", "ls"]:
    sid = args[args.index("-s") + 1]
    print(json.dumps({{"blocks": doc.get("blocks", {{}}).get(sid, [])}}))
elif args[:2] == ["api", "call"]:
    method = args[4]
    bid = json.loads(args[5])["block_id"]
    print(json.dumps(doc.get(method, {{}}).get(bid, {{}})))
""",
            encoding="utf-8",
        )
        fake_rex.chmod(0o700)

        # Issue #1 is open & unblocked; #2 is blocked; #3 has an open PR; #4 comes from Project #5.
        gh_data.write_text(
            json.dumps(
                {
                    "issues": {
                        "andrew-bierman/shale": [
                            {"number": 1, "labels": []},
                            {"number": 2, "labels": [{"name": "blocked"}]},
                            {"number": 3, "labels": []},
                        ],
                        "andrew-bierman/cirque": [],
                    },
                    "prs": {
                        "andrew-bierman/shale": [
                            {"closingIssuesReferences": [{"number": 3}]}
                        ]
                    },
                    "project": {
                        "items": [
                            {
                                "status": "Ready",
                                "labels": [],
                                "content": {
                                    "type": "Issue",
                                    "repository": "andrew-bierman/cirque",
                                    "number": 4,
                                },
                            }
                        ]
                    },
                }
            ),
            encoding="utf-8",
        )

        sid = "session:01a27b2c-9a8d-7e6a-a7c3-765343b30101"
        b1 = "block:01a27b2c-9a8e-7189-b78d-de84ba100101"
        b2 = "block:01a27b2c-9a8e-7189-b78d-de84ba100102"
        rex_data.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "shale worker"}],
                    "blocks": {
                        sid: [
                            {"block_id": b1, "creator_name": "com.superlogical.terminal"},
                            {"block_id": b2, "creator_name": "com.superlogical.terminal"},
                        ]
                    },
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": [{"state": "working", "app": "codex"}]},
                        b2: {"records": [{"state": "idle", "app": "codex"}]},
                    },
                    "com.superlogical.terminal.process": {
                        b1: {"foreground": {"pid": 1, "name": "codex"}, "last_exit": None},
                        b2: {"foreground": {"pid": 2, "name": "bash"}, "last_exit": None},
                    },
                }
            ),
            encoding="utf-8",
        )

        det_state = {}
        repos = ["andrew-bierman/shale", "andrew-bierman/cirque"]
        t0 = 1797538000
        evs = MOD.evaluate_board_starved(
            str(fake_rex),
            str(fake_gh),
            det_state,
            {},
            "omarchy",
            t0,
            repos=repos,
            discover_rex=False,
            idle_threshold_s=1800,
            debounce_s=1800,
            cache_ttl_s=600,
        )
        self.assertEqual(len(evs), 1)
        self.assertEqual(evs[0]["kind"], "rex.board.starved")
        self.assertEqual(evs[0]["starved_repos"], ["andrew-bierman/cirque"])
        self.assertEqual(
            evs[0]["open_issue_counts"],
            {"andrew-bierman/cirque": 1, "andrew-bierman/shale": 1},
        )
        self.assertEqual(evs[0]["idle_pane_count"], 1)

        # Within debounce -> no second emission.
        evs2 = MOD.evaluate_board_starved(
            str(fake_rex),
            str(fake_gh),
            det_state,
            {},
            "omarchy",
            t0 + 60,
            repos=repos,
            discover_rex=False,
            idle_threshold_s=1800,
            debounce_s=1800,
            cache_ttl_s=600,
        )
        self.assertEqual(evs2, [])

        # Past debounce -> reminder emits.
        evs3 = MOD.evaluate_board_starved(
            str(fake_rex),
            str(fake_gh),
            det_state,
            {},
            "omarchy",
            t0 + 1860,
            repos=repos,
            discover_rex=False,
            idle_threshold_s=1800,
            debounce_s=1800,
            cache_ttl_s=600,
        )
        self.assertEqual(len(evs3), 1)

        # Add a working block for cirque -> cleared.
        rex_data.write_text(
            json.dumps(
                {
                    "sessions": [{"session_id": sid, "label": "shale and cirque"}],
                    "blocks": {
                        sid: [{"block_id": b1, "creator_name": "com.superlogical.terminal"}]
                    },
                    "com.superlogical.terminal.program_status": {
                        b1: {"records": [{"state": "working", "app": "codex"}]}
                    },
                    "com.superlogical.terminal.process": {
                        b1: {"foreground": {"pid": 1, "name": "codex"}, "last_exit": None}
                    },
                }
            ),
            encoding="utf-8",
        )
        evs4 = MOD.evaluate_board_starved(
            str(fake_rex),
            str(fake_gh),
            det_state,
            {},
            "omarchy",
            t0 + 1920,
            repos=repos,
            discover_rex=False,
            idle_threshold_s=1800,
            debounce_s=1800,
            cache_ttl_s=600,
        )
        self.assertEqual(evs4, [])
        self.assertFalse(det_state["board_starved"]["is_starved"])


class BoardStarvedFailureTests(unittest.TestCase):
    """A failed gh or Rex query is unknown, not an empty backlog or an empty board."""

    NOW = 1797538000
    SHALE, CIRQUE, REX = "andrew-bierman/shale", "andrew-bierman/cirque", "andrew-bierman/rex-new"
    SID = "session:01a27b2c-9a8d-7e6a-a7c3-765343b30101"
    BID = "block:01a27b2c-9a8e-7189-b78d-de84ba100101"

    def setUp(self):
        self.failing = set()
        self.issues = {self.SHALE: [1], self.CIRQUE: [2], self.REX: [3]}
        self.linked = {}
        self.project = []
        self.cwd = "/nonexistent/unrelated"
        self.label = "worker"
        self.det_state = {}
        for name, fake in (("_run_cmd_json", self.gh), ("run_rex_json", self.rex)):
            patcher = mock.patch.object(MOD, name, fake)
            patcher.start()
            self.addCleanup(patcher.stop)

    def gh(self, cmd, **_):
        call = " ".join(cmd[1:3])
        repo = cmd[cmd.index("-R") + 1] if "-R" in cmd else ""
        if call in self.failing or (call, repo) in self.failing:
            return None
        if call == "repo list":
            return [{"nameWithOwner": self.REX, "isArchived": False}]
        if call == "issue list":
            return [{"number": n, "labels": []} for n in self.issues.get(repo, [])]
        if call == "pr list":
            refs = [{"number": n} for n in self.linked.get(repo, [])]
            return [{"closingIssuesReferences": refs}]
        return {"items": self.project}

    def rex(self, _bin, *args):
        call = args[4] if args[0] == "api" else " ".join(args[:2])
        call = call.rsplit(".", 1)[-1]
        if call in self.failing:
            return None
        return {
            "ls --json": {"sessions": [{"session_id": self.SID, "label": self.label}]},
            "block ls": {"blocks": [{"block_id": self.BID}]},
            "program_status": {"records": [{"state": "working", "app": "codex"}]},
            "process": {"foreground": {"pid": 1, "name": "login", "cwd": self.cwd}},
        }[call]

    def poll(self, at=0, *, discover=False, project=0):
        return MOD.evaluate_board_starved(
            "rex", "gh", self.det_state, {}, "omarchy", self.NOW + at,
            repos=[self.SHALE, self.CIRQUE], discover_rex=discover,
            cache_ttl_s=0, project_number=project,
        )

    def test_one_failed_repo_keeps_its_last_count(self):
        self.assertEqual(self.poll()[0]["starved_repos"], [self.CIRQUE, self.SHALE])
        for at, call in ((60, "issue list"), (180, "pr list")):
            with self.subTest(call=call):
                self.failing = {(call, self.SHALE)}
                self.assertEqual(self.poll(at), [])
                self.assertEqual(self.det_state["board_cache"]["counts"], {self.SHALE: 1, self.CIRQUE: 1})
                # Recovery is not a newly starved repo, so the debounce still holds.
                self.failing = set()
                self.assertEqual(self.poll(at + 60), [])

    def test_failed_pr_lookup_does_not_report_issues_that_have_a_pr(self):
        self.issues = {self.SHALE: [1]}
        self.linked = {self.SHALE: [1]}
        self.assertEqual(self.poll(), [])
        self.failing = {("pr list", self.SHALE)}
        self.assertEqual(self.poll(60), [])
        self.det_state.clear()
        self.assertEqual(self.poll(120), [])

    def test_failed_discovery_keeps_known_rex_repos(self):
        self.assertIn(self.REX, self.poll(discover=True)[0]["starved_repos"])
        self.failing = {"repo list"}
        self.assertEqual(self.poll(60, discover=True), [])
        self.assertIn(self.REX, self.det_state["board_starved"]["last_repos"])
        self.failing = set()
        self.assertEqual(self.poll(120, discover=True), [])

    def test_project_does_not_readd_an_issue_that_has_a_pr(self):
        self.issues = {self.SHALE: [1]}
        self.linked = {self.SHALE: [1]}
        self.project = [{"status": "In progress", "content": {
            "type": "Issue", "repository": self.SHALE, "number": 1,
        }}]
        self.assertEqual(self.poll(project=5), [])
        # Without the PR lookup the project board must not bring the issue back either.
        self.failing = {("pr list", self.SHALE)}
        self.assertEqual(self.poll(60, project=5), [])

    def test_count_of_a_repo_that_keeps_failing_expires(self):
        self.issues = {self.SHALE: [1]}
        self.assertEqual(self.poll()[0]["starved_repos"], [self.SHALE])
        self.failing = {("issue list", self.SHALE)}
        for hour in range(1, 24):
            self.poll(hour * 3600)
        self.assertEqual(self.det_state["board_cache"]["counts"], {self.SHALE: 1})
        self.poll(26 * 3600)
        self.assertEqual(self.poll(27 * 3600), [])
        self.assertEqual(self.det_state["board_cache"]["counts"], {})

    def test_block_that_stays_unreadable_does_not_silence_the_board(self):
        # The session label names shale, so the unreadable pane is assumed to work on it.
        self.label = "shale worker"
        self.failing = {"program_status"}
        for at in (0, 60, 120):
            self.assertEqual(self.poll(at), [])
        self.assertEqual(self.poll(180)[0]["starved_repos"], [self.CIRQUE])
        # One readable poll starts the count again.
        self.failing = set()
        self.poll(240)
        self.failing = {"program_status"}
        self.issues[self.REX] = [3]
        self.assertEqual(self.poll(300 + MOD.DEFAULT_BOARD_DEBOUNCE_S), [])

    def test_unreadable_rex_is_not_an_empty_board(self):
        # The status record says the pane is working, its cwd says on which repos.
        self.cwd = "/nonexistent/shale/cirque"
        self.assertEqual(self.poll(), [])
        for call in ("ls --json", "block ls", "program_status", "process"):
            with self.subTest(call=call):
                self.failing = {call}
                self.det_state["block_idle_since"] = {"block:idle": self.NOW - 10}
                self.assertEqual(self.poll(60), [])
                self.assertEqual(self.det_state["block_idle_since"], {"block:idle": self.NOW - 10})

    def test_malformed_detector_counters_are_not_treated_as_numbers(self):
        self.label = "shale worker"
        self.failing = {"program_status"}
        self.det_state["board_unreadable_polls"] = True
        self.assertEqual(self.poll(), [])
        self.assertEqual(self.det_state["board_unreadable_polls"], 1)

        self.failing = {("issue list", self.SHALE)}
        self.det_state["board_cache"] = {
            "cached_at": self.NOW - 100,
            "repos": [self.SHALE, self.CIRQUE],
            "counts": {self.SHALE: True, self.CIRQUE: 2},
            "failing_since": {self.SHALE: float("inf")},
        }
        self.failing = set()
        self.issues = {self.SHALE: [1], self.CIRQUE: [2]}
        self.assertEqual(self.poll(60)[0]["open_issue_counts"], {self.SHALE: 1, self.CIRQUE: 1})


class PluginsUnhealthyDetectorTests(unittest.TestCase):
    def setUp(self):
        cache_base = Path.home() / ".cache" / "rex-status" / "tmp"
        cache_base.mkdir(parents=True, exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="ph-unit-", dir=cache_base)
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_discovery_and_debounce_with_cli_and_atuin(self):
        init_lua = self.root / "init.lua"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        cache_dir = self.root / "cache"

        atuin_bin = bin_dir / "atuin"
        atuin_bin.write_text("#!/bin/sh\necho 'atuin 18.0.0'\n", encoding="utf-8")
        atuin_bin.chmod(0o700)

        cli_ok = bin_dir / "rex-pigeon-status"
        cli_ok.write_text("#!/bin/sh\necho 'usage'\n", encoding="utf-8")
        cli_ok.chmod(0o700)

        cli_bad = bin_dir / "rex-omni"
        cli_bad.write_text("#!/bin/sh\necho 'broken cli' >&2\nexit 2\n", encoding="utf-8")
        cli_bad.chmod(0o700)

        init_lua.write_text(
            f'dofile("/some/rex-atuin/sha/init.lua").setup({{ atuin_bin = "{atuin_bin}" }})\n'
            'require("rex-markdown").setup{}\n',
            encoding="utf-8",
        )

        lua_plugins, cli_plugins = MOD.discover_installed_plugins(init_lua, bin_dir)
        self.assertEqual([p["name"] for p in lua_plugins], ["rex-atuin", "rex-markdown"])
        self.assertEqual(lua_plugins[0]["atuin_bin"], str(atuin_bin))
        self.assertEqual(sorted(cli_plugins.keys()), ["rex-omni", "rex-pigeon-status"])

        fake_rex = self.root / "fake-rex"
        fake_rex.write_text(
            f"""#!{sys.executable}
import json, pathlib, socket, sys, time
args = sys.argv[1:]
if "server" in args and "run" in args:
    ep = args[args.index("--listen") + 1]
    sock_path = pathlib.Path(ep.removeprefix("unix://"))
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(str(sock_path))
    s.listen(5)
    while True:
        time.sleep(0.2)
elif "config" in args and "check" in args:
    print(json.dumps({{"diagnostics": []}}))
elif "actions" in args:
    print("atuin_switch_harness\\nmd_open\\n")
""",
            encoding="utf-8",
        )
        fake_rex.chmod(0o700)

        det_state = {}
        t0 = 1797538000
        evs = MOD.evaluate_plugins_health(
            str(fake_rex),
            det_state,
            "omarchy",
            t0,
            init_lua_path=init_lua,
            bin_dir=bin_dir,
            cache_dir=cache_dir,
            check_interval_s=600,
            reminder_interval_s=1800,
            timeout_s=5,
        )
        self.assertEqual(len(evs), 1)
        self.assertEqual(evs[0]["kind"], "rex.plugins.unhealthy")
        self.assertEqual(
            evs[0]["failing_plugins"],
            [{"plugin": "rex-omni", "error": "broken cli", "check": "cli"}],
        )

        # Throttled within check_interval_s -> nothing.
        self.assertEqual(
            MOD.evaluate_plugins_health(
                str(fake_rex),
                det_state,
                "omarchy",
                t0 + 60,
                init_lua_path=init_lua,
                bin_dir=bin_dir,
                cache_dir=cache_dir,
                check_interval_s=600,
                reminder_interval_s=1800,
                timeout_s=5,
            ),
            [],
        )

        # Checked again at t0+700, same failing set, within reminder_interval_s -> debounced.
        self.assertEqual(
            MOD.evaluate_plugins_health(
                str(fake_rex),
                det_state,
                "omarchy",
                t0 + 700,
                init_lua_path=init_lua,
                bin_dir=bin_dir,
                cache_dir=cache_dir,
                check_interval_s=600,
                reminder_interval_s=1800,
                timeout_s=5,
            ),
            [],
        )

        # Fix rex-omni -> healthy, silent, clears failing_set.
        cli_bad.write_text("#!/bin/sh\necho 'ok'\n", encoding="utf-8")
        self.assertEqual(
            MOD.evaluate_plugins_health(
                str(fake_rex),
                det_state,
                "omarchy",
                t0 + 1400,
                init_lua_path=init_lua,
                bin_dir=bin_dir,
                cache_dir=cache_dir,
                check_interval_s=600,
                reminder_interval_s=1800,
                timeout_s=5,
            ),
            [],
        )
        self.assertEqual(det_state["plugins_health"]["failing_set"], [])

    def test_config_check_json_of_unexpected_shape_does_not_abort_the_check(self):
        init_lua = self.root / "init.lua"
        init_lua.write_text('require("rex-markdown").setup{}\n', encoding="utf-8")
        fake_rex = self.root / "fake-rex-odd"
        fake_rex.write_text(
            f"""#!{sys.executable}
import pathlib, socket, sys, time
args = sys.argv[1:]
if "server" in args and "run" in args:
    ep = args[args.index("--listen") + 1]
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(str(pathlib.Path(ep.removeprefix("unix://"))))
    s.listen(5)
    while True:
        time.sleep(0.2)
elif "config" in args and "check" in args:
    print(CHECK_OUTPUT)
elif "actions" in args:
    print("md_open")
""".replace("CHECK_OUTPUT", "OUT"),
            encoding="utf-8",
        )
        fake_rex.chmod(0o700)
        lua_plugins = [{"name": "rex-markdown"}]
        for out in ('"[]"', '"\\"text\\""', '"{\\"actions\\": 5, \\"diagnostics\\": 7}"'):
            src = fake_rex.read_text(encoding="utf-8")
            fake_rex.write_text(src.replace("OUT", out), encoding="utf-8")
            with self.subTest(out=out):
                failures = MOD._check_lua_plugins_isolated(
                    str(fake_rex), init_lua, lua_plugins, self.root / "cache", 5
                )
                self.assertEqual(failures, [])
            fake_rex.write_text(src, encoding="utf-8")

    def test_discovery_dofile_nested_parens_os_getenv(self):
        init_lua = self.root / "init.lua"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()

        init_lua.write_text(
            'dofile(os.getenv("HOME") .. "/.local/share/rex-plugins/rex-atuin/912be2c33ac76ea280fdef6bca1b73841a469fea/init.lua").setup({\n'
            '  atuin_bin = os.getenv("HOME") .. "/.local/bin/atuin",\n'
            '  target = "split",\n'
            '})\n'
            'local REX_MARKDOWN = "/home/user/.config/rex/plugins/rex-markdown"\n'
            'package.path = REX_MARKDOWN .. "/lua/?.lua;" .. REX_MARKDOWN .. "/lua/?/init.lua;" .. package.path\n'
            'require("rex-markdown").setup{}\n',
            encoding="utf-8",
        )

        lua_plugins, _ = MOD.discover_installed_plugins(init_lua, bin_dir)
        self.assertEqual([p["name"] for p in lua_plugins], ["rex-atuin", "rex-markdown"])
        self.assertEqual(lua_plugins[0]["atuin_bin"], f"{Path.home()}/.local/bin/atuin")

        # Also ensure a rex-status path inside setup({ atuin_bin = ... }) is not misclassified as a plugin.
        init_lua.write_text(
            'dofile(os.getenv("HOME") .. "/.local/share/rex-plugins/rex-atuin/abc123/init.lua").setup({\n'
            f'  atuin_bin = "{self.root}/atuin",\n'
            '})\n',
            encoding="utf-8",
        )
        lua_plugins2, _ = MOD.discover_installed_plugins(init_lua, bin_dir)
        self.assertEqual([p["name"] for p in lua_plugins2], ["rex-atuin"])

    def test_discovery_ignores_commented_out_lua(self):
        init_lua = self.root / "init.lua"
        init_lua.write_text(
            '--[[ parked\n'
            'dofile("/p/rex-ledger/init.lua")\n'
            'require("rex-fleet").setup{}\n'
            ']]\n'
            '--[==[\nrequire("rex-chat") ]]\n]==] require("rex-status").setup{}\n'
            '---[[ a line comment, not a block\n'
            'dofile("/my--dir/rex-atuin/init.lua").setup({\n'
            '  -- atuin_bin = "/old/atuin",\n'
            '  atuin_bin = "/opt/a--b/atuin", -- current\n'
            '})\n',
            encoding="utf-8",
        )
        lua_plugins, _ = MOD.discover_installed_plugins(init_lua, self.root / "no-bin")
        self.assertEqual(
            lua_plugins,
            [{"name": "rex-atuin", "atuin_bin": "/opt/a--b/atuin"}, {"name": "rex-status"}],
        )



class WorktreeAndTriageTests(unittest.TestCase):
    RULE = "─" * 60
    DASHES = "╌" * 60
    PERM_FOOT = " tab to amend · esc to cancel"
    ASK_FOOT = "  ↑/↓ to navigate · enter to select · esc to cancel"

    def setUp(self):
        cache_base = Path.home() / ".cache" / "rex-status" / "tmp"
        cache_base.mkdir(parents=True, exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="triage-unit-", dir=cache_base)
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def _perm_prompt(self, cmd="rm -rf build", extra=""):
        lines = [
            "● I'll clean up first.",
            "",
            self.RULE,
            " Bash command",
            " Remove the build folder",
            "",
            self.DASHES,
            " " + cmd,
            self.DASHES,
            "",
            " Do you want to proceed?",
            " ❯ 1. Yes",
            "   2. Yes, and don't ask again for rm in",
            "      /demo/shop",
            "   3. No",
            extra,
            self.PERM_FOOT,
            "",
        ]
        return "\n".join(lines)

    def _question_prompt(self, head="  Ask · Colour", one="Red", foot=None):
        return "\n".join(
            [
                self.RULE,
                head,
                "",
                "  Which colour?",
                "",
                f"  ❯ 1. {one}",
                "       Warm",
                "    2. Blue",
                "       Cold",
                "    3. Type something else",
                "",
                foot or self.ASK_FOOT,
            ]
        )

    def test_resolve_worktree_path_convention_and_real_git_worktrees(self):
        # 1. Path-only <repo>.worktrees/<branch> (even when dir doesn't exist on disk).
        wt_only = MOD.resolve_worktree_repo(
            "/home/user/Code/rex-status.worktrees/feat-rex-wip-patterns/lua/rex_status"
        )
        self.assertEqual(wt_only["repo"], "rex-status")
        self.assertEqual(wt_only["branch"], "feat-rex-wip-patterns")
        self.assertTrue(wt_only["is_worktree"])

        # 2. Real git repo + .worktrees/<branch> + .claude/worktrees + bare repo worktree.
        git_env = dict(
            os.environ,
            GIT_CONFIG_GLOBAL="/dev/null",
            GIT_AUTHOR_NAME="a",
            GIT_AUTHOR_EMAIL="a@b",
            GIT_COMMITTER_NAME="a",
            GIT_COMMITTER_EMAIL="a@b",
        )
        shop = self.root / "shop"
        shop.mkdir()
        subprocess.run(["git", "init", "-q"], cwd=shop, env=git_env, check=True)
        subprocess.run(
            ["git", "symbolic-ref", "HEAD", "refs/heads/main"],
            cwd=shop,
            env=git_env,
            check=True,
        )
        subprocess.run(
            ["git", "commit", "-q", "--allow-empty", "-m", "init"],
            cwd=shop,
            env=git_env,
            check=True,
        )
        wt_dir = self.root / "shop.worktrees" / "feat-checkout"
        subprocess.run(
            ["git", "worktree", "add", "-q", "-b", "feat/checkout", str(wt_dir)],
            cwd=shop,
            env=git_env,
            check=True,
        )
        nested = wt_dir / "web" / "src"
        nested.mkdir(parents=True)
        res_wt = MOD.resolve_worktree_repo(str(nested))
        self.assertEqual(res_wt["repo"], "shop")
        self.assertEqual(res_wt["branch"], "feat/checkout")
        self.assertTrue(res_wt["is_worktree"])

        claude_wt = shop / ".claude" / "worktrees" / "tidy-otter"
        subprocess.run(
            ["git", "worktree", "add", "-q", "-b", "fix/cart", str(claude_wt)],
            cwd=shop,
            env=git_env,
            check=True,
        )
        res_claude = MOD.resolve_worktree_repo(str(claude_wt))
        self.assertEqual(res_claude["repo"], "shop")
        self.assertEqual(res_claude["branch"], "fix/cart")
        self.assertTrue(res_claude["is_worktree"])

        # Bare repo worktree with relative gitdir pointer.
        bare = self.root / "store.git"
        subprocess.run(
            ["git", "clone", "-q", "--bare", str(shop), str(bare)],
            env=git_env,
            check=True,
        )
        sale_wt = self.root / "sale-tree"
        subprocess.run(
            ["git", "worktree", "add", "-q", "-b", "sale", str(sale_wt)],
            cwd=bare,
            env=git_env,
            check=True,
        )
        (sale_wt / ".git").write_text("gitdir: ../store.git/worktrees/sale-tree\n", encoding="utf-8")
        res_bare = MOD.resolve_worktree_repo(str(sale_wt))
        self.assertEqual(res_bare["repo"], "store")
        self.assertEqual(res_bare["branch"], "sale")
        self.assertTrue(res_bare["is_worktree"])

        # Detached HEAD returns branch=None (not 'HEAD').
        subprocess.run(["git", "checkout", "-q", "--detach"], cwd=shop, env=git_env, check=True)
        res_detached = MOD.resolve_worktree_repo(str(shop))
        self.assertEqual(res_detached["repo"], "shop")
        self.assertIsNone(res_detached["branch"])

        # map_block_to_repos matches worktree back to portfolio repo even without origin remote.
        matched = MOD.map_block_to_repos(
            {"foreground": {"cwd": str(claude_wt)}},
            "",
            "",
            ["andrew-bierman/shop", "andrew-bierman/other"],
            {},
        )
        self.assertEqual(matched, {"andrew-bierman/shop"})

    def test_ask_and_bang_command_detection(self):
        positives = [
            "Shall I open a PR?",
            "Tell me which colour you want.",
            "Run the installer and tell me when it's done.",
            "Once you've signed in, tell me and I'll go on.",
            "Say go and I'll start the garden page.",
            "If you agree, I'll draw the map.",
            "**Still waiting on you:** the photo of the cat.",
            "The recipe page is waiting for your approval.",
            "One question from Monday is still open: tea or coffee.",
        ]
        for sentence in positives:
            with self.subTest(positive=sentence):
                self.assertTrue(MOD.sentence_asks_user(sentence))

        negatives = [
            "Tell me if you'd rather have it in green.",
            "If you meant the other cat, tell me and I'll swap the photo.",
            "I can add the prices if you tell me which shop.",
            "Tonight's run will tell me whether the timer works.",
            "A row moves when it goes from running to waiting for you.",
            "I'm waiting for the tests.",
            "All 12 tests pass.",
        ]
        for sentence in negatives:
            with self.subTest(negative=sentence):
                self.assertFalse(MOD.sentence_asks_user(sentence))

        # Explicit question wins over implicit request, and trailing terminal chrome is ignored.
        tail = "Do you want the blue one?\n\nTell me when you're back.\n" + self.RULE + "\n❯ \n" + self.RULE + "\n  esc to interrupt\n"
        self.assertEqual(MOD.detect_ask_in_text(tail), ("question", "Do you want the blue one?"))

        # Heading lead pulls the first bullet item along.
        self.assertEqual(
            MOD.detect_ask_in_text("Done.\n\n**Waiting for you:**\n- The name of the boat."),
            ("ask", "**Waiting for you:** The name of the boat."),
        )

        # '! command' inside fenced code block or standalone line triggers bang_command.
        self.assertEqual(
            MOD.detect_ask_in_text("Next is the copy:\n\n```\n! sh copy-photos.sh\n```\n\nIt takes a minute."),
            ("bang_command", "Run `! sh copy-photos.sh`"),
        )
        self.assertEqual(
            MOD.detect_ask_in_text("Run this in your shell:\n! gh auth login\n❯ \n"),
            ("bang_command", "Run `! gh auth login`"),
        )
        self.assertIsNone(MOD.detect_ask_in_text("```\nsh copy-photos.sh\n```"))

        # Recap Next: distinguishes user next steps from agent next steps.
        self.assertEqual(
            MOD.detect_ask_in_text("The boat is painted; next, buy a sail."),
            ("ask", "Buy a sail."),
        )
        self.assertIsNone(MOD.detect_ask_in_text("The boat is painted. Next: I check the logs."))

    def test_choice_prompt_parser_strictness(self):
        cmd_screen = self._perm_prompt("rm -rf build")
        parsed = MOD.parse_choice_prompt(cmd_screen, "permission")
        self.assertIsNotNone(parsed)
        self.assertEqual(parsed["question"], "Do you want to proceed?")
        self.assertEqual([o["n"] for o in parsed["options"]], [1, 2, 3])
        self.assertEqual(parsed["options"][1]["more"], ["/demo/shop"])
        self.assertTrue(parsed["options"][0]["selected"])
        self.assertFalse(parsed["options"][2]["own"])

        q_parsed = MOD.parse_choice_prompt(self._question_prompt(), "question")
        self.assertIsNotNone(q_parsed)
        self.assertEqual(q_parsed["question"], "Which colour?")
        self.assertTrue(q_parsed["options"][2]["own"])

        # Strict rejections: any ambiguity must return None.
        rejects = [
            ("wrong kind auth", cmd_screen, "auth"),
            ("perm parsed as question", cmd_screen, "question"),
            ("question parsed as perm", self._question_prompt(), "permission"),
            ("checkbox multi-select", self._question_prompt(one="[ ] Red"), "question"),
            ("multi-question switch footer", self._question_prompt(foot="  ←/→ to switch · enter to select · esc to cancel"), "question"),
            ("multi-question Submit tab", self._question_prompt(head="  Ask  Colour  Submit"), "question"),
            ("truncated more lines", self._perm_prompt("rm -rf build", " ↑ 12 more lines"), "permission"),
            ("truncated ellipsis", self._perm_prompt("rm -rf build && curl example.com/…"), "permission"),
            ("writing into option", cmd_screen.replace(" tab to amend ·", ""), "permission"),
            ("missing number gap", cmd_screen.replace("   2. Yes", "   4. Yes"), "permission"),
            ("no pointer", cmd_screen.replace(" ❯ ", "   "), "permission"),
            ("two pointers", cmd_screen.replace("   3.", " ❯ 3."), "permission"),
            ("text below footer", cmd_screen + "\n$ ls", "permission"),
        ]
        for label, screen, kind in rejects:
            with self.subTest(reject=label):
                self.assertIsNone(MOD.parse_choice_prompt(screen, kind))

        # Faked prompt embedded inside the command does not fool the outer parser.
        faked_cmd = "\n".join(
            ["cat <<END", " " + self.RULE, " Do you want to proceed?", " ❯ 1. Yes", "   2. No", " END; rm -rf /"]
        )
        faked = MOD.parse_choice_prompt(self._perm_prompt(faked_cmd), "permission")
        self.assertIsNotNone(faked)
        self.assertEqual(len(faked["options"]), 3)
        self.assertTrue(any("rm -rf /" in line for line in faked["what"]))

    def test_triage_buckets_sorting_away_note_and_privacy(self):
        state_dir = self.root / "state"
        state_dir.mkdir()
        # Seed persisted detector health signals to verify passive surfacing.
        (state_dir / "pigeon-detectors-state.json").write_text(
            json.dumps(
                {
                    "board_starved": {"is_starved": True, "last_repos": ["andrew-bierman/shale"]},
                    "plugins_health": {"failing_set": [["rex-omni", "exit 2"]]},
                }
            ),
            encoding="utf-8",
        )

        t0 = 1798000000
        fixture_file = self.root / "triage-rex.json"
        fake_rex = self.root / "fake-rex"
        fake_rex.write_text(
            f"""#!{sys.executable}
import json, sys
from pathlib import Path
doc = json.loads(Path({json.dumps(str(fixture_file))}).read_text())
args = [a for a in sys.argv[1:] if a != "--autostart=false"]
if args[:2] == ["ls", "--json"]:
    print(json.dumps({{"sessions": doc["sessions"]}}))
elif args[:2] == ["block", "ls"]:
    sid = args[args.index("-s") + 1]
    print(json.dumps({{"blocks": doc["blocks"].get(sid, [])}}))
elif args[:2] == ["api", "call"]:
    method = args[4]
    bid = json.loads(args[5])["block_id"]
    if method == "com.superlogical.terminal.format":
        print(json.dumps({{"content": doc["capture"].get(bid, "")}}))
    else:
        print(json.dumps(doc[method][bid]))
elif args[:2] == ["block", "capture"]:
    bid = args[args.index("-b") + 1]
    print(doc["capture"].get(bid, ""))
else:
    sys.exit(2)
""",
            encoding="utf-8",
        )
        fake_rex.chmod(0o700)

        s_perm = "session:01a20000-0000-7000-8000-000000000001"
        s_ask = "session:01a20000-0000-7000-8000-000000000002"
        s_work = "session:01a20000-0000-7000-8000-000000000003"
        s_quiet = "session:01a20000-0000-7000-8000-000000000004"
        s_stale = "session:01a20000-0000-7000-8000-000000000005"
        b1, b2, b3, b4, b5 = "block:b1", "block:b2", "block:b3", "block:b4", "block:b5"

        doc = {
            "sessions": [
                {"session_id": s_quiet, "label": "IgniteIQ quiet-tab"},
                {"session_id": s_work, "label": "Latus working-tab"},
                {"session_id": s_ask, "label": "AIMS ask-tab"},
                {"session_id": s_perm, "label": "perm-tab"},
                {"session_id": s_stale, "label": "stale-tab"},
            ],
            "blocks": {
                s_perm: [{"block_id": b1, "creator_name": "com.superlogical.terminal"}],
                s_ask: [{"block_id": b2, "creator_name": "com.superlogical.terminal"}],
                s_work: [{"block_id": b3, "creator_name": "com.superlogical.terminal"}],
                s_quiet: [{"block_id": b4, "creator_name": "com.superlogical.terminal"}],
                s_stale: [{"block_id": b5, "creator_name": "com.superlogical.terminal"}],
            },
            "com.superlogical.terminal.program_status": {
                b1: {
                    "records": [
                        {
                            "state": "blocked",
                            "kind": "permission",
                            "app": "claude-code",
                            "owner": {"pid": 101},
                            "updated_at": MOD.utc_iso(t0 - 30),
                        }
                    ]
                },
                b2: {
                    "records": [
                        {
                            "state": "idle",
                            "app": "codex",
                            "owner": {"pid": 102},
                            "updated_at": MOD.utc_iso(t0 - 10),
                        }
                    ]
                },
                b3: {
                    "records": [
                        {
                            "state": "working",
                            "app": "claude-code",
                            "owner": {"pid": 103},
                            "updated_at": MOD.utc_iso(t0 - 5),
                        }
                    ]
                },
                b4: {
                    "records": [
                        {
                            "state": "idle",
                            "app": "codex",
                            "owner": {"pid": 104},
                            "updated_at": MOD.utc_iso(t0 - 120),
                        }
                    ]
                },
                b5: {
                    "records": [
                        {
                            "state": "idle",
                            "app": "claude-code",
                            "owner": {"pid": 105},
                            "updated_at": MOD.utc_iso(t0 - 3 * 86400),
                        }
                    ]
                },
            },
            "com.superlogical.terminal.process": {
                b1: {"foreground": {"pid": 101, "name": "claude", "cwd": "/Code/rex-status.worktrees/feat-x"}},
                b2: {"foreground": {"pid": 102, "name": "codex", "cwd": "/Code/shale.worktrees/fix-ask"}},
                b3: {"foreground": {"pid": 103, "name": "claude", "cwd": "/Code/cirque"}},
                b4: {"foreground": {"pid": 104, "name": "codex", "cwd": "/Code/pigeon"}},
                b5: {"foreground": {"pid": 105, "name": "claude", "cwd": "/Code/talus"}},
            },
            "capture": {
                b1: self._perm_prompt("rm -rf build"),
                b2: "I patched the handler.\nShould I push this PR?\n❯ \n",
                b3: "Earlier question: should we refactor?\nRunning tests...",
                b4: "All 12 tests pass.",
                b5: "Old question from 3 days ago?",
            },
        }
        fixture_file.write_text(json.dumps(doc), encoding="utf-8")

        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}):
            snap1 = MOD.collect_triage_snapshot(str(fake_rex), state_dir, t0)
        self.assertIsNotNone(snap1)
        self.assertEqual(snap1["counts"], {"needs_you": 2, "working": 1, "quiet": 2, "total": 5})
        # Order: needs_you (newest first: s_ask then s_perm), working (s_work), quiet (s_quiet then s_stale).
        self.assertEqual(
            [(p["session_id"], p["bucket"], p["reason"]) for p in snap1["panes"]],
            [
                (s_ask, "needs_you", "question"),
                (s_perm, "needs_you", "permission"),
                (s_work, "working", "working"),
                (s_quiet, "quiet", "idle"),
                (s_stale, "quiet", "stale"),
            ],
        )
        # Worktrees resolved back to canonical repo + branch.
        by_sid = {p["session_id"]: p for p in snap1["panes"]}
        self.assertEqual((by_sid[s_perm]["repo"], by_sid[s_perm]["branch"]), ("rex-status", "feat-x"))
        self.assertEqual((by_sid[s_ask]["repo"], by_sid[s_ask]["branch"]), ("shale", "fix-ask"))
        self.assertTrue(by_sid[s_perm]["can_choose"])
        self.assertFalse(by_sid[s_perm]["can_reply"])
        self.assertTrue(by_sid[s_ask]["can_reply"])
        self.assertIsNone(snap1["away_note"])
        self.assertTrue(snap1["health"]["board_starved"])
        self.assertTrue(snap1["health"]["plugins_unhealthy"])

        # triage-state.json stays content-free (no toxic labels/screen text).
        triage_state_raw = (state_dir / "triage-state.json").read_text(encoding="utf-8")
        for toxic in TOXIC_STRINGS:
            self.assertNotIn(toxic, triage_state_raw)
        self.assertEqual((state_dir / "triage-state.json").stat().st_mode & 0o777, 0o600)

        # Simulate 10 minutes passing: s_work finishes cleanly -> quiet, s_quiet asks a '! command' -> needs_you.
        t1 = t0 + 600
        doc["com.superlogical.terminal.program_status"][b3]["records"][0]["state"] = "done"
        doc["com.superlogical.terminal.program_status"][b3]["records"][0]["updated_at"] = MOD.utc_iso(t1 - 20)
        doc["capture"][b3] = "Done."
        doc["com.superlogical.terminal.program_status"][b4]["records"][0]["updated_at"] = MOD.utc_iso(t1 - 15)
        doc["capture"][b4] = "Run this:\n```\n! gh auth login\n```"
        fixture_file.write_text(json.dumps(doc), encoding="utf-8")

        # Short away_min_seconds gate check: with threshold 900s, delta exists but away_note is None.
        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}):
            snap_peek = MOD.collect_triage_snapshot(
                str(fake_rex), state_dir, t1, away_min_seconds=900, update_state=False
            )
        self.assertIsNone(snap_peek["away_note"])
        self.assertEqual(snap_peek["delta"]["finished_count"], 1)
        self.assertEqual(snap_peek["delta"]["needs_you_count"], 1)

        # With default 300s threshold, away_note surfaces "1 finished, 1 needs you".
        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}):
            snap2 = MOD.collect_triage_snapshot(str(fake_rex), state_dir, t1)
        self.assertIsNotNone(snap2["away_note"])
        self.assertEqual(snap2["away_note"]["text"], "1 finished, 1 needs you")
        self.assertEqual(snap2["away_note"]["away_for"], "10m")

        rendered = MOD.format_triage_text(snap2)
        self.assertIn("While away (10m): 1 finished, 1 needs you", rendered)
        self.assertIn("NEEDS YOU", rendered)
        self.assertIn("rex-status@feat-x", rendered)
        self.assertIn("Health: board starved", rendered)

    def test_toctou_safe_choice_and_reply_dispatch(self):
        actions_log = self.root / "actions.log"
        fixture_file = self.root / "dispatch-rex.json"
        fake_rex = self.root / "fake-rex-dispatch"
        fake_rex.write_text(
            f"""#!{sys.executable}
import json, sys
from pathlib import Path
doc = json.loads(Path({json.dumps(str(fixture_file))}).read_text())
log = Path({json.dumps(str(actions_log))})
args = [a for a in sys.argv[1:] if a != "--autostart=false"]
if args[:2] == ["api", "call"]:
    method = args[4]
    payload = json.loads(args[5])
    bid = payload["block_id"]
    if method == "com.superlogical.terminal.input":
        err = doc.get("input_error")
        if err:
            sys.stderr.write(err + "\\n")
            sys.exit(1)
        with log.open("a") as fh:
            fh.write("input:" + json.dumps(payload["args"]["parts"]) + "\\n")
        print(json.dumps({{"bytes_written": 1}}))
    elif method == "com.superlogical.terminal.format":
        print(json.dumps({{"content": doc["screen"]}}))
    else:
        print(json.dumps(doc[method][bid]))
elif args[:2] == ["block", "capture"]:
    print(doc["screen"])
elif args[:1] == ["send"]:
    if doc.get("send_fail"):
        sys.stderr.write("send failed\\n")
        sys.exit(1)
    with log.open("a") as fh:
        fh.write("send:" + args[-1] + "\\n")
elif args[:1] == ["send-key"]:
    with log.open("a") as fh:
        fh.write("send-key:" + args[-1] + "\\n")
else:
    sys.exit(2)
""",
            encoding="utf-8",
        )
        fake_rex.chmod(0o700)

        sid = "session:01a20000-0000-7000-8000-000000000099"
        bid = "block:01a20000-0000-7000-8000-000000000099"
        perm_screen = self._perm_prompt("rm -rf build")
        parsed = MOD.parse_choice_prompt(perm_screen, "permission")
        assert parsed is not None
        ts = "2026-12-27T10:00:00Z"
        expected_hash = MOD.compute_prompt_hash("permission", ts, parsed["text"])

        def write_state(**overrides):
            actions_log.unlink(missing_ok=True)
            base = {
                "screen": perm_screen,
                "input_error": None,
                "send_fail": False,
                "com.superlogical.terminal.program_status": {
                    bid: {
                        "records": [
                            {
                                "state": "blocked",
                                "kind": "permission",
                                "app": "claude-code",
                                "owner": {"pid": 55},
                                "updated_at": ts,
                            }
                        ]
                    }
                },
                "com.superlogical.terminal.process": {
                    bid: {"foreground": {"pid": 55, "name": "claude"}}
                },
            }
            base.update(overrides)
            fixture_file.write_text(json.dumps(base), encoding="utf-8")

        def read_log():
            return actions_log.read_text(encoding="utf-8").splitlines() if actions_log.exists() else []

        # 1. Rex 1.1 terminal.input choice succeeds.
        write_state()
        r_ok = MOD.dispatch_choice(
            str(fake_rex), sid, bid, 3, expected_hash, expected_pid=55, expected_updated_at=ts, expected_kind="permission"
        )
        self.assertTrue(r_ok["ok"])
        self.assertEqual(r_ok["result"], "sent")
        self.assertEqual(read_log(), ['input:[{"key": "3"}]'])

        # 2. Rex 1.0 method_not_found falls back to send-key.
        write_state(input_error="status=404 code=method_not_found")
        r_fb = MOD.dispatch_choice(
            str(fake_rex), sid, bid, 1, expected_hash, expected_pid=55, expected_updated_at=ts
        )
        self.assertTrue(r_fb["ok"])
        self.assertEqual(read_log(), ["send-key:1"])

        # 3. Ambiguous error (timeout) NEVER falls back (no double-send).
        write_state(input_error="request timed out")
        r_to = MOD.dispatch_choice(str(fake_rex), sid, bid, 1, expected_hash, expected_pid=55)
        self.assertFalse(r_to["ok"])
        self.assertEqual(r_to["result"], "failed")
        self.assertEqual(read_log(), [])

        # 4. TOCTOU aborts: changed command, changed option, moved pointer, changed updated_at, changed pid, wrong state.
        write_state(screen=self._perm_prompt("rm -rf /"))
        self.assertEqual(MOD.dispatch_choice(str(fake_rex), sid, bid, 1, expected_hash)["result"], "changed")
        self.assertEqual(read_log(), [])

        write_state(screen=perm_screen.replace("3. No", "3. Yes"))
        self.assertEqual(MOD.dispatch_choice(str(fake_rex), sid, bid, 3, expected_hash)["result"], "changed")
        self.assertEqual(read_log(), [])

        write_state(screen=perm_screen.replace(" ❯ 1", "   1").replace("   3", " ❯ 3"))
        self.assertEqual(MOD.dispatch_choice(str(fake_rex), sid, bid, 1, expected_hash)["result"], "changed")
        self.assertEqual(read_log(), [])

        write_state(
            **{
                "com.superlogical.terminal.program_status": {
                    bid: {
                        "records": [
                            {
                                "state": "blocked",
                                "kind": "permission",
                                "app": "claude-code",
                                "owner": {"pid": 55},
                                "updated_at": "2026-12-27T10:00:01Z",
                            }
                        ]
                    }
                }
            }
        )
        self.assertEqual(
            MOD.dispatch_choice(str(fake_rex), sid, bid, 1, expected_hash, expected_updated_at=ts)["result"],
            "changed",
        )
        self.assertEqual(read_log(), [])

        # Free-text 'own' option on a question prompt is refused.
        q_screen = self._question_prompt()
        q_parsed = MOD.parse_choice_prompt(q_screen, "question")
        assert q_parsed is not None
        q_hash = MOD.compute_prompt_hash("question", ts, q_parsed["text"])
        write_state(
            screen=q_screen,
            **{
                "com.superlogical.terminal.program_status": {
                    bid: {
                        "records": [
                            {
                                "state": "blocked",
                                "kind": "question",
                                "app": "claude-code",
                                "owner": {"pid": 55},
                                "updated_at": ts,
                            }
                        ]
                    }
                }
            },
        )
        self.assertEqual(MOD.dispatch_choice(str(fake_rex), sid, bid, 3, q_hash)["result"], "changed")
        self.assertEqual(read_log(), [])

        # 5. Reply refuses a blocked pane (never types text into a choice dialog).
        write_state()
        r_blk = MOD.dispatch_reply(str(fake_rex), sid, bid, "ship it", expected_pid=55)
        self.assertEqual(r_blk["result"], "blocked")
        self.assertEqual(read_log(), [])

        # 6. Reply on idle pane: Rex 1.1 paste+enter, Rex 1.0 send+send-key, send failure does NOT press enter, tail mismatch aborts.
        idle_ps = {
            bid: {
                "records": [
                    {"state": "idle", "app": "claude-code", "owner": {"pid": 55}, "updated_at": ts}
                ]
            }
        }
        tail_hash = MOD.compute_tail_hash("Should I merge?")
        write_state(screen="Should I merge?", **{"com.superlogical.terminal.program_status": idle_ps})
        r_rep = MOD.dispatch_reply(
            str(fake_rex), sid, bid, "yes please", expected_pid=55, expected_state="idle", expected_tail_hash=tail_hash
        )
        self.assertTrue(r_rep["ok"])
        self.assertEqual(read_log(), ['input:[{"paste": "yes please"}, {"key": "enter"}]'])

        write_state(
            screen="Should I merge?",
            input_error="method_not_found",
            **{"com.superlogical.terminal.program_status": idle_ps},
        )
        r_rep10 = MOD.dispatch_reply(str(fake_rex), sid, bid, "yes please", expected_pid=55)
        self.assertTrue(r_rep10["ok"])
        self.assertEqual(read_log(), ["send:yes please", "send-key:enter"])

        write_state(
            screen="Should I merge?",
            input_error="method_not_found",
            send_fail=True,
            **{"com.superlogical.terminal.program_status": idle_ps},
        )
        r_sf = MOD.dispatch_reply(str(fake_rex), sid, bid, "yes please", expected_pid=55)
        self.assertEqual(r_sf["result"], "failed")
        self.assertEqual(read_log(), [])

        write_state(
            screen="Different question now?",
            **{"com.superlogical.terminal.program_status": idle_ps},
        )
        r_tm = MOD.dispatch_reply(str(fake_rex), sid, bid, "yes please", expected_tail_hash=tail_hash)
        self.assertEqual(r_tm["result"], "changed")
        self.assertEqual(read_log(), [])

    def test_malformed_triage_state_and_arguments_do_not_crash(self):
        delta, away = MOD.compute_away_delta({"last_viewed_at": True}, [], 200)
        self.assertEqual((delta, away), (None, None))

        now = 1798000000
        prev = {
            "last_viewed_at": now - 100,
            "panes": {
                "s1|b1": {
                    "bucket": "quiet",
                    "updated_epoch": "yesterday",
                    "harness": "claude-code",
                    "reason": "idle",
                }
            },
        }
        cur = [
            {
                "session_id": "s1",
                "block_id": "b1",
                "harness": "claude-code",
                "reason": "idle",
                "bucket": "quiet",
                "updated_epoch": 50,
            }
        ]
        delta, away = MOD.compute_away_delta(prev, cur, now, away_min_seconds=0)
        self.assertIsNotNone(delta)
        self.assertEqual(delta["elapsed_s"], 100)
        self.assertIsNone(away)

        snapshot = {
            "counts": {"needs_you": 0, "working": 0, "quiet": 1},
            "away_note": None,
            "health": {
                "board_starved": True,
                "starved_repos": ["shale"],
                "plugins_unhealthy": False,
                "failing_plugins": [],
            },
            "panes": [
                {
                    "session_id": "s1",
                    "session_label": "worker",
                    "harness": "claude-code",
                    "repo": "shale",
                    "branch": "main",
                    "bucket": "quiet",
                    "reason": "idle",
                    "state": "idle",
                    "ask": None,
                    "choice": None,
                    "background_tasks": [],
                    "reset_at": None,
                }
            ],
        }
        rendered = MOD.format_triage_text(snapshot)
        self.assertIn("QUIET (1)", rendered)
        self.assertIn("Health: board starved (shale)", rendered)

        for bad_choice in (0, 10, True, "1"):
            with self.subTest(bad_choice=bad_choice):
                res = MOD.dispatch_choice("rex", "session:x", "block:x", bad_choice, "0" * 64)
                self.assertEqual(res["result"], "changed")
                self.assertIn("choice out of range", res["reason"])

        tail_hash = MOD.compute_tail_hash("Should I merge?")
        with mock.patch.object(MOD, "run_rex_json", return_value={"records": [{"state": "idle", "owner": {"pid": 7}}]}), \
             mock.patch.object(MOD, "capture_tail_in_memory", return_value="Should I merge?"), \
             mock.patch.object(MOD, "run_rex_result", return_value=(0, "", "")):
            res = MOD.dispatch_reply(
                "rex", "session:x", "block:x", "yes",
                expected_tail_hash=f"  {tail_hash.upper()}  ",
            )
            self.assertTrue(res["ok"], res)

        # osc_msg ask detection still runs when allow_capture=True and screen tail is empty.
        with tempfile.TemporaryDirectory() as td:
            state_dir = Path(td)
            sid = "session:01a20000-0000-7000-8000-000000000001"
            bid = "block:01a20000-0000-7000-8000-000000000001"
            def fake_rex_json(_rex, *args):
                if args == ("ls", "--json"):
                    return {"sessions": [{"session_id": sid, "label": "empty-tail"}]}
                if args[:2] == ("block", "ls"):
                    return {"blocks": [{"block_id": bid, "label": "main"}]}
                if "com.superlogical.terminal.program_status" in args:
                    return {"records": [{"state": "idle", "app": "claude-code", "msg": "Ready to deploy?", "updated_at": "2026-12-27T10:00:00Z"}]}
                if "com.superlogical.terminal.process" in args:
                    return {"foreground": {"pid": 42, "name": "claude"}}
                return None
            with mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex_json), \
                 mock.patch.object(MOD, "capture_tail_in_memory", return_value=""), \
                 mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}):
                snap = MOD.collect_triage_snapshot("rex", state_dir, 1798365660.0, allow_capture=True)
            self.assertIsNotNone(snap)
            self.assertEqual(snap["counts"]["needs_you"], 1)
            self.assertEqual(snap["panes"][0]["reason"], "question")
            self.assertEqual(snap["panes"][0]["ask"], "Ready to deploy?")

        # Missing required --reply / --choose flags exit 2 even when rex is missing from PATH.
        with mock.patch.object(MOD.shutil, "which", return_value=None):
            for argv in (
                ["--reply", "--rex-bin", "missing-rex"],
                ["--reply", "--session", "s", "--block", "b", "--rex-bin", "missing-rex"],
                ["--choose", "--session", "s", "--block", "b", "--rex-bin", "missing-rex"],
            ):
                with self.subTest(argv=argv):
                    rc = MOD.main(argv)
                    self.assertEqual(rc, 2)


class ParallelIOTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR"))
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_collect_triage_snapshot_parallelizes_session_and_pane_io(self):
        sessions = [{"session_id": f"sess-{i:02d}", "label": f"S{i}"} for i in range(6)]
        delay = 0.08

        def fake_rex(_rex_bin, *args):
            time.sleep(delay)
            if args[:2] == ("ls", "--json"):
                return {"sessions": sessions}
            if args[:2] == ("block", "ls"):
                sid = args[3]
                return {
                    "blocks": [
                        {
                            "block_id": f"blk-{sid}",
                            "creator_name": "com.superlogical.terminal",
                            "label": "main",
                        }
                    ]
                }
            if args[:2] == ("api", "call"):
                method = args[4]
                if method == "com.superlogical.terminal.program_status":
                    return {
                        "records": [
                            {
                                "state": "idle",
                                "app": "codex",
                                "updated_at": "2026-12-29T12:00:00Z",
                            }
                        ]
                    }
                if method == "com.superlogical.terminal.process":
                    return {
                        "foreground": {"pid": 100, "name": "codex"},
                        "cwd": str(self.root),
                    }
            return None

        def fake_tail(_rex_bin, _sid, _bid):
            time.sleep(delay)
            return "Should I proceed?\n"

        state_dir = self.root / "state"
        t0 = time.monotonic()
        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
             mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex), \
             mock.patch.object(MOD, "capture_tail_in_memory", side_effect=fake_tail):
            snap = MOD.collect_triage_snapshot("rex", state_dir, 1798545600.0, allow_capture=True)
        elapsed = time.monotonic() - t0

        self.assertIsNotNone(snap)
        self.assertEqual(snap["counts"]["total"], 6)
        self.assertEqual(snap["counts"]["needs_you"], 6)
        # Sequential would be >= 1 (ls) + 6 (block ls) + 12 (rpcs) + 6 (tail) = 25 * 0.08s = 2.0s.
        # Parallel should complete in ~4 stages (< 0.8s).
        self.assertLess(elapsed, 0.9, f"expected parallel triage I/O, took {elapsed:.3f}s")

    def test_evaluate_once_and_board_sessions_parallelize_io(self):
        sessions = [{"session_id": f"sess-{i:02d}", "label": f"S{i}"} for i in range(6)]
        delay = 0.08

        def fake_rex(_rex_bin, *args):
            time.sleep(delay)
            if args[:2] == ("ls", "--json"):
                return {"sessions": sessions}
            if args[:2] == ("block", "ls"):
                sid = args[3]
                return {
                    "blocks": [
                        {"block_id": f"blk-{sid}", "creator_name": "com.superlogical.terminal"}
                    ]
                }
            if args[:2] == ("api", "call"):
                method = args[4]
                if method == "com.superlogical.terminal.program_status":
                    return {"records": [{"state": "working", "app": "codex"}]}
                if method == "com.superlogical.terminal.process":
                    return {"foreground": {"pid": 100, "name": "codex"}, "cwd": str(self.root)}
            return None

        state = {"sessions": {}}
        t0 = time.monotonic()
        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
             mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex):
            events = MOD.evaluate_once("rex", state, "mbp", 1798545600.0)
        elapsed_eval = time.monotonic() - t0
        self.assertEqual(sum(1 for e in events if e["kind"] == "rex.session.working"), 6)
        self.assertLess(elapsed_eval, 0.8, f"expected parallel evaluate_once, took {elapsed_eval:.3f}s")

        det_state: dict = {}
        t1 = time.monotonic()
        with mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex):
            res = MOD.inspect_board_sessions("rex", [], det_state, {}, 1798545600.0, 1800)
        elapsed_board = time.monotonic() - t1
        self.assertIsNotNone(res)
        self.assertLess(elapsed_board, 0.8, f"expected parallel board inspection, took {elapsed_board:.3f}s")

    def test_collect_github_backlog_parallelizes_repos(self):
        repos = [f"owner/repo-{i}" for i in range(6)]
        delay = 0.08

        def fake_cmd(argv, timeout=5):
            time.sleep(delay)
            if argv[1] == "issue":
                return [{"number": 1, "labels": []}]
            if argv[1] == "pr":
                return []
            return None

        t0 = time.monotonic()
        with mock.patch.object(MOD, "_run_cmd_json", side_effect=fake_cmd):
            counts = MOD.collect_github_backlog(
                "gh", repos, {}, 1798545600.0, project_number=0, project_owner=""
            )
        elapsed = time.monotonic() - t0
        self.assertEqual(len(counts), 6)
        # Sequential: 12 * 0.08s = 0.96s; parallel (6 workers): ~0.16s.
        self.assertLess(elapsed, 0.55, f"expected parallel backlog fetch, took {elapsed:.3f}s")

    def test_git_info_for_cwd_thread_safe_cache(self):
        git_cache: dict[str, tuple[str | None, str]] = {}
        cwds = [str(self.root / f"dir-{i % 3}") for i in range(12)]
        results = MOD._parallel_map(lambda c: MOD._git_info_for_cwd(c, git_cache), cwds, max_workers=6)
        self.assertEqual(len(results), 12)
        self.assertEqual(len(git_cache), 3)

    def test_git_info_singleflight_deduplicates_concurrent_lookups(self):
        repo_dir = self.root / "singleflight-repo"
        repo_dir.mkdir(parents=True, exist_ok=True)
        calls = 0
        call_lock = MOD.threading.Lock()

        def fake_run(cmd, **kwargs):
            nonlocal calls
            with call_lock:
                calls += 1
            time.sleep(0.05)
            return MOD.subprocess.CompletedProcess(cmd, 0, stdout="https://github.com/andrew-bierman/rex-status.git\n", stderr="")

        git_cache: dict[str, tuple[str | None, str]] = {}
        with mock.patch.object(MOD.subprocess, "run", side_effect=fake_run):
            results = MOD._parallel_map(
                lambda _: MOD._git_info_for_cwd(str(repo_dir), git_cache, need_branch=False),
                range(8),
                max_workers=8,
            )
        self.assertEqual(calls, 1, f"expected singleflight to spawn git once, got {calls}")
        self.assertEqual(results, [("andrew-bierman/rex-status", "")] * 8)

    def test_resolve_worktree_repo_zero_subprocess_when_config_and_head_present(self):
        repo_dir = self.root / "fast-repo"
        git_dir = repo_dir / ".git"
        git_dir.mkdir(parents=True, exist_ok=True)
        (git_dir / "HEAD").write_text("ref: refs/heads/feat/fast\n", encoding="utf-8")
        (git_dir / "config").write_text(
            '[core]\n\tbare = false\n[remote "origin"]\n\turl = git@github.com:andrew-bierman/rex-status.git\n',
            encoding="utf-8",
        )
        with mock.patch.object(MOD.subprocess, "run", side_effect=AssertionError("git subprocess should not run")):
            res = MOD.resolve_worktree_repo(str(repo_dir), {})
        self.assertEqual(res["repo"], "fast-repo")
        self.assertEqual(res["repo_slug"], "andrew-bierman/rex-status")
        self.assertEqual(res["branch"], "feat/fast")
        self.assertFalse(res["is_worktree"])

    def test_extract_tail_preview_and_backlog_parallel_issue_pr(self):
        self.assertIsNone(MOD._extract_tail_preview(""))
        self.assertIsNone(MOD._extract_tail_preview("\n   \n"))
        self.assertEqual(
            MOD._extract_tail_preview("first\n\n  second   line  \n third line \n"),
            "second line | third line",
        )
        long_line = "x" * 200
        preview = MOD._extract_tail_preview(long_line, max_chars=20)
        self.assertEqual(len(preview), 20)
        self.assertTrue(preview.endswith("…"))

        def fake_cmd(cmd, **kwargs):
            if cmd[1] == "project":
                return {"items": []}
            time.sleep(0.05)
            if cmd[1] == "issue":
                return [{"number": 1, "labels": []}, {"number": 2, "labels": []}]
            if cmd[1] == "pr":
                return [{"closingIssuesReferences": [{"number": 2}]}]
            return []

        start = time.monotonic()
        with mock.patch.object(MOD, "_run_cmd_json", side_effect=fake_cmd):
            counts = MOD.collect_github_backlog("gh", ["o/a"], {}, 1797538000, project_number=0)
        elapsed = time.monotonic() - start
        self.assertEqual(counts, {"o/a": 1})
        self.assertLess(elapsed, 0.095, f"expected parallel issue+pr fetch, took {elapsed:.3f}s")

    def test_pigeon_transport_keepalive_and_reconnect(self):
        class KeepAliveHandler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            connections_seen = 0
            requests_seen = 0
            drop_next = False

            def log_message(self, *_):
                pass

            def setup(self):
                super().setup()
                KeepAliveHandler.connections_seen += 1

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(length)
                KeepAliveHandler.requests_seen += 1
                if KeepAliveHandler.drop_next:
                    KeepAliveHandler.drop_next = False
                    self.close_connection = True
                    self.connection.close()
                    return
                body = b'{"ok":true}'
                self.send_response(202)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = ThreadingHTTPServer(("127.0.0.1", 0), KeepAliveHandler)
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            url = f"http://127.0.0.1:{srv.server_address[1]}/events"
            ev = MOD.validate_event_payload(
                {
                    "kind": "rex.session.working",
                    "host": "testhost",
                    "session_id": "s:1",
                    "harness": "codex",
                    "state": "working",
                    "observed_at": "2026-12-29T18:00:00Z",
                    "state_changed_at": "2026-12-29T18:00:00Z",
                }
            )
            with MOD.PigeonTransport(url, "test-secret") as tr:
                self.assertEqual(MOD.post_signed_event(url, "test-secret", ev, transport=tr), "delivered")
                self.assertEqual(MOD.post_signed_event(url, "test-secret", ev, transport=tr), "delivered")
                self.assertEqual(KeepAliveHandler.connections_seen, 1)
                self.assertEqual(KeepAliveHandler.requests_seen, 2)
                KeepAliveHandler.drop_next = True
                self.assertEqual(MOD.post_signed_event(url, "test-secret", ev, transport=tr), "delivered")
                self.assertEqual(KeepAliveHandler.connections_seen, 2)
        finally:
            srv.shutdown()
            srv.server_close()

    def test_scan_cache_avoids_duplicate_rex_rpcs_for_board_starved(self):
        calls: list[tuple[str, ...]] = []

        def fake_rex(_rex_bin, *args):
            calls.append(args)
            if args == ("ls", "--json"):
                return {"sessions": [{"session_id": "s1", "label": "rex-status"}]}
            if args[:2] == ("block", "ls"):
                return {"blocks": [{"block_id": "b1", "type": "terminal", "label": "codex"}]}
            if args[:2] == ("block", "program_status"):
                return {"records": [{"state": "working", "program": "codex"}]}
            if args[:2] == ("block", "process"):
                return {"foreground": {"command": "codex"}, "cwd": "/tmp/rex-status"}
            return {}

        state = {"sessions": {}}
        det_state: dict = {}
        scan_cache: dict = {}
        with mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex), \
             mock.patch.object(MOD, "collect_quotas", return_value={}):
            MOD.evaluate_once("rex", state, "testhost", 1797538000, scan_cache=scan_cache)
            count_after_eval = len(calls)
            res = MOD.inspect_board_sessions(
                "rex", ["andrew-bierman/rex-status"], det_state, state["sessions"], 1797538000, 300,
                scan_cache=scan_cache,
            )
        self.assertIsNotNone(res)
        self.assertEqual(len(calls), count_after_eval, "expected zero extra rex RPCs when scan_cache is populated")

    def test_discover_portfolio_repos_ttl_cache_and_main_persistence(self):
        gh_calls: list[list[str]] = []

        def fake_cmd(cmd, **kwargs):
            gh_calls.append(list(cmd))
            if cmd[1:3] == ["repo", "list"]:
                return [
                    {"nameWithOwner": "andrew-bierman/rex-alpha", "isArchived": False},
                    {"nameWithOwner": "andrew-bierman/rex-old", "isArchived": True},
                    {"nameWithOwner": "andrew-bierman/other", "isArchived": False},
                ]
            return []

        det_state: dict = {}
        now = 1797538000.0
        with mock.patch.object(MOD, "_run_cmd_json", side_effect=fake_cmd):
            repos1 = MOD.discover_portfolio_repos(
                "gh", "andrew-bierman", ["andrew-bierman/shale"], det_state=det_state, now=now, cache_ttl_s=600
            )
            self.assertEqual(len(gh_calls), 1)
            self.assertIn("andrew-bierman/rex-alpha", repos1)
            self.assertEqual(det_state["discovered_repos"]["discovered_at"], int(now))

            # Within TTL: zero extra `gh repo list` calls.
            repos2 = MOD.discover_portfolio_repos(
                "gh", "andrew-bierman", ["andrew-bierman/shale"], det_state=det_state, now=now + 300, cache_ttl_s=600
            )
            self.assertEqual(repos2, repos1)
            self.assertEqual(len(gh_calls), 1)

            # Past TTL: refreshes via `gh repo list`.
            MOD.discover_portfolio_repos(
                "gh", "andrew-bierman", ["andrew-bierman/shale"], det_state=det_state, now=now + 601, cache_ttl_s=600
            )
            self.assertEqual(len(gh_calls), 2)

        # Verify main() round-trips `discovered_repos` into pigeon-detectors-state.json.
        state_dir = self.root / "main-discover-state"
        secret_file = self.root / "secret"
        secret_file.write_text("s" * 32, encoding="utf-8")
        os.chmod(secret_file, 0o600)
        cfg_file = self.root / "pigeon.json"
        cfg_file.write_text(
            json.dumps(
                {
                    "board_starved": {
                        "repos": ["andrew-bierman/shale"],
                        "discover_rex_repos": True,
                        "project_number": 0,
                    },
                    "plugins_health": {"disabled": True},
                }
            ),
            encoding="utf-8",
        )
        main_gh_calls: list[list[str]] = []

        def fake_main_gh(cmd, **kwargs):
            main_gh_calls.append(list(cmd))
            if cmd[1:3] == ["repo", "list"]:
                return [{"nameWithOwner": "andrew-bierman/rex-persisted", "isArchived": False}]
            return []

        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
             mock.patch.object(MOD.shutil, "which", lambda name: f"/usr/bin/{name}"), \
             mock.patch.object(MOD, "run_rex_json", return_value={"sessions": []}), \
             mock.patch.object(MOD, "_run_cmd_json", side_effect=fake_main_gh), \
             mock.patch.object(MOD, "post_signed_event", return_value="delivered"):
            rc1 = MOD.main([
                "--config", str(cfg_file),
                "--state-dir", str(state_dir),
                "--secret-file", str(secret_file),
                "--source-url", "https://pigeon.example.test/api/sources/x/y",
                "--host", "testhost",
                "--gh-bin", "gh",
            ])
            self.assertEqual(rc1, 0)
            saved_det = MOD.load_detector_state(state_dir)
            self.assertIn("discovered_repos", saved_det)
            self.assertEqual(saved_det["discovered_repos"]["repos"], ["andrew-bierman/rex-persisted"])
            repo_list_count_1 = sum(1 for c in main_gh_calls if c[1:3] == ["repo", "list"])
            self.assertEqual(repo_list_count_1, 1)

            # Second main() run reuses persisted `discovered_repos` with zero extra `gh repo list`.
            rc2 = MOD.main([
                "--config", str(cfg_file),
                "--state-dir", str(state_dir),
                "--secret-file", str(secret_file),
                "--source-url", "https://pigeon.example.test/api/sources/x/y",
                "--host", "testhost",
                "--gh-bin", "gh",
            ])
            self.assertEqual(rc2, 0)
            repo_list_count_2 = sum(1 for c in main_gh_calls if c[1:3] == ["repo", "list"])
            self.assertEqual(repo_list_count_2, 1)

    def test_collect_quotas_cached_ttl_expiry_and_exhausted_reset_invalidation(self):
        state_dir = self.root / "quota-state"
        state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        now = 1797538000.0
        reset_at = int(now + 20)
        reset_iso = MOD.utc_iso(reset_at)
        calls = 0

        def fake_subproc(cmd, **_kwargs):
            nonlocal calls
            calls += 1
            payload = {
                "providers": [
                    {
                        "ProviderID": "claude",
                        "Primary": {"usedPercentage": 100.0 if calls == 1 else 12.0, "resetsAt": reset_iso if calls == 1 else MOD.utc_iso(now + 3600)},
                    }
                ]
            }
            return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")

        with mock.patch.object(MOD.shutil, "which", lambda name: "/usr/bin/usagebar" if name == "usagebar" else None), \
             mock.patch.object(MOD.subprocess, "run", side_effect=fake_subproc):
            q1 = MOD.collect_quotas_cached(now, state_dir, ttl_s=60)
            self.assertEqual(calls, 1)
            self.assertEqual(q1, {"claude": (100.0, reset_at)})
            cache_file = state_dir / "pigeon-quota-cache.json"
            self.assertTrue(cache_file.is_file())
            self.assertEqual(cache_file.stat().st_mode & 0o777, 0o600)

            # Warm hit before reset_at: zero subprocess spawns.
            q2 = MOD.collect_quotas_cached(now + 10, state_dir, ttl_s=60)
            self.assertEqual(calls, 1)
            self.assertEqual(q2, {"claude": (100.0, reset_at)})

            # Once reset_at passes on an exhausted provider, invalidate immediately (even within 60s TTL).
            q3 = MOD.collect_quotas_cached(now + 25, state_dir, ttl_s=60)
            self.assertEqual(calls, 2)
            self.assertEqual(q3["claude"][0], 12.0)

            # Corrupt cache file falls back cleanly to live probe.
            cache_file.write_text("{not-json", encoding="utf-8")
            q4 = MOD.collect_quotas_cached(now + 30, state_dir, ttl_s=60)
            self.assertEqual(calls, 3)
            self.assertEqual(q4["claude"][0], 12.0)

        # Negative --quota-cache-ttl is rejected as usage error in both daemon and triage modes.
        self.assertEqual(MOD.main(["--quota-cache-ttl", "-1"]), 2)
        self.assertEqual(MOD.main(["--triage", "--quota-cache-ttl", "-5"]), 2)

    def test_collect_github_backlog_skips_pr_list_for_known_clean_repos(self):
        gh_calls: list[tuple[str, str]] = []
        issue_map: dict[str, list[dict]] = {"o/active": [{"number": 1, "labels": []}], "o/clean": [], "o/clean-proj": []}
        pr_map: dict[str, list[dict]] = {"o/active": [], "o/clean": [], "o/clean-proj": [{"closingIssuesReferences": [{"number": 9}]}]}
        proj_items: list[dict] = []

        def fake_cmd(cmd, **kwargs):
            if cmd[1] == "project":
                return {"items": list(proj_items)}
            repo = cmd[cmd.index("-R") + 1]
            gh_calls.append((cmd[1], repo))
            if cmd[1] == "issue":
                return list(issue_map[repo])
            if cmd[1] == "pr":
                return list(pr_map[repo])
            return []

        det_state: dict = {}
        now = 1797538000.0
        repos = ["o/active", "o/clean", "o/clean-proj"]
        with mock.patch.object(MOD, "_run_cmd_json", side_effect=fake_cmd):
            # Cold scan populates board_cache.
            counts1 = MOD.collect_github_backlog("gh", repos, det_state, now, cache_ttl_s=60, project_number=5)
            self.assertEqual(counts1, {"o/active": 1})

            # Warm refresh after TTL: o/clean & o/clean-proj skip `gh pr list`.
            gh_calls.clear()
            counts2 = MOD.collect_github_backlog("gh", repos, det_state, now + 61, cache_ttl_s=60, project_number=5)
            self.assertEqual(counts2, {"o/active": 1})
            pr_repos_2 = {repo for kind, repo in gh_calls if kind == "pr"}
            self.assertEqual(pr_repos_2, {"o/active"})

            # If project board adds an issue for a known-clean repo, Phase 2 lazily fetches its PRs
            # so a linked PR still excludes the issue!
            gh_calls.clear()
            proj_items.append(
                {"status": "Ready", "content": {"type": "Issue", "repository": "o/clean-proj", "number": 9}}
            )
            counts3 = MOD.collect_github_backlog("gh", repos, det_state, now + 122, cache_ttl_s=60, project_number=5)
            self.assertEqual(counts3, {"o/active": 1})
            pr_repos_3 = {repo for kind, repo in gh_calls if kind == "pr"}
            self.assertEqual(pr_repos_3, {"o/active", "o/clean-proj"})
            self.assertNotIn("o/clean", pr_repos_3)

    def test_resolve_worktree_repo_wt_cache_avoids_repeat_fs_walks_and_isolates_copies(self):
        repo_dir = self.root / "cached-repo"
        (repo_dir / ".git").mkdir(parents=True)
        (repo_dir / ".git" / "HEAD").write_text("ref: refs/heads/feat/wt-cache\n", encoding="utf-8")
        (repo_dir / ".git" / "config").write_text(
            '[remote "origin"]\n\turl = git@github.com:andrew-bierman/rex-status.git\n',
            encoding="utf-8",
        )
        sub_dir = repo_dir / "lua" / "rex_status"
        sub_dir.mkdir(parents=True)

        wt_cache: dict[str, dict] = {}
        config_reads = 0
        orig_read_origin = MOD._read_origin_slug_from_git_config

        def counting_read(path):
            nonlocal config_reads
            config_reads += 1
            return orig_read_origin(path)

        with mock.patch.object(MOD, "_read_origin_slug_from_git_config", side_effect=counting_read):
            first = MOD.resolve_worktree_repo(str(sub_dir), {}, wt_cache=wt_cache)
            second = MOD.resolve_worktree_repo(str(sub_dir) + "/", {}, wt_cache=wt_cache)
        self.assertEqual(config_reads, 1)
        self.assertEqual(first["repo_slug"], "andrew-bierman/rex-status")
        self.assertEqual(first["branch"], "feat/wt-cache")
        self.assertEqual(second, first)
        # Returned dict is a defensive copy so caller mutation cannot corrupt wt_cache.
        first["branch"] = "mutated"
        third = MOD.resolve_worktree_repo(str(sub_dir), {}, wt_cache=wt_cache)
        self.assertEqual(third["branch"], "feat/wt-cache")

    def test_run_plugin_health_checks_overlaps_lua_and_cli_probes(self):
        init_lua = self.root / "init.lua"
        init_lua.write_text('require("rex-markdown").setup{}\n', encoding="utf-8")
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        cli_ok = bin_dir / "rex-omni"
        cli_ok.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        cli_ok.chmod(0o700)

        lua_entered = threading.Event()
        cli_entered = threading.Event()
        overlapped = False

        def fake_lua(*_args, **_kwargs):
            nonlocal overlapped
            lua_entered.set()
            if cli_entered.wait(timeout=0.5):
                overlapped = True
            return []

        def fake_cli(*_args, **_kwargs):
            nonlocal overlapped
            cli_entered.set()
            if lua_entered.wait(timeout=0.5):
                overlapped = True
            return None

        with mock.patch.object(MOD, "_check_lua_plugins_isolated", side_effect=fake_lua), \
             mock.patch.object(MOD, "_check_cli_plugin", side_effect=fake_cli):
            failures = MOD.run_plugin_health_checks("rex", init_lua, bin_dir, self.root / "cache")
        self.assertEqual(failures, [])
        self.assertTrue(overlapped, "expected isolated Lua check and CLI smoke checks to run concurrently")

    def test_main_overlaps_plugins_detector_with_evaluate_once(self):
        state_dir = self.root / "overlap-state"
        secret_file = self.root / "secret"
        secret_file.write_text("s" * 32, encoding="utf-8")
        os.chmod(secret_file, 0o600)

        eval_entered = threading.Event()
        plugins_entered = threading.Event()
        overlapped = False

        def fake_eval(*_args, **_kwargs):
            nonlocal overlapped
            eval_entered.set()
            if plugins_entered.wait(timeout=0.5):
                overlapped = True
            return []

        def fake_plugins(*_args, **_kwargs):
            nonlocal overlapped
            plugins_entered.set()
            if eval_entered.wait(timeout=0.5):
                overlapped = True
            return []

        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
             mock.patch.object(MOD.shutil, "which", lambda name: f"/usr/bin/{name}"), \
             mock.patch.object(MOD, "evaluate_once", side_effect=fake_eval), \
             mock.patch.object(MOD, "evaluate_plugins_health", side_effect=fake_plugins):
            rc = MOD.main([
                "--state-dir", str(state_dir),
                "--secret-file", str(secret_file),
                "--source-url", "https://pigeon.example.test/api/sources/x/y",
                "--host", "testhost",
                "--disable-board-starved",
                "--dry-run",
            ])
        self.assertEqual(rc, 0)
        self.assertTrue(overlapped, "expected plugins_health detector to overlap with evaluate_once in main()")

    def test_singleflight_never_deadlocks_on_detached_inflight_set(self):
        # Regression test: when thread A writes an empty branch (""), pops its inflight set,
        # and wakes threads B and C, B must insert into the live inflight map rather than a
        # detached set ref so C never blocks forever.
        missing_dir = str(self.root / "nonexistent-singleflight")
        for _ in range(20):
            git_cache: dict[str, tuple[str | None, str]] = {}
            results = MOD._parallel_map(
                lambda _: MOD._git_info_for_cwd(missing_dir, git_cache, need_branch=True),
                range(8),
                max_workers=8,
            )
            self.assertEqual(results, [(None, "")] * 8)
        self.assertEqual(MOD._GIT_CACHE_INFLIGHT, {})

        # Same invariant for resolve_worktree_repo wt_cache when the first probe fails.
        repo_dir = self.root / "wt-retry-repo"
        (repo_dir / ".git").mkdir(parents=True)
        (repo_dir / ".git" / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
        (repo_dir / ".git" / "config").write_text(
            '[remote "origin"]\n\turl = git@github.com:andrew-bierman/rex-status.git\n',
            encoding="utf-8",
        )
        first_failed = False
        orig_read = MOD._read_origin_slug_from_git_config

        def flaky_read(path):
            nonlocal first_failed
            if not first_failed:
                first_failed = True
                time.sleep(0.01)
                raise RuntimeError("transient read error")
            return orig_read(path)

        wt_cache: dict[str, dict] = {}
        outcomes: list[object] = []

        def run_one(_):
            try:
                return MOD.resolve_worktree_repo(str(repo_dir), {}, wt_cache=wt_cache)
            except RuntimeError as err:
                return err

        with mock.patch.object(MOD, "_read_origin_slug_from_git_config", side_effect=flaky_read):
            outcomes = MOD._parallel_map(run_one, range(6), max_workers=6)

        errors = [o for o in outcomes if isinstance(o, RuntimeError)]
        ok = [o for o in outcomes if isinstance(o, dict)]
        self.assertEqual(len(errors), 1)
        self.assertEqual(len(ok), 5)
        self.assertTrue(all(item["repo_slug"] == "andrew-bierman/rex-status" for item in ok))
        self.assertEqual(MOD._WT_CACHE_INFLIGHT, {})

    def test_fetch_blocks_rpcs_batch_flat_pool_caps_workers_and_deduplicates(self):
        lock = threading.Lock()
        active = 0
        peak = 0
        calls: list[tuple[str, str]] = []

        def fake_rex(_bin, *args):
            nonlocal active, peak
            method = args[4]
            sid = args[3]
            payload = json.loads(args[5])
            bid = payload["block_id"]
            with lock:
                active += 1
                peak = max(peak, active)
                calls.append((sid, f"{bid}:{method.rsplit('.', 1)[-1]}"))
            time.sleep(0.01)
            with lock:
                active -= 1
            if method.endswith(".program_status"):
                return {"records": [{"state": "working", "app": "claude-code"}]}
            return {"foreground": {"name": "claude"}}

        pairs = [("s1", "b1"), ("s1", "b2"), ("s2", "b3"), ("s1", "b1")]
        with mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex):
            res = MOD._fetch_blocks_rpcs_batch("rex", pairs, max_workers=3)

        self.assertEqual(set(res.keys()), {("s1", "b1"), ("s1", "b2"), ("s2", "b3")})
        self.assertEqual(len(calls), 6, "duplicate (sid, bid) pairs should only be fetched once")
        self.assertGreaterEqual(peak, 2, "batch RPC fetch should overlap across blocks")
        self.assertLessEqual(peak, 3, "flat pool must strictly cap concurrent RPCs to max_workers")

    def test_evaluate_once_overlaps_quotas_with_block_listing_and_rpcs(self):
        quota_entered = threading.Event()
        block_entered = threading.Event()
        overlapped = False

        def fake_quotas(now, **_kwargs):
            nonlocal overlapped
            quota_entered.set()
            if block_entered.wait(timeout=0.5):
                overlapped = True
            return {"claude": (100.0, int(now) + 3600)}

        def fake_rex(_bin, *args):
            nonlocal overlapped
            if args[:2] == ("ls", "--json"):
                return {"sessions": [{"session_id": "s1", "label": "main"}]}
            if args[:2] == ("block", "ls"):
                block_entered.set()
                if quota_entered.wait(timeout=0.5):
                    overlapped = True
                return {"blocks": [{"block_id": "b1", "creator_name": "com.superlogical.terminal"}]}
            if args[:2] == ("api", "call"):
                method = args[4]
                if method.endswith(".program_status"):
                    return {"records": [{"state": "idle", "app": "claude-code"}]}
                return {"foreground": {"name": "claude"}}
            return None

        state: dict = {"sessions": {}, "last_heartbeat_at": 1797538000}
        scan_cache: dict = {}
        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "0"}), \
             mock.patch.object(MOD, "collect_quotas_cached", side_effect=fake_quotas), \
             mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex), \
             mock.patch.object(MOD, "capture_tail_in_memory", return_value=""):
            events = MOD.evaluate_once(
                "rex", state, "testhost", 1797538000, heartbeat_interval=99999, scan_cache=scan_cache
            )

        self.assertTrue(overlapped, "expected collect_quotas_cached to overlap with block listing/RPCs")
        self.assertEqual([e["kind"] for e in events], ["rex.session.limit_hit"])
        self.assertIn(("s1", "b1"), scan_cache.get("block_rpcs", {}))

    def test_collect_triage_snapshot_overlaps_worktree_screen_and_tail_in_flat_pool(self):
        state_dir = self.root / "triage-flat"
        barrier = threading.Barrier(3)
        overlapped = False
        wt_calls = 0
        wt_lock = threading.Lock()
        perm_screen = "\n".join([
            "─" * 30,
            " Bash command",
            "  git status",
            "",
            " Do you want to proceed?",
            " ❯ 1. Yes",
            "   2. No",
            " Esc to cancel · Enter to confirm",
        ])

        def fake_rex(_bin, *args):
            if args[:2] == ("ls", "--json"):
                return {"sessions": [{"session_id": "s1", "label": "agent"}]}
            if args[:2] == ("block", "ls"):
                return {
                    "blocks": [
                        {"block_id": "b1", "creator_name": "com.superlogical.terminal"},
                        {"block_id": "b2", "creator_name": "com.superlogical.terminal"},
                    ]
                }
            if args[:2] == ("api", "call"):
                method = args[4]
                bid = json.loads(args[5])["block_id"]
                if method.endswith(".program_status"):
                    if bid == "b1":
                        return {
                            "records": [{
                                "state": "blocked",
                                "kind": "permission",
                                "app": "claude-code",
                                "updated_at": "2026-12-16T17:30:00Z",
                                "owner": {"pid": 42},
                            }]
                        }
                    return {
                        "records": [{
                            "state": "working",
                            "app": "claude-code",
                            "updated_at": "2026-12-16T17:30:00Z",
                            "owner": {"pid": 43},
                        }]
                    }
                return {"foreground": {"name": "claude", "pid": 42, "cwd": "/repo/shared"}}
            return None

        def fake_wt(cwd, git_cache, wt_cache=None):
            nonlocal overlapped, wt_calls
            if cwd is None:
                return {"repo": None, "repo_slug": None, "branch": None, "is_worktree": False}
            with wt_lock:
                wt_calls += 1
            try:
                barrier.wait(timeout=0.5)
                overlapped = True
            except threading.BrokenBarrierError:
                pass
            return {"repo": "shared", "repo_slug": "o/shared", "branch": "main", "is_worktree": False}

        def fake_screen(*_args):
            nonlocal overlapped
            try:
                barrier.wait(timeout=0.5)
                overlapped = True
            except threading.BrokenBarrierError:
                pass
            return perm_screen

        def fake_tail(*_args):
            nonlocal overlapped
            try:
                barrier.wait(timeout=0.5)
                overlapped = True
            except threading.BrokenBarrierError:
                pass
            return "waiting on permission"

        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
             mock.patch.object(MOD, "run_rex_json", side_effect=fake_rex), \
             mock.patch.object(MOD, "resolve_worktree_repo", side_effect=fake_wt), \
             mock.patch.object(MOD, "_read_screen_text", side_effect=fake_screen), \
             mock.patch.object(MOD, "capture_tail_in_memory", side_effect=fake_tail):
            snap = MOD.collect_triage_snapshot("rex", state_dir, 1797538000, update_state=False)

        self.assertIsNotNone(snap)
        self.assertTrue(overlapped, "expected worktree resolution, screen read, and tail capture to overlap")
        self.assertEqual(wt_calls, 1, "identical cwd across panes should only be resolved once")
        by_bid = {p["block_id"]: p for p in snap["panes"]}
        self.assertEqual(by_bid["b1"]["bucket"], "needs_you")
        self.assertTrue(by_bid["b1"]["can_choose"])
        self.assertEqual(by_bid["b2"]["bucket"], "working")

    def test_main_overlaps_board_github_prefetch_with_evaluate_once(self):
        state_dir = self.root / "board-overlap-state"
        secret_file = self.root / "board-secret"
        secret_file.write_text("s" * 32, encoding="utf-8")
        os.chmod(secret_file, 0o600)

        eval_entered = threading.Event()
        gh_entered = threading.Event()
        overlapped = False
        inspect_calls = 0

        def fake_eval(_rex, _state, _host, _now, **kwargs):
            nonlocal overlapped
            eval_entered.set()
            if gh_entered.wait(timeout=0.5):
                overlapped = True
            sc = kwargs.get("scan_cache")
            if isinstance(sc, dict):
                sc["ls_doc"] = {"sessions": []}
                sc["session_entries"] = []
                sc["block_targets"] = []
                sc["block_rpcs"] = {}
            return []

        def fake_gh(cmd, **_kwargs):
            nonlocal overlapped
            gh_entered.set()
            if eval_entered.wait(timeout=0.5):
                overlapped = True
            if cmd[:3] == ["gh", "project", "item-list"]:
                return {"items": []}
            if cmd[:3] == ["gh", "issue", "list"]:
                return [{"number": 1, "labels": []}]
            if cmd[:3] == ["gh", "pr", "list"]:
                return []
            return []

        orig_inspect = MOD.inspect_board_sessions

        def spy_inspect(*args, **kwargs):
            nonlocal inspect_calls
            inspect_calls += 1
            return orig_inspect(*args, **kwargs)

        with mock.patch.dict(os.environ, {"REX_PIGEON_DISABLE_QUOTAS": "1"}), \
             mock.patch.object(MOD.shutil, "which", lambda name: f"/usr/bin/{name}"), \
             mock.patch.object(MOD, "evaluate_once", side_effect=fake_eval), \
             mock.patch.object(MOD, "_run_cmd_json", side_effect=fake_gh), \
             mock.patch.object(MOD, "inspect_board_sessions", side_effect=spy_inspect):
            rc = MOD.main([
                "--state-dir", str(state_dir),
                "--secret-file", str(secret_file),
                "--source-url", "https://pigeon.example.test/api/sources/x/y",
                "--host", "testhost",
                "--board-repo", "o/alpha",
                "--disable-plugins-health",
                "--dry-run",
            ])

        self.assertEqual(rc, 0)
        self.assertTrue(overlapped, "expected board GitHub backlog prefetch to overlap with evaluate_once")
        self.assertEqual(inspect_calls, 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
