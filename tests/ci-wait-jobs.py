#!/usr/bin/env python3
"""Unit tests for bin/ci-wait-jobs. Nothing here starts gh or bellwether."""

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
BIN = REPO / "bin" / "ci-wait-jobs"


def load_module():
    prev_dont_write = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        loader = importlib.machinery.SourceFileLoader("ci_wait_jobs", str(BIN))
        spec = importlib.util.spec_from_loader("ci_wait_jobs", loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        return mod
    finally:
        sys.dont_write_bytecode = prev_dont_write


MOD = load_module()


def job(status="in_progress", conclusion=None, name="Build"):
    return {"name": name, "status": status, "conclusion": conclusion}


def snapshot(*jobs):
    return MOD.job_snapshot(json.dumps({"jobs": list(jobs)}))


class PollIntervalTest(unittest.TestCase):
    def test_schedule_boundaries(self):
        for elapsed, expected in (
            (0, 3.0), (59.9, 3.0), (60, 10.0), (299.9, 10.0), (300, 20.0), (86400, 20.0),
        ):
            with self.subTest(elapsed=elapsed):
                self.assertEqual(MOD.poll_interval(elapsed, None), expected)

    def test_override_replaces_every_step(self):
        for elapsed in (0, 60, 300, 86400):
            with self.subTest(elapsed=elapsed):
                self.assertEqual(MOD.poll_interval(elapsed, 2.5), 2.5)

    def test_override_accepts_numbers_in_range(self):
        for text, expected in (("1", 1.0), ("2.5", 2.5), ("300", 300.0)):
            with self.subTest(text=text):
                self.assertEqual(MOD.poll_override(text), expected)

    def test_override_ignores_anything_else(self):
        for text in (None, "", "abc", "0", "0.9", "-1", "300.1", "301", "nan", "inf", "-inf"):
            with self.subTest(text=text):
                self.assertIsNone(MOD.poll_override(text))


class PollLoopTest(unittest.TestCase):
    """Drive main() on a fake clock and record when it queries."""

    def poll_times(self, stop_at, env):
        clock = [1000.0]
        polls = []

        def sleep(seconds):
            clock[0] += seconds

        def run_command(args, _timeout, **_options):
            self.assertEqual(args[:4], ["gh", "run", "view", "4242"])
            polls.append(round(clock[0] - 1000.0, 3))
            if polls[-1] >= stop_at:
                MOD.stop_requested = True
            return subprocess.CompletedProcess(args, 1)

        fake_time = types.SimpleNamespace(monotonic=lambda: clock[0], sleep=sleep)
        argv = ["ci-wait-jobs", "ci/x", "message", "4242", "owner/repo", "bellwether"]
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(MOD, "stop_requested", False), \
                mock.patch.object(MOD, "time", fake_time), \
                mock.patch.object(MOD, "run_command", run_command), \
                mock.patch.object(MOD.signal, "signal"), \
                mock.patch.object(sys, "argv", argv):
            self.assertEqual(MOD.main(), 0)
        return polls

    def test_backs_off_on_a_long_run(self):
        expected = [*range(0, 60, 3), *range(60, 300, 10), 300, 320, 340]
        # An unusable override must leave the schedule in place.
        self.assertEqual(self.poll_times(340, {MOD.POLL_OVERRIDE_ENV: "0"}), expected)

    def test_override_fixes_the_interval(self):
        self.assertEqual(
            self.poll_times(400, {MOD.POLL_OVERRIDE_ENV: "100"}), [0, 100, 200, 300, 400]
        )


class JobSnapshotTest(unittest.TestCase):
    def test_valid_document(self):
        jobs = [
            {"databaseId": 7, "name": "Lint", "status": "queued"},
            {"databaseId": 2**63 - 1, "name": "Test", "status": "completed"},
        ]
        self.assertEqual(snapshot(*jobs), {7: jobs[0], 2**63 - 1: jobs[1]})
        self.assertEqual(MOD.job_snapshot(json.dumps({"jobs": jobs}).encode()), snapshot(*jobs))

    def test_rejects_malformed_documents(self):
        for output in ("", "{", b"\xff", "[]", "null", "{}", '{"jobs":null}', '{"jobs":{}}',
                       '{"jobs":[]}', '{"jobs":[1]}', '{"jobs":[null]}'):
            with self.subTest(output=output):
                self.assertEqual(MOD.job_snapshot(output), {})

    def test_rejects_bad_ids(self):
        for job_id in (True, 1.0, "1", None, 0, -1, 2**63):
            with self.subTest(job_id=job_id):
                self.assertEqual(snapshot({"databaseId": job_id, "status": "queued"}), {})
        self.assertEqual(snapshot({"status": "queued"}), {})

    def test_rejects_bad_status(self):
        for status in ("", "  ", None, 1, ["queued"]):
            with self.subTest(status=status):
                self.assertEqual(snapshot({"databaseId": 1, "status": status}), {})
        self.assertEqual(snapshot({"databaseId": 1}), {})

    def test_one_bad_job_rejects_the_whole_snapshot(self):
        good = {"databaseId": 1, "status": "queued"}
        self.assertEqual(snapshot(good, {"databaseId": 1, "status": "completed"}), {})
        self.assertEqual(snapshot(good, {"databaseId": 0, "status": "queued"}), {})


class JobReportTest(unittest.TestCase):
    def test_states(self):
        for status, conclusion, state, detail in (
            ("in_progress", None, "working", "in_progress"),
            ("completed", "success", "done", "success"),
            ("completed", "neutral", "done", "neutral"),
            ("completed", "skipped", "done", "skipped"),
            ("completed", "failure", "error", "failure"),
            ("completed", "timed_out", "error", "timed_out"),
            ("completed", "startup_failure", "error", "startup_failure"),
            ("completed", "cancelled", "idle", "cancelled"),
            ("completed", "action_required", "idle", "action_required"),
            ("completed", None, "idle", "completed"),
            ("completed", ["success"], "idle", "completed"),
            ("queued", None, "idle", "queued"),
        ):
            with self.subTest(status=status, conclusion=conclusion):
                self.assertEqual(
                    MOD.job_report(1, job(status, conclusion)), (state, f"Build: {detail}")
                )

    def test_missing_name_uses_the_id(self):
        for name in (None, "", "  ", "\x00", 5):
            with self.subTest(name=name):
                self.assertEqual(
                    MOD.job_report(42, job(name=name)), ("working", "Job 42: in_progress")
                )
        self.assertEqual(
            MOD.job_report(42, {"status": "queued"}), ("idle", "Job 42: queued")
        )

    def test_control_characters_become_spaces(self):
        self.assertEqual(
            MOD.job_report(1, job("completed", "a\x1bb", name="x\x07y\x85z\ud800w")),
            ("idle", "x y z w: a b"),
        )


class MessageTest(unittest.TestCase):
    def test_truncate_keeps_characters_whole(self):
        text = "a\u754c\U0001f600"  # 1, 3 and 4 bytes
        for limit, expected in (
            (0, ""), (1, "a"), (2, "a"), (3, "a"), (4, "a\u754c"),
            (7, "a\u754c"), (8, text), (100, text),
        ):
            with self.subTest(limit=limit):
                self.assertEqual(MOD.truncate(text, limit), expected)

    def test_suffix_survives_the_byte_limit(self):
        suffix = " (1/2 jobs completed)"
        for text in ("x" * 5000, "\u754c" * 900, "\U0001f600" * 900):
            with self.subTest(char=text[0]):
                message = MOD.message_with_suffix(text, suffix)
                size = len(message.encode("utf-8"))
                self.assertTrue(message.endswith(suffix))
                self.assertLessEqual(size, MOD.MESSAGE_BYTES)
                # Only a partial character may be lost, so at most 3 bytes go unused.
                self.assertGreaterEqual(size, MOD.MESSAGE_BYTES - 3)
        self.assertEqual(MOD.message_with_suffix("short", suffix), "short" + suffix)


class JobReporterTest(unittest.TestCase):
    def setUp(self):
        self.reporter = MOD.JobReporter("ci/x", "CI", "bellwether", [])
        self.reporter.emit = self.record
        self.calls = []
        # (state, record id) -> return code, or None for an interrupted emitter.
        self.results = {}

    def record(self, state, record_id, *fields, **_options):
        self.calls.append((state, record_id, *fields))
        returncode = self.results.get((state, record_id), 0)
        return None if returncode is None else subprocess.CompletedProcess([], returncode)

    def update(self, jobs):
        """Run one update and return only the records it sent."""
        self.calls = []
        self.reporter.update(jobs)
        return self.calls

    def test_progress_is_floored_and_unchanged_jobs_are_silent(self):
        jobs = {
            1: job("completed", "success"),
            2: job("completed", "failure"),
            3: job("in_progress"),
        }
        self.assertEqual(self.update(jobs), [
            ("working", "ci/x", "--msg=CI (2/3 jobs completed)", "--progress", "66"),
            ("done", "ci/x/1", "--msg=Build: success"),
            ("error", "ci/x/2", "--msg=Build: failure"),
            ("working", "ci/x/3", "--msg=Build: in_progress"),
        ])
        self.assertEqual(self.update(dict(reversed(jobs.items()))), [])

        jobs[3] = job("completed", "success")
        self.assertEqual(self.update(jobs), [
            ("working", "ci/x", "--msg=CI (3/3 jobs completed)", "--progress", "100"),
            ("done", "ci/x/3", "--msg=Build: success"),
        ])

    def test_only_the_lowest_ids_are_visible(self):
        calls = self.update({n: job("queued") for n in range(60, 0, -1)})
        self.assertEqual(calls[0], (
            "working", "ci/x",
            "--msg=CI (0/60 jobs completed; showing up to 48 of 60 jobs)", "--progress", "0",
        ))
        self.assertEqual([call[1] for call in calls[1:]], [f"ci/x/{n}" for n in range(1, 49)])

    def test_job_leaving_the_visible_set_is_cleared(self):
        jobs = {n: job("queued") for n in range(10, 58)}
        self.update(jobs)
        jobs[5] = job("queued")

        # Until the clear is delivered, the new job must not push Rex past 48 records.
        self.results[("clear", "ci/x/57")] = 1
        self.assertEqual([call[:2] for call in self.update(jobs)], [
            ("working", "ci/x"), ("clear", "ci/x/57"),
        ])
        self.results.clear()
        self.assertEqual([call[:2] for call in self.update(jobs)], [
            ("clear", "ci/x/57"), ("idle", "ci/x/5"),
        ])
        self.assertEqual(self.update(jobs), [])

    def test_failed_emits_are_retried(self):
        jobs = {1: job(), 2: job()}
        self.results = {("working", "ci/x"): 1, ("working", "ci/x/2"): 1}
        first = self.update(jobs)
        self.assertEqual(len(first), 3)
        self.results.clear()
        self.assertEqual(self.update(jobs), [first[0], first[2]])
        self.assertEqual(self.update(jobs), [])

    def test_undelivered_child_is_not_cleared(self):
        self.results[("working", "ci/x/1")] = 1
        self.update({1: job()})
        self.calls = []
        self.reporter.clear_children()
        self.assertEqual(self.calls, [])

    def test_interrupted_child_is_still_cleared(self):
        self.results[("working", "ci/x/1")] = None
        self.update({1: job()})
        self.assertEqual(self.reporter.children, {1: None})
        self.calls = []
        self.reporter.clear_children()
        self.assertEqual(self.calls, [("clear", "ci/x/1")])


if __name__ == "__main__":
    unittest.main()
