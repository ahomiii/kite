#!/usr/bin/env python3
"""Pools the KITE_PERF_RAW lines of iOS perf runs and prints one row per metric:
median [p25–p75] (n) for each build label, side by side. Usage: ios-bench-summary.py summary.txt…"""
import collections
import sys


def quantile(values, q):
    values = sorted(values)
    if not values:
        return float("nan")
    position = q * (len(values) - 1)
    low, high = int(position), min(int(position) + 1, len(values) - 1)
    return values[low] + (values[high] - values[low]) * (position - low)


data = collections.defaultdict(lambda: collections.defaultdict(list))
labels = []
for path in sys.argv[1:]:
    for line in open(path):
        parts = line.split()
        if len(parts) == 4 and parts[0] == "KITE_PERF_RAW":
            _, label, metric, value = parts
            if label not in labels:
                labels.append(label)
            data[metric][label].append(float(value))

width = max([len(m) for m in data] + [10])
print("metric".ljust(width), *[label.rjust(26) for label in labels])
for metric in sorted(data):
    cells = []
    for label in labels:
        values = data[metric].get(label, [])
        if values:
            cells.append(f"{quantile(values, .5):9.1f} [{quantile(values, .25):.0f}–{quantile(values, .75):.0f}] n={len(values)}".rjust(26))
        else:
            cells.append("—".rjust(26))
    print(metric.ljust(width), *cells)
