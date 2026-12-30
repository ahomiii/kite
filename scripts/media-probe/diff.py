#!/usr/bin/env python3
"""Diffs two media probe reports. Usage: diff.py safari.json kite.json
Exit status 1 when a key differs that matters for streaming (not identity noise)."""
import json
import sys

# Keys that legitimately differ between two browsers on the same Mac.
NOISE = {"probe.who", "who", "ua.hardwareConcurrency"}
# Known, documented differences (docs/streaming.md): shown, but not failures.
KNOWN = {"global.ApplePaySession": "Apple Pay needs Apple's merchant setup; not a streaming signal"}

a, b = (json.load(open(p)) for p in sys.argv[1:3])
na, nb = sys.argv[1].rsplit("/", 1)[-1][:-5], sys.argv[2].rsplit("/", 1)[-1][:-5]
same = diff = 0
for key in sorted(set(a) | set(b)):
    if key in NOISE:
        continue
    va, vb = a.get(key, "<missing>"), b.get(key, "<missing>")
    if va == vb:
        same += 1
        continue
    if key in KNOWN:
        print(f"known {key}: {na}={va} {nb}={vb} ({KNOWN[key]})")
        continue
    diff += 1
    print(f"DIFF {key}\n   {na}: {va}\n   {nb}: {vb}")
print(f"\n{same} same, {diff} different ({na} vs {nb})")
sys.exit(1 if diff else 0)
