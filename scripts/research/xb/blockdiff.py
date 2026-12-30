#!/usr/bin/env python3
"""Do two Kite variants of a loads.jsonl run block the same requests? (scripts/research/xb/loads.mjs)

  python3 -I blockdiff.py DIR A B [--name loads]

Per site: the requests (host + path) each variant blocked (rule-list actions with blockedLoad, or a
stand-in redirect: the original request is then not in Resource Timing) and the ones it loaded
(Resource Timing), over all loads. A request one variant blocked is a *decision difference* only if
the other variant loaded the same request; otherwise the page simply did not ask for it in that
variant's loads (ads rotate). Prints both kinds.
"""
import json, os, sys, collections
from urllib.parse import urlsplit

args = sys.argv[1:]
directory, A, B = args[0], args[1], args[2]
name = args[args.index('--name') + 1] if '--name' in args else 'loads'
rows = [json.loads(l) for l in open(os.path.join(directory, name + '.jsonl')) if l.strip()]
def key(url):
    try:
        p = urlsplit(url); return (p.hostname or '') + p.path
    except Exception: return url
blocked = collections.defaultdict(lambda: collections.defaultdict(set))
loaded = collections.defaultdict(lambda: collections.defaultdict(set))
standins = collections.defaultdict(lambda: collections.defaultdict(int))
for r in rows:
    if r.get('outcome') != 'ok' or r['browser'] not in (A, B): continue
    site = urlsplit(r['site']).hostname
    for a in r.get('actions') or []:
        if isinstance(a, list) and len(a) >= 4:
            if 'blockedLoad' in a[2]: blocked[site][r['browser']].add(key(a[3]))
            elif 'redirected' in a[2] and a[3].startswith('blockerkit-resource:'): standins[site][r['browser']] += 1
    for res in (r.get('page') or {}).get('resources') or []:
        loaded[site][r['browser']].add(key(res[17]))
total_decisions = 0
for site in sorted(blocked):
    a, b = blocked[site][A], blocked[site][B]
    only_a, only_b = a - b, b - a
    decided_a = sorted(u for u in only_a if u in loaded[site][B])   # A blocked, B loaded it
    decided_b = sorted(u for u in only_b if u in loaded[site][A])
    total_decisions += len(decided_a) + len(decided_b)
    print(f"## {site}: blocked {A} {len(a)}, {B} {len(b)}, both {len(a & b)}; "
          f"only {A} {len(only_a)} (of which {B} loaded {len(decided_a)}), only {B} {len(only_b)} (of which {A} loaded {len(decided_b)}); "
          f"stand-in reports {A} {standins[site][A]}, {B} {standins[site][B]}")
    for u in decided_a: print(f"   {A} blocks, {B} loads: {u}")
    for u in decided_b: print(f"   {B} blocks, {A} loads: {u}")
print(f"decision differences: {total_decisions}")
