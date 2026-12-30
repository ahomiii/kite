#!/usr/bin/env python3
"""What the cookie-notice lists Brave ships by default do, rule by rule.

  python3 -I cookie_rules.py <brave cookie list.txt> [--kite <ThirdParty/filters/sources/easylist-cookie.txt>] [--sites a.com,b.com]

Brave's "Cookie notice blocker" component is three lists in one file: EasyList Cookie, uBlock
filters – Cookie Notices, and Brave's own additions. This splits it at the list headers, counts
each kind of rule and sorts every button-clicking rule (trusted-click-element) into
  reject   presses a reject / decline / necessary-only / "do not sell" control
  accept   presses an accept / agree / allow-all control (consent is given)
  other    opens settings, saves the current (default) choice, closes, or can't be told from the selector
A rule that presses several buttons in a row takes the class of its last recognisable one.
"""
import re, sys, collections

args = sys.argv[1:]
def opt(name, default=None):
    return args[args.index('--' + name) + 1] if '--' + name in args else default
text = open(args[0], encoding='utf8', errors='replace').read().split('\n')
sections, name, start = [], 'head', 0
for i, l in enumerate(text):
    m = re.match(r'! Title: (.+)', l)
    if m:
        if i - start > 20: sections.append((name, text[start:i]))
        name, start = m.group(1).strip(), i
sections.append((name, text[start:]))

ACCEPT = re.compile(r'accept|agree(?!ment)|allow|consent(?!-(?:banner|bar|box|dialog|modal|popup|wrapper|container|notice))|zustimm|akzept|einverstanden|alle[ns]?[ _-]?(?:cookies|zulassen|akzept)|accepter|tout accepter|aceptar|accetta|aceitar|godk[aä]nn|hyv[aä]ksy|got ?it|i understand|okay|\bok\b|\byes\b|continue|approve|confirm(?!-(?:choices|selection|my))|opt-?in|sp_choice_type_11|read for free|cc-allow|cookie-?ok|submit-?all|enable-?all|allowall|acceptall|agree-?all|btn-?yes|\.yes\b|js-accept|cmp-accept|primary', re.I)
REJECT = re.compile(r'reject|declin|den[yi]|refus|necessar|essential|required|disagree|ablehn|nur (?:erforderlich|notwendig)|notwendig|erforderlich|rechaz|rifiut|recus|avvis|kiel|weiger|opt-?out|do not sell|do-not-sell|ccpa|sp_choice_type_13|\bno\b|btn-?no|\.no\b|only-?(?:necessary|essential|required|functional)|minimal|strict|without (?:accept|agree|consent)|continuer sans|ohne (?:zustimm|einwillig)|not-?accept|dont-?allow|disallow|cc-deny|cc-dismiss(?=.*deny)|reject-?all|decline-?all|deny-?all|refuse-?all', re.I)
NEUTRAL = re.compile(r'save|confirm-(?:choices|selection|my)|manage|settings|preferences|customi[sz]e|options|close|dismiss|sp_choice_type_12|sp_choice_type_15|learn|more|speichern|enregistrer|guardar|opslaan|uložit|zapisz', re.I)

def classify(selector):
    # A click chain: several selectors separated by commas at top level are pressed in order.
    last = 'other'
    for part in re.split(r',\s*(?![^\[\(]*[\]\)])', selector):
        part = re.sub(r':not\([^)]*\)', '', part)          # what a selector excludes says nothing about what it presses
        r, a, n = REJECT.search(part), ACCEPT.search(part), NEUTRAL.search(part)
        if r: last = 'reject'
        elif a and not n: last = 'accept'
        elif n: last = 'other'
    return last

def rules(lines):
    for l in lines:
        if l and not l.startswith('!') and not l.startswith('['): yield l

want = [s for s in (opt('sites') or '').split(',') if s]
grand = collections.Counter()
for name, lines in sections:
    c = collections.Counter(); scriptlets = collections.Counter(); clicks = collections.Counter(); examples = collections.defaultdict(list)
    for l in rules(lines):
        m = re.search(r'#@?#\+js\(([^,)]*),?\s*(.*)\)\s*$', l)
        if m:
            s = m.group(1).strip(); scriptlets[s] += 1; c['scriptlet'] += 1
            if 'click' in s:
                sel = m.group(2).split(', ,')[0]
                k = classify(sel); clicks[k] += 1
                if len(examples[k]) < 4: examples[k].append(l[:150])
                dom = l.split('#')[0]
                if any(w in dom for w in want): print(f"   [{name[:22]}] {k:6} {l[:170]}")
        elif '#@#' in l: c['cosmetic exception'] += 1
        elif re.search(r'#\??#', l):
            c['hide: generic' if l.startswith('##') or l.startswith('#?#') else 'hide: site-specific'] += 1
        elif l.startswith('@@'): c['network exception'] += 1
        else: c['network block'] += 1
    if not sum(c.values()): continue
    print(f"\n== {name}: {sum(c.values())} rules: " + ', '.join(f"{k} {v}" for k, v in c.most_common()))
    if scriptlets: print('   scriptlets: ' + ', '.join(f"{k} {v}" for k, v in scriptlets.most_common(12)))
    if clicks:
        print(f"   button-clicking rules: reject {clicks['reject']}, accept {clicks['accept']}, other {clicks['other']}")
        for k in ('accept', 'reject', 'other'):
            for e in examples[k][:3]: print(f"      {k}: {e}")
    grand.update({f'click {k}': v for k, v in clicks.items()})
print('\nall lists, button-clicking rules:', dict(grand))
