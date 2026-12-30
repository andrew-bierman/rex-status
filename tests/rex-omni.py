#!/usr/bin/env python3
"""Exercise rex-omni over real loopback HTTP with a controlled server."""

import json
import os
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import threading
import time
import unittest

COMMAND = Path(__file__).resolve().parents[1] / "bin/rex-omni"
ID = "conv_exact-123"
PRIVATE = "private-fixture-value"
QUERY = (
    "include_items=false&include_usage=false&include_live_status=false"
    "&include_liveness=true&refresh_state=false"
)
SNAPSHOT = f"/v1/sessions/{ID}?{QUERY}"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.requests.append(self.path)
        if self.server.drop_reused and getattr(self, "served", False):
            # Hang up on a reused connection without answering it.
            self.close_connection = True
            return
        self.served = True
        code, payload, headers = self.server.replies[self.path]
        if code == "slow":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            try:
                for _ in range(20):
                    self.wfile.write(b" ")
                    time.sleep(0.4)
            except OSError:
                pass
            return
        body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        self.send_response(code)
        headers = {"Content-Type": "application/json", **headers}
        self.send_header("Content-Length", str(len(body)))
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass


class StatusTests(unittest.TestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        self.parameters = [
            {"name": entry.split("=")[0], "in": "query", "schema": {"type": "boolean"}}
            for entry in QUERY.split("&")
        ]
        self.snapshot = {
            "id": ID, "harness": "codex-native", "status": "waiting",
            "runner_online": True, "updated_at": 1700000000,
            "title": PRIVATE, "items": [{"message": PRIVATE}],
            "workspace": f"/path/{PRIVATE}", "host_online": True,
            "root_conversation_id": PRIVATE, "usage": {"secret": PRIVATE},
        }
        self.server.requests = []
        self.server.drop_reused = False
        self.server.replies = {
            "/openapi.json": (200, {"paths": {
                "/v1/sessions/{session_id}": {"get": {"parameters": self.parameters}},
            }}, {}),
            SNAPSHOT: (200, self.snapshot, {}),
        }
        thread = threading.Thread(target=self.server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)

    def run_status(self, *args):
        env = dict(os.environ, http_proxy=f"{self.url}/proxy", HTTP_PROXY=f"{self.url}/proxy",
                   ALL_PROXY=f"{self.url}/proxy", no_proxy="", NO_PROXY="")
        result = subprocess.run(
            [COMMAND, "status", *args], env=env, capture_output=True, text=True, timeout=6,
        )
        self.assertNotIn(PRIVATE, result.stdout + result.stderr)
        return result

    def call(self):
        return self.run_status("--server", self.url, ID)

    def assert_error(self, result, code):
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertNotIn("Traceback", result.stderr)

    def test_exact_requests_and_public_fields(self):
        result = self.call()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.server.requests, ["/openapi.json", SNAPSHOT])
        self.assertEqual(result.stderr, "")
        output = json.loads(result.stdout)
        checked = datetime.fromisoformat(output.pop("checked_at"))
        self.assertLess(abs(time.time() - checked.timestamp()), 5)
        self.assertEqual(output, {
            "id": ID, "harness": "codex-native", "status": "waiting",
            "runner_online": True, "updated_at": 1700000000, "source": "omnigent",
        })

    def test_reachability(self):
        for value in (False, None, "absent"):
            with self.subTest(value=value):
                if value == "absent":
                    del self.snapshot["runner_online"]
                else:
                    self.snapshot["runner_online"] = value
                result = self.call()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIs(json.loads(result.stdout)["runner_online"], False if value is False else None)

    def test_wrong_id(self):
        self.snapshot["id"] = PRIVATE
        self.assert_error(self.call(), 3)

    def test_malformed(self):
        for body in (b'{"private-fixture-value"', [], {"id": ID, "status": PRIVATE},
                     dict(self.snapshot, harness={"secret": PRIVATE}),
                     dict(self.snapshot, harness=""),
                     dict(self.snapshot, harness="../bad"),
                     dict(self.snapshot, harness="a" * 65),
                     dict(self.snapshot, runner_online=1),
                     dict(self.snapshot, updated_at=PRIVATE),
                     b"x" * (8 * 1024 * 1024 + 1)):
            with self.subTest(body_type=type(body)):
                self.server.replies[SNAPSHOT] = (200, body, {})
                self.assert_error(self.call(), 3)

    def test_content_type_charset(self):
        self.server.replies[SNAPSHOT] = (
            200, self.snapshot, {"Content-Type": "application/json; charset=utf-8"},
        )
        result = self.call()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["id"], ID)

    def test_non_json_content_type_rejected(self):
        # The body is a valid snapshot, so only the content type can reject it.
        self.server.replies[SNAPSHOT] = (200, self.snapshot, {"Content-Type": "text/html; charset=utf-8"})
        self.assert_error(self.call(), 3)

    def test_keep_alive_remote_disconnected_reconnects(self):
        class KeepAlive(Handler):
            protocol_version = "HTTP/1.1"

        self.server.RequestHandlerClass = KeepAlive
        self.server.drop_reused = True
        result = self.call()
        self.assertEqual(result.returncode, 0, result.stderr)
        # The snapshot is asked for twice: dropped on the reused connection, then retried.
        self.assertEqual(self.server.requests, ["/openapi.json", SNAPSHOT, SNAPSHOT])
        self.assertEqual(json.loads(result.stdout)["id"], ID)

    def test_openapi_gate(self):
        self.parameters[-1]["in"] = "header"
        self.assert_error(self.call(), 3)
        self.assertEqual(self.server.requests, ["/openapi.json"])
        self.server.replies["/openapi.json"] = (404, {"detail": PRIVATE}, {})
        self.assert_error(self.call(), 3)

    def test_openapi_malformed_documents(self):
        bad_docs = (
            None,
            [],
            {},
            {"paths": None},
            {"paths": {}},
            {"paths": {"/v1/sessions/{session_id}": {"get": {"parameters": None}}}},
            {"paths": {"/v1/sessions/{session_id}": {"get": {"parameters": [
                {"name": "include_items", "in": "query", "schema": None},
            ]}}}},
        )
        for doc in bad_docs:
            with self.subTest(doc=doc):
                self.server.replies["/openapi.json"] = (200, doc, {})
                self.assert_error(self.call(), 3)
        self.server.replies["/openapi.json"] = (200, b"{not json", {})
        self.assert_error(self.call(), 3)

    def test_snapshot_updated_at_boundaries(self):
        for value in (0, 2**63 - 1):
            with self.subTest(value=value):
                self.snapshot["updated_at"] = value
                result = self.call()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)["updated_at"], value)
        for value in (-1, 2**63, True, 1700000000.5, PRIVATE):
            with self.subTest(value=value):
                self.snapshot["updated_at"] = value
                self.assert_error(self.call(), 3)

    def test_redirects(self):
        for path in (SNAPSHOT, "/openapi.json"):
            with self.subTest(path=path):
                self.server.replies[path] = (302, {}, {"Location": f"{self.url}/redirect"})
                self.assert_error(self.call(), 3)
                self.assertNotIn("/redirect", self.server.requests)

    def test_total_timeout_with_trickling_response(self):
        self.server.replies[SNAPSHOT] = ("slow", None, {})
        self.assert_error(self.call(), 3)

    def test_missing(self):
        self.server.replies[SNAPSHOT] = (404, {"detail": PRIVATE}, {})
        self.assert_error(self.call(), 1)

    def test_invalid_inputs(self):
        for server in ("http://localhost:8080", "http://127.0.0.2:8080", f"{self.url}/",
                       f"{self.url}@example.com", f"{self.url}?q=x", "http://127.0.0.1:65536"):
            with self.subTest(server=server):
                self.assert_error(self.run_status("--server", server, ID), 2)
        for identifier in ("", "../id", "id%2Fchild", "id?secret", " id"):
            with self.subTest(identifier=identifier):
                self.assert_error(self.run_status("--server", self.url, identifier), 2)
        for bad_timeout in ("0", "-1", "0.05", "30.1", "nan", "inf", "abc"):
            with self.subTest(timeout=bad_timeout):
                self.assert_error(self.run_status("--server", self.url, "--timeout", bad_timeout, ID), 2)
        # Invalid second ID in batch fails before any network call.
        self.assert_error(self.run_status("--server", self.url, ID, "../bad"), 2)
        self.assert_error(self.run_status(ID), 2)
        self.assertEqual(self.server.requests, [])

    def test_non_utf8_body_rejected(self):
        self.server.replies[SNAPSHOT] = (200, b"\xff\xfe\xfd", {})
        self.assert_error(self.call(), 3)

    def test_batch_reuses_single_connection_and_openapi_check(self):
        connections = 0

        class CountingKeepAlive(Handler):
            protocol_version = "HTTP/1.1"

            def setup(self):
                nonlocal connections
                connections += 1
                super().setup()

        self.server.RequestHandlerClass = CountingKeepAlive
        id2 = "conv_exact-456"
        id3 = "conv_exact-789"
        snap2 = dict(self.snapshot, id=id2, status="running", harness="claude-code")
        snap3 = dict(self.snapshot, id=id3, status="idle", harness="agy")
        self.server.replies[f"/v1/sessions/{id2}?{QUERY}"] = (200, snap2, {})
        self.server.replies[f"/v1/sessions/{id3}?{QUERY}"] = (200, snap3, {})

        # Duplicate ID is deduplicated while preserving order.
        result = self.run_status("--server", self.url, "--timeout", "2.5", ID, id2, ID, id3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(connections, 1)
        self.assertEqual(
            self.server.requests,
            [
                "/openapi.json",
                SNAPSHOT,
                f"/v1/sessions/{id2}?{QUERY}",
                f"/v1/sessions/{id3}?{QUERY}",
            ],
        )
        output = json.loads(result.stdout)
        self.assertEqual(output["source"], "omnigent")
        self.assertEqual(output["missing"], [])
        self.assertEqual([s["id"] for s in output["sessions"]], [ID, id2, id3])
        self.assertEqual([s["status"] for s in output["sessions"]], ["waiting", "running", "idle"])

    def test_batch_flag_and_partial_missing_session(self):
        class KeepAlive(Handler):
            protocol_version = "HTTP/1.1"

        self.server.RequestHandlerClass = KeepAlive
        missing_id = "conv_missing-999"
        id2 = "conv_found-2"
        snap2 = dict(self.snapshot, id=id2, status="idle")
        self.server.replies[f"/v1/sessions/{missing_id}?{QUERY}"] = (404, {"detail": PRIVATE}, {})
        self.server.replies[f"/v1/sessions/{id2}?{QUERY}"] = (200, snap2, {})

        # Explicit --batch with one ID (or duplicate ID pair) emits the batch envelope.
        for extra in (("--batch", ID), (ID, ID)):
            with self.subTest(extra=extra):
                self.server.requests.clear()
                single = self.run_status("--server", self.url, *extra)
                self.assertEqual(single.returncode, 0, single.stderr)
                self.assertEqual(self.server.requests, ["/openapi.json", SNAPSHOT])
                single_out = json.loads(single.stdout)
                self.assertEqual([s["id"] for s in single_out["sessions"]], [ID])
                self.assertEqual(single_out["missing"], [])

        # Partial missing exits 1 while returning found sessions and missing IDs without leaking 404 body.
        self.server.requests.clear()
        partial = self.run_status("--server", self.url, ID, missing_id, id2)
        self.assertEqual(partial.returncode, 1, partial.stderr)
        partial_out = json.loads(partial.stdout)
        self.assertEqual([s["id"] for s in partial_out["sessions"]], [ID, id2])
        self.assertEqual(partial_out["missing"], [missing_id])

        # Malformed response on a later session aborts the batch with exit 3 and empty stdout.
        self.server.replies[f"/v1/sessions/{id2}?{QUERY}"] = (200, {"id": PRIVATE, "status": "idle"}, {})
        self.assert_error(self.run_status("--server", self.url, ID, id2), 3)


if __name__ == "__main__":
    unittest.main(verbosity=2)
