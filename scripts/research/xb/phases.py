#!/usr/bin/env python3
"""Per-phase view of loads.jsonl: where the time before first paint goes, per site and browser (medians).

  python3 -I phases.py DIR [--temp relaunch] [--name loads]

Main document: wait before the request (navigationStart → fetchStart: process, policy, content rule lists),
DNS, connect + TLS, request → first byte, body download; then first byte → FCP, FCP → DOMContentLoaded,
DOMContentLoaded → load. Subresources (those that expose timing: same-origin or Timing-Allow-Origin):
how many needed a new connection, their DNS / connect / TLS medians, protocols, and how many requests
had started by 250 / 500 / 1000 ms.
"""
import json, sys, os, statistics as st, collections, re
args = sys.argv[1:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
rows = [json.loads(l) for l in open(os.path.join(args[0], opt('name', 'loads') + '.jsonl')) if l.strip()]
temp = opt('temp', 'relaunch')
def challenged(r):
    p = r['page']; res = p.get('resources') or []
    if len(res) < 20 and any('/cdn-cgi/challenge-platform/' in x[17] or 'captcha-delivery.com' in x[17] for x in res): return True
    return len(res) < 5 and (p.get('dom') or 0) < 60
rows = [r for r in rows if r.get('temp') == temp and r.get('outcome') == 'ok' and r['page'].get('nav') and not challenged(r)]
med = lambda v: st.median(v) if v else None
f = lambda v: '—' if v is None else f"{v:.0f}"
agg = collections.defaultdict(lambda: collections.defaultdict(list)); sites = []; browsers = []
for r in rows:
    p, n = r['page'], r['page']['nav']; k = (r['site'], r['browser'])
    if r['site'] not in sites: sites.append(r['site'])
    if r['browser'] not in browsers: browsers.append(r['browser'])
    a = agg[k]
    a['wait'].append(n['fetchStart']); a['dns'].append(n['dnsEnd'] - n['dnsStart']); a['connect'].append(n['connectEnd'] - n['connectStart'])
    a['tls'].append(n['connectEnd'] - n['tlsStart'] if n['tlsStart'] else 0)
    a['ttfb_net'].append(n['responseStart'] - n['requestStart']); a['body'].append(n['responseEnd'] - n['responseStart'])
    if p.get('fcp'): a['byte→fcp'].append(p['fcp'] - n['responseStart'])
    if p.get('fcp') and n.get('dclEnd'): a['fcp→dcl'].append(n['dclEnd'] - p['fcp'])
    if n.get('loadEnd') and n.get('dclEnd'): a['dcl→load'].append(n['loadEnd'] - n['dclEnd'])
    a['proto'].append(n.get('protocol') or '?')
    res = p['resources']
    timed = [x for x in res if x[7] and x[8]]   # requestStart and responseStart exposed
    new = [x for x in timed if x[6] - x[4] > 0.5]
    a['res'].append(len(res)); a['timed'].append(len(timed)); a['newconn'].append(len(new))
    if new:
        a['r_dns'].append(st.median([x[3] - x[2] for x in new])); a['r_conn'].append(st.median([x[6] - x[4] for x in new]))
    a['h3'].append(sum(1 for x in res if x[10] == 'h3')); a['h2'].append(sum(1 for x in res if x[10] == 'h2')); a['h1'].append(sum(1 for x in res if x[10].startswith('http/1')))
    for t in (250, 500, 1000): a[f's{t}'].append(sum(1 for x in res if x[0] <= t))
    if timed: a['r_wait'].append(st.median([x[7] - x[0] for x in timed])); a['r_ttfb'].append(st.median([x[8] - x[7] for x in timed]))
host = lambda u: u.split('/')[2].replace('www.', '')
cols = [('wait', 'wait before request'), ('dns', 'DNS'), ('connect', 'connect+TLS'), ('ttfb_net', 'request→first byte'), ('body', 'HTML body'), ('byte→fcp', 'first byte→FCP'), ('fcp→dcl', 'FCP→DCL'), ('dcl→load', 'DCL→load'),
        ('s250', 'requests started ≤250 ms'), ('s500', '≤500 ms'), ('s1000', '≤1 s'), ('newconn', 'timed subresources on a new connection'), ('r_conn', 'their connect+TLS'), ('r_wait', 'subresource queue (start→request)'), ('r_ttfb', 'subresource request→first byte'), ('h3', 'h3'), ('h2', 'h2')]
for s in sites:
    print(f"\n### {host(s)} ({temp}, medians; n = " + ', '.join(f"{b} {len(agg[(s, b)]['wait'])}" for b in browsers) + ')')
    print('| phase | ' + ' | '.join(browsers) + ' |'); print('|---|' + '---|' * len(browsers))
    for key, label in cols: print(f"| {label} | " + ' | '.join(f(med(agg[(s, b)][key])) for b in browsers) + ' |')
    print('| main document protocol | ' + ' | '.join('/'.join(sorted(set(agg[(s, b)]['proto']))) for b in browsers) + ' |')
