#!/usr/bin/env python3
"""Markdown table from kite.py / brave.mjs JSONL runs.

  python3 -I scripts/blocker-compare/report.py label=file.jsonl ...

Per site and run: test-page score (where the page has one), ad/tracker requests that
loaded (from Resource Timing; Chromium also lists blocked requests there, so this
column is only comparable between Kite runs), visible ad slots, cookie banner shown,
and the load event time.
"""
import json, sys
from urllib.parse import urlparse

runs = []
for arg in sys.argv[1:]:
    label, path = arg.split('=', 1)
    rows = {}
    for line in open(path):
        line = line.strip()
        if not line.startswith('{'): continue
        try: r = json.loads(line)
        except Exception: continue
        rows[r.get('requested')] = r
    runs.append((label, rows))

sites = []
for _, rows in runs:
    for u in rows:
        if u not in sites: sites.append(u)

def short(u):
    p = urlparse(u); return (p.netloc.replace('www.', '') + (p.path if len(p.path) > 1 else ''))[:34]

def cell(r):
    if not r: return '—'
    if 'raw' in r: return 'error'
    parts = []
    if r.get('score'):
        s = r['score']
        s = s.replace(' points out of 100', '/100').split(' (')[0].replace('Total: 130 ', '').replace(' blocked', ' blk').split(' blk')[0]
        parts.append(f"**{s}**")
    parts.append(f"{r.get('adResources', '?')} req")
    parts.append(f"{r.get('visibleAds', '?')} ads")
    if r.get('cookieBanner'): parts.append('🍪')
    if r.get('load') is not None: parts.append(f"{r['load']} ms")
    return ' · '.join(parts)

print('| Site | ' + ' | '.join(l for l, _ in runs) + ' |')
print('|---|' + '---|' * len(runs))
for u in sites:
    print(f'| {short(u)} | ' + ' | '.join(cell(rows.get(u)) for _, rows in runs) + ' |')
