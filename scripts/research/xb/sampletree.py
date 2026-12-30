#!/usr/bin/env python3
"""Reads a `sample` report: time on a thread (default: main) attributed to named buckets.

  python3 -I sampletree.py FILE [--thread main] [--top 40] [--focus PATTERN]

A sample counts for the first bucket (in the order below) that any frame of its stack matches,
searched from the innermost frame outward for "leaf" buckets (idle) and outermost-first for
the others. Also prints the heaviest functions by self time.
"""
import re, sys, collections
path = sys.argv[1]
args = sys.argv[2:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
want = opt('thread', 'main')
BUCKETS = [
    ('content rule lists (match)', r'ContentExtensions::|ContentExtensionsBackend|DFABytecodeInterpreter|processContentRuleListsForLoad|contentExtensions'),
    ('user scripts / injected', r'injectUserScript|UserContentController|evaluateScriptInExtensionTab|UserScript|WebUserContentController|ScriptMessage'),
    ('style resolve / restyle', r'Style::|resolveStyle|StyleResolver|Document::updateStyle|styleInvalidat|RuleSet|ElementRuleCollector|SelectorChecker|CSSParser|StyleSheetContents|StyleScope|MutableCSSSelector'),
    ('layout', r'LocalFrameView::layout|LayoutContext|RenderBlock|RenderFlex|RenderGrid|InlineFormatting|LayoutIntegration|performLayout|RenderElement::|RenderBox'),
    ('paint / compositing / display list', r'paintContents|GraphicsLayer|RenderLayerCompositor|RenderLayerBacking|flushCompositingState|DisplayList|RemoteLayerTree|paintLayer|TileController|RenderLayer::'),
    ('JS: parse / compile', r'JSC::Parser|JSC::parse|BytecodeGenerator|generateUnlinked|CodeCache|JSC::Lexer|UnlinkedCodeBlock|ScriptExecutable::prepareForExecution|JSC::CompilationResult|JIT::compile|DFG::|FTL::|B3::|LLInt::setup|JSC::LLInt::.*entry|BaselineJIT'),
    ('JS: garbage collection', r'JSC::Heap::|MarkedSpace|SlotVisitor|JSC::Collector|Heap::collect'),
    ('JS: run', r'JSC::|llint_|vmEntryToJavaScript|jsc_|operation[A-Z]|JavaScriptCore'),
    ('HTML parse / DOM build', r'HTMLDocumentParser|HTMLTreeBuilder|HTMLTokenizer|HTMLConstructionSite|HTMLPreloadScanner|DocumentParser|XMLDocumentParser'),
    ('resource loading (WebCore loader)', r'CachedResource|SubresourceLoader|ResourceLoader|DocumentLoader|FrameLoader|WebLoaderStrategy|NetworkResourceLoader|MemoryCache|ThreadableLoader|FetchLoader|XMLHttpRequest'),
    ('image decode', r'ImageDecoder|BitmapImage|ImageSource|CGImage|ImageIO'),
    ('font / text', r'Font|ComplexTextController|CoreText|CTLine|WidthIterator|TextRun'),
    ('IPC', r'IPC::|Connection::|MessageReceiver|xpc_|mach_msg_overwrite.*send'),
    ('DOM / other WebCore', r'WebCore::'),
    ('WebKit other', r'WebKit::'),
]
IDLE = re.compile(r'mach_msg2_trap|mach_msg_trap|__workq_kernreturn|__psynch_cvwait|kevent|__semwait_signal|start_wqthread|__ulock_wait|semaphore_wait_trap|__select|read$|__recvfrom')
line_re = re.compile(r'^([ +!:|]*)(\d+) (.+?)(?:  \(in ([^)]+)\))?(?:  ?\+ ?\d+.*|  \[0x[0-9a-f,]+\].*|$)')
threads = {}
current = None
in_tree = False
for raw in open(path, errors='replace'):
    if raw.startswith('Call graph:'): in_tree = True; continue
    if raw.startswith('Total number in stack') or raw.startswith('Sort by top of stack'): break
    if not in_tree: continue
    m = line_re.match(raw.rstrip('\n'))
    if not m: continue
    depth, count, name = len(m.group(1)), int(m.group(2)), m.group(3).strip()
    if name.startswith('Thread_'):
        current = name; threads[current] = []; continue
    if current is not None: threads[current].append((depth, count, name, m.group(4) or ''))
def pick(threads):
    for name, rows in threads.items():
        if want == 'main' and 'com.apple.main-thread' in name: return name, rows
        if want != 'main' and want in name: return name, rows
    return None, []
tname, rows = pick(threads)
if not rows: print('no thread', want, list(threads)[:8]); sys.exit(1)
total = rows[0][1] if rows else 0
# Self time per frame: count minus children counts; attribute by stack.
buckets = collections.Counter(); selfs = collections.Counter(); focus = collections.Counter()
focus_re = re.compile(opt('focus')) if opt('focus') else None
stack = []
compiled = [(n, re.compile(p)) for n, p in BUCKETS]
for i, (depth, count, name, lib) in enumerate(rows):
    while stack and stack[-1][0] >= depth: stack.pop()
    stack.append((depth, name, lib))
    children = 0
    j = i + 1
    child_depth = None
    while j < len(rows) and rows[j][0] > depth:
        if child_depth is None: child_depth = rows[j][0]
        if rows[j][0] == child_depth: children += rows[j][1]
        j += 1
    own = count - children
    if own <= 0: continue
    names = [f"{n} ({l})" for _, n, l in stack]
    if IDLE.search(name): buckets['idle / waiting'] += own; continue
    selfs[f"{name}  ({lib})"] += own
    which = 'other (system, AppKit, …)'
    for bname, pattern in compiled:
        if any(pattern.search(n) for n in names): which = bname; break
    buckets[which] += own
    if focus_re:
        for n in names:
            if focus_re.search(n): focus[n] += own; break
busy = total - buckets['idle / waiting']
print(f"{path}\n  thread: {tname[:70]}  samples {total} (1 ms each), busy {busy}")
for name, v in buckets.most_common():
    print(f"  {v:6d} ms  {100 * v / max(total, 1):5.1f}%  {name}")
print('  -- heaviest self time')
for name, v in selfs.most_common(int(opt('top', 25))): print(f"  {v:6d}  {name[:150]}")
if focus_re:
    print('  -- focus', opt('focus'))
    for name, v in focus.most_common(25): print(f"  {v:6d}  {name[:150]}")
