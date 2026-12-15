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


def event_lines(path):
    out = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            try:
                ev = json.loads(raw)["payload"]["event"]
            except (ValueError, KeyError, TypeError):
                continue
            if ev.get("type") != "block_event":
                continue
            p = ev["payload"]
            if p.get("name") == "program_status_changed":
                body = p["payload"]
                out.append(row(body.get("id", ""), body["record"]))
            elif p.get("name") == "program_status_removed":
                ids = ",".join(i or "(root)" for i in p["payload"].get("ids", []))
                out.append("\t".join(["(removed)", ids, "-", "-", "-", p["payload"].get("reason", "-")]))
    return out


def snapshot_lines(path):
    data = json.load(open(path))
    recs = sorted(data.get("records", []), key=lambda r: r.get("id", ""))
    return [row(r.get("id", ""), r) for r in recs]


def main(argv):
    path = argv[0]
    pairs = list(zip(argv[1::2], argv[2::2]))
    opts = dict(pairs)
    if "--grep" in opts:
        rx = re.compile(opts["--grep"], re.M)
        return 0 if rx.search("\n".join(event_lines(path))) else 1
    print(f"# scenario: {opts.get('--name', '?')}")
    print("# columns: id, state, progress, kind, app, msg   ('-' = absent)")
    print("## events (rex events -s SESSION --json, program_status_* only)")
    for line in event_lines(path):
        print(line)
    for option, snapshot in pairs:
        if option == "--live-snapshot":
            label = os.path.splitext(os.path.basename(snapshot))[0]
            print(f"## live snapshot ({label})")
            for line in snapshot_lines(snapshot):
                print(line)
    if "--snapshot" in opts:
        print("## snapshot (rex block call program_status, after the run)")
        for line in snapshot_lines(opts["--snapshot"]):
            print(line)
    if "--rc" in opts:
        print("## exit status of the wrapped command")
        print(opts["--rc"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
