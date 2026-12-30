#!/usr/bin/env python3
"""Summaries of loads.jsonl (scripts/research/xb/loads.mjs).

  python3 -I report.py DIR [--name loads] [--temp relaunch|cold|session] [--metrics fcp,load] [--csv]

Per site and browser: median [min–max] and n of the page's own timings (ms since navigation
start): ttfb (responseStart), html (responseEnd), fcp, lcp, dcl (DOMContentLoaded end), load
(loadEventEnd); request counts and bytes; and the sum over sites of per-site medians.
"""
import json, sys, os, statistics as st, collections

args = sys.argv[1:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
directory = args[0]
temp = opt('temp', 'relaunch')
path = os.path.join(directory, opt('name', 'loads') + '.jsonl')
rows = [json.loads(l) for l in open(path) if l.strip()]
rows = [r for r in rows if r.get('temp') == temp and r.get('outcome') == 'ok' and r.get('page', {}).get('nav')]
# A bot check or an interstitial instead of the page (Cloudflare "Just a moment…", a consent wall on another host) is
# not a load of the page: left out, and counted. The test: under a third of the site's median request count over all
# browsers without the ad blocker's effect is too crude, so: a challenge resource, a challenge title, or under 8 requests
# where the site's other loads have 40 or more.
def challenged(r):
    p = r['page']; res = p.get('resources') or []
    if len(res) < 20 and any('/cdn-cgi/challenge-platform/' in x[17] or 'captcha-delivery.com' in x[17] for x in res): return True
    if len(res) < 5 and (p.get('dom') or 0) < 60: return True   # an empty shell (Forbes' DataDome page has 2 requests)
    return bool(__import__('re').search(r'just a moment|attention required|access denied|are you a robot|verify you are human', p.get('title') or '', __import__('re').I))
dropped = [r for r in rows if challenged(r)]
rows = [r for r in rows if not challenged(r)]
if opt('rounds'):
    lo, hi = map(int, opt('rounds').split('-')); rows = [r for r in rows if lo <= r['round'] <= hi]

def metrics(r):
    p, n = r['page'], r['page']['nav']
    res = p.get('resources') or []
    ev = {e[0]: e[1] for e in (r.get('events') or [])}
    return {
        'ttfb': n.get('responseStart'), 'html': n.get('responseEnd'), 'fcp': p.get('fcp'), 'lcp': (p.get('lcp') or {}).get('t'),
        'dcl': n.get('dclEnd'), 'load': n.get('loadEnd') or None, 'interactive': n.get('domInteractive'),
        'requests': len(res), 'bytes': sum(x[11] for x in res) + (n.get('transfer') or 0), 'cached': sum(1 for x in res if x[11] == 0 and x[13] > 0),
        'beforeLoad': sum(1 for x in res if n.get('loadEnd') and x[0] <= n['loadEnd']),
        'ui_commit': ev.get('commit'), 'ui_finish': ev.get('finish'), 'ui_visual': ev.get('firstVisualLayout'),
        'blocked': sum(1 for a in (r.get('actions') or []) if isinstance(a, list) and 'blockedLoad' in a[2]) if r['browser'].startswith('kite') else None,
        'visible': 1 if p.get('vis') == 'visible' else 0,
        'hidden': p.get('hidden'), 'adVisible': p.get('adVisible'),
    }

table = collections.defaultdict(lambda: collections.defaultdict(list))
sites, browsers = [], []
for r in rows:
    if r['site'] not in sites: sites.append(r['site'])
    if r['browser'] not in browsers: browsers.append(r['browser'])
    for k, v in metrics(r).items():
        if v is not None: table[(r['site'], r['browser'])][k].append(v)

def cell(values, digits=0):
    if not values: return '—'
    m = st.median(values)
    return f"{m:.{digits}f} [{min(values):.{digits}f}–{max(values):.{digits}f}] n={len(values)}"

want = (opt('metrics') or 'ttfb,html,fcp,lcp,dcl,load,requests,beforeLoad,bytes,cached,blocked,visible').split(',')
host = lambda u: u.split('/')[2].replace('www.', '')
print(f"# {path}: temp={temp}, {len(rows)} loads; locked={sum(1 for r in rows if r.get('locked'))}/{len(rows)}; "
      f"left out as bot checks: {dict(collections.Counter((r['browser'], r['site'].split('/')[2]) for r in dropped))}")
for m in want:
    print(f"\n## {m}")
    print('| site | ' + ' | '.join(browsers) + ' |')
    print('|---|' + '---|' * len(browsers))
    sums = collections.defaultdict(float); complete = collections.defaultdict(int)
    for s in sites:
        cells = []
        for b in browsers:
            v = table[(s, b)].get(m, [])
            cells.append(cell(v, 0 if m != 'visible' else 2))
            if v: sums[b] += st.median(v); complete[b] += 1
        print(f"| {host(s)} | " + ' | '.join(cells) + ' |')
    print('| **sum of medians** | ' + ' | '.join(f"**{sums[b]:.0f}** ({complete[b]}/{len(sites)})" for b in browsers) + ' |')
