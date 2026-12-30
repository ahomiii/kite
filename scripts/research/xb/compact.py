#!/usr/bin/env python3
"""One Markdown table per metric from loads.jsonl, variants as rows: median (min–max) per site, the sum of the
per-site medians and its change against a reference variant.

  python3 -I compact.py DIR --metrics fcp,load [--ref kite] [--order kite,kite-off,…] [--temp relaunch]
"""
import json, sys, os, statistics as st, collections
args = sys.argv[1:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
rows = [json.loads(l) for l in open(os.path.join(args[0], opt('name', 'loads') + '.jsonl')) if l.strip()]
temp = opt('temp', 'relaunch')
rows = [r for r in rows if r.get('temp') == temp and r.get('outcome') == 'ok' and r['page'].get('nav') and len(r['page'].get('resources') or []) >= 20]
def value(r, m):
    p, n = r['page'], r['page']['nav']
    return {'fcp': p.get('fcp'), 'lcp': (p.get('lcp') or {}).get('t'), 'dcl': n.get('dclEnd'), 'load': n.get('loadEnd') or None, 'ttfb': n.get('responseStart')}[m]
sites = []; variants = []
for r in rows:
    if r['site'] not in sites: sites.append(r['site'])
    if r['browser'] not in variants: variants.append(r['browser'])
if opt('order'): variants = [v for v in opt('order').split(',') if v in variants]
ref = opt('ref', variants[0])
host = lambda u: u.split('/')[2].replace('www.', '').replace('edition.', '')
for m in opt('metrics', 'fcp,load').split(','):
    data = collections.defaultdict(list)
    for r in rows:
        v = value(r, m)
        if v: data[(r['browser'], r['site'])].append(v)
    sums = {v: sum(st.median(data[(v, s)]) for s in sites if data[(v, s)]) for v in variants}
    n = min(len(data[(v, s)]) for v in variants for s in sites)
    print(f"\n**{m}** (ms, median (min–max), n = {n}–{max(len(data[(v, s)]) for v in variants for s in sites)} per cell)\n")
    print('| Variant | ' + ' | '.join(host(s) for s in sites) + ' | Sum | vs ' + ref + ' |')
    print('|---|' + '---|' * (len(sites) + 2))
    for v in variants:
        cells = [f"{st.median(data[(v, s)]):.0f} ({min(data[(v, s)]):.0f}–{max(data[(v, s)]):.0f})" if data[(v, s)] else '—' for s in sites]
        change = '' if v == ref else f"{100 * (sums[v] - sums[ref]) / sums[ref]:+.0f} %"
        print(f"| {v} | " + ' | '.join(cells) + f" | **{sums[v]:.0f}** | {change} |")
