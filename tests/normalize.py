#!/usr/bin/env python3
"""Turn `rex events -s SESSION --json` output into the ordered golden list.

Only block events named by the Rex Program Status Protocol docs are read
(program_status_changed, program_status_removed; Rex docs: build/program-status, "In Rex").
Everything else (clients connecting, titles, process changes) is noise for this purpose.

  normalize.py EVENTS.jsonl [--snapshot SNAP.json] [--rc N] [--name NAME]   print the golden text
      [--live-snapshot SNAP.json] can be repeated to include snapshots from during a scenario.
  normalize.py EVENTS.jsonl --grep REGEX                                    exit 0 if a line matches

Columns: id, state, progress, kind, app, msg ('-' means absent, '(root)' is the root record).
"""
import json
import os
import re
import sys

DURATION = re.compile(r"\b(?:\d+h )?(?:\d+m )?\d+(?:\.\d+)?(?:ms|s)\b")


def clean(msg):
    # The checkout path differs per machine; scenarios pass it as $REX_STATUS_ROOT.
    root = os.environ.get("REX_STATUS_ROOT")
    if root:
        msg = msg.replace(root, "<ROOT>")
    return DURATION.sub("<T>", msg)


def row(rid, rec):
    return "\t".join([
        rid or "(root)",
        rec.get("state", "-"),
        str(rec.get("progress", "-")),
        rec.get("kind", "-"),
        rec.get("app", "-"),
        clean(rec.get("msg", "-")),
    ])


def status_events(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            try:
                ev = json.loads(raw)["payload"]["event"]
            except (ValueError, KeyError, TypeError):
                continue
            if ev.get("type") != "block_event":
                continue
            payload = ev["payload"]
            if payload.get("name") in ("program_status_changed", "program_status_removed"):
                yield payload["name"], payload["payload"]


def event_lines(events):
    for name, body in events:
        if name == "program_status_changed":
            yield row(body.get("id", ""), body["record"])
        else:
            ids = ",".join(i or "(root)" for i in body.get("ids", []))
            yield "\t".join(["(removed)", ids, "-", "-", "-", body.get("reason", "-")])


def snapshot_records(path):
    with open(path, encoding="utf-8") as fh:
        return sorted(json.load(fh).get("records", []), key=lambda r: r.get("id", ""))


def verify_slow(events, records, expected_state):
    changed = "program_status_changed"
    updates = [(name, body.get("id") or "") for name, body in events]
    if updates != [(changed, ""), (changed, "shell/last")]:
        observed = "; ".join(event_lines(events))
        raise SystemExit(f"Expected a root seed and one shell/last update, saw {observed}")
    root, completion = (body["record"] for _, body in events)
    if root.get("title") != "Fixture root":
        raise SystemExit(f"Unexpected title on root seed: {root.get('title')!r}")
    if (completion.get("state"), completion.get("app")) != (expected_state, "shell"):
        raise SystemExit(f"Unexpected shell/last completion: {completion}")

    if [record.get("id") or "" for record in records] != ["", "shell/last"]:
        raise SystemExit(f"Expected root and shell/last in final snapshot, saw {records}")
    fields = ("state", "progress", "kind", "app", "msg", "title")
    for original, final in zip((root, completion), records):
        for field in fields:
            if original.get(field) != final.get(field):
                record_id = final.get("id") or "(root)"
                raise SystemExit(f"{record_id} changed field {field}: {original.get(field)!r} -> {final.get(field)!r}")


def main(argv):
    path = argv[0]
    pairs = list(zip(argv[1::2], argv[2::2]))
    opts = dict(pairs)
    events = list(status_events(path))
    if "--grep" in opts:
        rx = re.compile(opts["--grep"], re.M)
        return 0 if rx.search("\n".join(event_lines(events))) else 1
    records = snapshot_records(opts["--snapshot"]) if "--snapshot" in opts else []
    slow_state = opts.get("--slow-state")
    if slow_state:
        verify_slow(events, records, slow_state)
    print(f"# scenario: {opts.get('--name', '?')}")
    print("# columns: id, state, progress, kind, app, msg   ('-' = absent)")
    print("## events (rex events -s SESSION --json, program_status_* only)")
    for line in event_lines(events):
        print(line)
    for option, snapshot in pairs:
        if option == "--live-snapshot":
            label = os.path.splitext(os.path.basename(snapshot))[0]
            print(f"## live snapshot ({label})")
            for record in snapshot_records(snapshot):
                print(row(record.get("id", ""), record))
    if "--snapshot" in opts:
        print("## snapshot (rex block call program_status, after the run)")
        for record in records:
            print(row(record.get("id", ""), record))
    if "--rc" in opts:
        command_kind = "foreground" if slow_state else "wrapped"
        print(f"## exit status of the {command_kind} command")
        print(opts["--rc"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
