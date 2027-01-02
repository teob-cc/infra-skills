#!/usr/bin/env python3
"""has-secret.py <file>: exits 0 when the file holds a made-up secret of run.sh, 1 when it does not.

Found as it is, and in base64 at any of the three alignments, inside a longer encoded text, cut off at either
end, broken over lines, in the URL alphabet, and encoded twice (a registry login in a Kubernetes Secret).
"""
import base64
import re
import sys

# The marker that every made-up secret starts with, that of one in hex, a GitHub JWT, a PEM key.
MARKS = (b"LEAK", b"1eaf1eaf1eaf", b"eyJhbGci", b"PRIVATE KEY")
RUN = re.compile(rb"[A-Za-z0-9+/_-]{6,}")


def found(data, depth=3):
    if any(mark in data for mark in MARKS):
        return True
    if depth == 0:
        return False
    # The second text has the lines of a wrapped encoding joined, also when they are indented.
    for text in {data, re.sub(rb"\s*\n\s*", b"", data)}:
        for run in RUN.findall(text):
            run = run.replace(b"-", b"+").replace(b"_", b"/")
            for start in range(4):
                part = run[start:]
                part += b"A" * (-len(part) % 4)
                if found(base64.b64decode(part), depth - 1):
                    return True
    return False


with open(sys.argv[1], "rb") as f:
    sys.exit(0 if found(f.read()) else 1)
