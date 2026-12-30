#!/usr/bin/env python3
"""What holds a page's `load` event: the resources that finish last before it, per browser.

  python3 -I tail.py DIR --site cnn [--round N] [--last 12] [--name loads]

For one load per browser (the one whose `load` is the browser's median for that site): the
navigation milestones and the last resources whose responseEnd is before loadEventStart, with
start, end, duration, initiator type, protocol and bytes; then a per-second histogram of request
starts (how the page's requests are spread over time).
"""
import json, sys, os, statistics as st, collections
args = sys.argv[1:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
rows = [json.loads(l) for l in open(os.path.join(args[0], opt('name', 'loads') + '.jsonl')) if l.strip()]
site = opt('site'); temp = opt('temp', 'relaunch')
rows = [r for r in rows if site in r['site'] and r.get('temp') == temp and r.get('outcome') == 'ok' and r['page'].get('nav') and r['page']['nav'].get('loadEnd')]
if opt('round'): rows = [r for r in rows if r['round'] == int(opt('round'))]
by = collections.defaultdict(list)
for r in rows: by[r['browser']].append(r)
last = int(opt('last', 12))
for b, rs in by.items():
    rs.sort(key=lambda r: r['page']['nav']['loadEnd'])
    r = rs[len(rs) // 2]
    p, n = r['page'], r['page']['nav']
    res = sorted(p['resources'], key=lambda x: x[9])
    print(f"\n== {b}  round {r['round']}  (n={len(rs)})  ttfb {n['responseStart']}  html {n['responseEnd']}  fcp {p.get('fcp')}  interactive {n['domInteractive']}  dcl {n['dclEnd']}  loadStart {n['loadStart']}  resources {len(res)}  proto {n.get('protocol')}")
    before = [x for x in res if x[9] <= n['loadStart'] + 1]
    print(f"   {len(before)} resources end before load; {len(res) - len(before)} after. Last {last} before load:")
    for x in before[-last:]:
        url = x[17]
        print(f"     {x[0]:7.0f} → {x[9]:7.0f}  ({x[9]-x[0]:6.0f} ms)  {x[14][:8]:8} {x[10][:6]:6} {x[11]:8d}B  {url[:110]}")
    hist = collections.Counter(int(x[0] // 250) for x in res if x[0] <= n['loadStart'])
    print('   request starts per 250 ms until load: ' + ' '.join(f"{hist.get(i, 0)}" for i in range(int(n['loadStart'] // 250) + 1)))
    hosts = collections.Counter(x[17].split('/')[2] for x in before if x[17].startswith('http'))
    print('   hosts before load: ' + ', '.join(f"{h}×{c}" for h, c in hosts.most_common(14)))
