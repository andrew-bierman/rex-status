#!/usr/bin/env python3
"""Replay a captured terminal output file, split at CR/LF boundaries, with a pause between
segments so bellwether's 200 ms progress throttle sees the same cadence a slow tool would.

usage: replay.py FIXTURE [--pause SECONDS] [--tail-pause SECONDS] [--stride N]

Every Nth segment (default 1) is followed by --pause (default 0.22 s). The fixture is written
byte for byte; only the timing is invented.
"""
import re
import sys
import time

args = sys.argv[1:]
path = args.pop(0)
opts = {"--pause": 0.22, "--tail-pause": 0.4, "--stride": 1}
while args:
    k = args.pop(0)
    opts[k] = float(args.pop(0)) if k != "--stride" else int(args.pop(0))

data = open(path, "rb").read()
segments = re.findall(rb"[^\r\n]*(?:\r\n|\r|\n)|[^\r\n]+$", data)
out = sys.stdout.buffer
for i, seg in enumerate(segments, 1):
    out.write(seg)
    out.flush()
    if i % int(opts["--stride"]) == 0:
        time.sleep(opts["--pause"])
# a prompt left on an unfinished last line needs to sit still for bellwether to see it
time.sleep(opts["--tail-pause"])
