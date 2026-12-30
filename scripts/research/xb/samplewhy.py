#!/usr/bin/env python3
"""For the samples of a `sample` report's main thread that are inside a frame matching --in, which frame further
out in the stack caused them: the outermost match of each --by pattern, in the order given.

  python3 -I samplewhy.py FILE --in 'Style::|resolveStyle' --by 'insertRule|replaceSync' --by 'ContentExtension' …
"""
import re, sys, collections
path = sys.argv[1]; args = sys.argv[2:]
inside = re.compile(args[args.index('--in') + 1])
bys = [re.compile(args[i + 1]) for i, a in enumerate(args) if a == '--by']
show = int(args[args.index('--top') + 1]) if '--top' in args else 14
line_re = re.compile(r'^([ +!:|]*)(\d+) (.+?)(?:  \(in ([^)]+)\))?(?:  ?\+ ?\d+.*|  \[0x[0-9a-f,]+\].*|$)')
rows, on, cur = [], False, None
for raw in open(path, errors='replace'):
    if raw.startswith('Call graph:'): on = True; continue
    if raw.startswith('Total number in stack'): break
    if not on: continue
    m = line_re.match(raw.rstrip('\n'))
    if not m: continue
    name = m.group(3).strip()
    if name.startswith('Thread_'): cur = 'main' if 'com.apple.main-thread' in name else None; continue
    if cur: rows.append((len(m.group(1)), int(m.group(2)), name))
out = collections.Counter(); detail = collections.defaultdict(collections.Counter); stack = []
for i, (depth, count, name) in enumerate(rows):
    while stack and stack[-1][0] >= depth: stack.pop()
    stack.append((depth, name))
    children, j, cd = 0, i + 1, None
    while j < len(rows) and rows[j][0] > depth:
        if cd is None: cd = rows[j][0]
        if rows[j][0] == cd: children += rows[j][1]
        j += 1
    own = count - children
    if own <= 0: continue
    names = [n for _, n in stack]
    if not any(inside.search(n) for n in names): continue
    label = 'none of these'
    for b in bys:
        hit = next((n for n in names if b.search(n)), None)
        if hit: label = b.pattern; detail[label][hit[:110]] += own; break
    else:
        detail[label][next(n for n in names if inside.search(n))[:110]] += own
    out[label] += own
print(path.split('/')[-1], '— main-thread ms inside', inside.pattern, '=', sum(out.values()))
for label, v in out.most_common():
    print(f"  {v:5d} ms  caused by: {label}")
    for n, c in detail[label].most_common(3 if show > 10 else 2): print(f"           {c:5d}  {n}")
