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
                    "last_heartbeat_at": 9999999999,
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
