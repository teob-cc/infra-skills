#!/usr/bin/env python3
"""psql-set.py <file> <name>: the value that psql gives the variable <name> of a line \\set <name> '<value>'.

As psql reads a quoted argument of a backslash command: '' is a quote, and a backslash starts an escape
(\\n, \\t, \\b, \\r, \\f, octal digits, x and hex digits; before any other character it only goes away).
"""
import re
import sys

ESCAPE = re.compile(r"''|\\([0-7]{1,3}|x[0-9A-Fa-f]{1,2}|.)", re.S)
NAMED = {"n": "\n", "t": "\t", "b": "\b", "r": "\r", "f": "\f"}


def decode(match):
    what = match.group(1)
    if what is None:
        return "'"
    if re.fullmatch(r"[0-7]+", what):
        return chr(int(what, 8) & 255)
    if len(what) > 1:
        return chr(int(what[1:], 16))
    return NAMED.get(what, what)


with open(sys.argv[1], encoding="utf-8") as f:
    line = re.search(r"^\\set %s '(.*)'$" % re.escape(sys.argv[2]), f.read(), re.M)
if not line:
    sys.exit("no such line")
value = line.group(1)
# A quote that is not doubled and not behind a backslash ends the argument: the rest would be lost. A single
# backslash at the end takes the closing quote with it.
if re.search(r"['\\]", re.sub(r"''|\\.", "", value)):
    sys.exit("the value ends before the end of the line")
sys.stdout.buffer.write((ESCAPE.sub(decode, value) + "\n").encode("utf-8"))
