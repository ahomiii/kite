#!/usr/bin/env python3
"""Most common stacks (WebCore / WebKit frames only, outermost first) of the main-thread samples that contain a frame
matching the pattern.   python3 -I samplestacks.py FILE PATTERN [--top 6] [--depth 14]"""
import re, sys, collections
path, pat = sys.argv[1], re.compile(sys.argv[2]); args = sys.argv[3:]
top = int(args[args.index('--top') + 1]) if '--top' in args else 6
depth_limit = int(args[args.index('--depth') + 1]) if '--depth' in args else 14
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
    if cur: rows.append((len(m.group(1)), int(m.group(2)), name, m.group(4) or ''))
sigs = collections.Counter(); stack = []
short = lambda n: re.sub(r'\(.*', '', n)[:70]
for i, (depth, count, name, lib) in enumerate(rows):
    while stack and stack[-1][0] >= depth: stack.pop()
    stack.append((depth, name, lib))
    children, j, cd = 0, i + 1, None
    while j < len(rows) and rows[j][0] > depth:
        if cd is None: cd = rows[j][0]
        if rows[j][0] == cd: children += rows[j][1]
        j += 1
    own = count - children
    if own <= 0 or not any(pat.search(n) for _, n, _ in stack): continue
    keep = []
    for _, n, l in stack:
        if l in ('WebCore', 'WebKit') and not re.search(r'RunLoop|IPC::|Connection|XPC|NSApplication|WTF::|callOnMainThread|performWork', n):
            s = short(n)
            if not keep or keep[-1] != s: keep.append(s)
        elif n.startswith('???') and (not keep or keep[-1] != '<JS>'): keep.append('<JS>')
        if pat.search(n): break
    sigs[' > '.join(keep[:depth_limit])] += own
print(path.split('/')[-1], 'samples with', pat.pattern, '=', sum(sigs.values()))
for s, c in sigs.most_common(top): print(f"  {c:5d} ms  {s}")
