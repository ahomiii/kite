#!/usr/bin/env python3
"""Paired A/B of two variants in loads.jsonl (scripts/research/xb/loads.mjs).

  python3 -I ab.py DIR A B [--metrics fcp,dcl,load,ui_finish] [--temp relaunch] [--name loads]

Loads of A and B in the same round and site form a pair (loads.mjs interleaves them within
seconds). Per site and metric: median [min–max] of each, n pairs, the median of B/A and how
many pairs B was lower; then the same over all sites (pairs pooled) and the sum of per-site
medians. Challenge pages are left out as in report.py.
"""
import os, statistics as st, sys, collections

args = sys.argv[1:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
directory, A, B = args[0], args[1], args[2]
# report.py's row filter (challenge pages) and metrics: its code up to the tables, with this run's options.
source = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'report.py')).read()
source = source[:source.index('table = collections.defaultdict')]
report = type(sys)('report')
sys.argv = [sys.argv[0], directory] + args[3:]
exec(compile(source, 'report.py', 'exec'), report.__dict__)
metrics = opt('metrics', 'fcp,dcl,load,ui_finish,hidden,adVisible,blocked').split(',')
by = collections.defaultdict(dict)
for r in report.rows:
    if r['browser'] in (A, B): by[(r['round'], r['site'])][r['browser']] = report.metrics(r)
pairs = [(k, v[A], v[B]) for k, v in by.items() if A in v and B in v]
sites = sorted({k[1] for k, _, _ in pairs})
def fmt(values): return f"{st.median(values):.0f} [{min(values):.0f}–{max(values):.0f}]" if values else '—'
print(f"{A} vs {B}: {len(pairs)} pairs, {len(report.dropped)} challenge loads left out")
for metric in metrics:
    print(f"\n## {metric}\n| site | {A} | {B} | pairs | median {B}/{A} | {B} lower |\n|---|---|---|---|---|---|")
    pooled, sums = [], [0.0, 0.0]
    for site in sites:
        ps = [(a[metric], b[metric]) for (k, a, b) in pairs if k[1] == site and a.get(metric) is not None and b.get(metric) is not None]
        if not ps: continue
        ratios = [b / a for a, b in ps if a]
        pooled += ratios
        sums[0] += st.median([a for a, _ in ps]); sums[1] += st.median([b for _, b in ps])
        print(f"| {site} | {fmt([a for a, _ in ps])} | {fmt([b for _, b in ps])} | {len(ps)} | "
              f"{st.median(ratios):.3f} | {sum(1 for a, b in ps if b < a)}/{len(ps)} |" if ratios else f"| {site} | … |")
    if pooled:
        print(f"| **all** | sum {sums[0]:.0f} | sum {sums[1]:.0f} | {len(pooled)} | **{st.median(pooled):.3f}** | |")
