#!/usr/bin/env python3
"""Alternative layouts of Kite's bundled WebKit rule lists, for measuring what WebKit pays per request.

  python3 -I variants.py <Resources/Blocker> <out dir> <variant>

Writes a copy of the Blocker resource folder with other native-ads-*.json files and a manifest
that names them (new hashes, so Kite compiles them under new identifiers). Kite loads it with
KITE_BENCH_BLOCKER_DIR=<out dir> (bench builds).

A "wildcard rule" is a rule whose url-filter has a quantified term (`.*`, `x+`, `(...)?`) after the
shared `^[^:]+://+([^:/]+\\.)?` prefix: WebKit's compiler gives every distinct prefix that ends in a
quantified term a state machine of its own (CombinedURLFilters::processNFAs), and its interpreter
runs each of them over every request URL.

Variants:
  same          the bundled lists, re-encoded (control)
  nowild        wildcard rules removed. NOT a blocker anyone should ship: the floor of the matching cost.
  nocss         css-display-none rules removed (what the 21,000 site-specific hiding rules cost per request)
  wildshard     same decisions as bundled, other sharding: list 1 = every wildcard rule, every rule that is not
                anchored to a host, the hiding rules and all exceptions; list 2 = host-anchored plain block rules
                whose host no host-anchored wildcard exception can touch, with the plain exceptions and the few
                wildcard exceptions that are not tied to a literal host. Wildcard exceptions are compiled once
                instead of once per shard.
  wildshard-lean   wildshard without the wildcard rules that have an if-domain condition: the list for every site
                those rules do not name (same decisions there); the named sites keep the full list.
  wildshard-exact  wildshard, and host-anchored wildcard rules match the exact host only, not its subdomains
                (`||a.b.com/x/*/y` no longer matches `z.a.b.com`). CHANGES DECISIONS; measures what the
                any-subdomain group costs.
"""
import hashlib, json, lzma, os, re, shutil, sys

STD = '^[^:]+://+([^:/]+\\.)?'
HOST = re.compile(r'((?:[a-z0-9_-]|\\\.)+)')


def terms(p):
    """WebKit's url-filter regex subset as (text, quantified) terms."""
    out, i, n = [], 0, len(p)
    while i < n:
        c = p[i]
        if c == '\\': j = i + 2
        elif c == '[':
            j = i + 1
            while j < n and p[j] != ']': j += 2 if p[j] == '\\' else 1
            j += 1
        elif c == '(':
            depth, j = 0, i
            while j < n:
                if p[j] == '\\': j += 2; continue
                if p[j] == '(': depth += 1
                elif p[j] == ')':
                    depth -= 1
                    if depth == 0: j += 1; break
                j += 1
        else: j = i + 1
        q = j < n and p[j] in '*+?'
        if q: j += 1
        out.append((p[i:j], q)); i = j
    return out


def shape(rule):
    """(anchored to a host, has a wildcard after the shared prefix, literal host or None)."""
    p = rule['trigger']['url-filter']
    if p == '.*': return False, False, None
    anchored = p.startswith(STD)
    rest = p[len(STD):] if anchored else p
    t = terms(rest)
    while t and t[-1][0] == '.*': t.pop()          # WebKit drops a trailing .* itself
    wild = any(q for _, q in t)
    host = None
    if anchored:
        m = HOST.match(rest)
        tail = rest[m.end():] if m else rest
        # A literal host: the next thing is a separator class, a slash or the end, not a quantifier inside the host.
        if m and (tail == '' or tail.startswith('[') or tail.startswith('\\/') or tail.startswith('$') or tail.startswith(':')):
            host = re.sub(r'\\(.)', r'\1', m.group(1)).strip('.')
    return anchored, wild, host


def kind(rule):
    a = rule['action']['type']
    return 'E' if a == 'ignore-previous-rules' else 'C' if a == 'css-display-none' else 'B'


def merged(shards):
    """One list that decides like the shards together: every shard has all exceptions in order, and rules
    between two exceptions can be in any order."""
    exceptions = [r for r in shards[0] if kind(r) == 'E']
    for s in shards[1:]:
        assert [json.dumps(r, sort_keys=True) for r in s if kind(r) == 'E'] == [json.dumps(r, sort_keys=True) for r in exceptions]
    gaps = [[] for _ in range(len(exceptions) + 1)]
    for s in shards:
        g = 0
        for r in s:
            if kind(r) == 'E': g += 1
            else: gaps[g].append(r)
    out = []
    for g, rules in enumerate(gaps):
        out += [(g, 'R', r) for r in rules]
        if g < len(exceptions): out.append((g, 'E', exceptions[g]))
    return out   # (gap, R|E, rule) in list order


def related(a, b):
    return a == b or a.endswith('.' + b) or b.endswith('.' + a)


def wildshard(shards, exact=False, limit=150000):
    order = merged(shards)
    # Hosts of host-anchored wildcard exceptions with a literal host: plain blocks on related hosts stay with them.
    wild_exception_hosts = set()
    for _, k, r in order:
        if k != 'E': continue
        anchored, wild, host = shape(r)
        if wild and anchored and host: wild_exception_hosts.add(host)
    suffixes = set()
    for h in wild_exception_hosts:
        parts = h.split('.')
        for i in range(len(parts)): suffixes.add('.'.join(parts[i:]))
    def touches(host):
        """A URL on `host` (or a subdomain) can match a wildcard exception tied to a literal host."""
        parts = host.split('.')
        return host in suffixes or any('.'.join(parts[i:]) in wild_exception_hosts for i in range(len(parts)))
    first, second = [], []
    moved = 0
    for g, k, r in order:
        anchored, wild, host = shape(r)
        if k == 'E':
            first.append(r)
            # List 2 needs every exception that can match a URL one of its blocks matches: all plain ones (cheap), and
            # wildcard ones without a literal host. Wildcard exceptions on a literal host only touch related hosts, and
            # blocks on those are in list 1.
            if not wild or not (anchored and host): second.append(r)
        elif kind(r) == 'B' and anchored and not wild and host and not touches(host) and set(r['trigger']) - {'url-filter', 'load-type', 'resource-type', 'if-domain', 'unless-domain', 'load-context', 'url-filter-is-case-sensitive', 'request-method'} == set():
            second.append(r); moved += 1
        else:
            first.append(r)
    if exact:
        # exact == 'deep': only hosts below a registrable domain (three labels or more, two-label public suffixes
        # counted as one), where "any subdomain" is rarely what the rule's author meant.
        two_label_suffixes = {'co.uk', 'com.au', 'co.jp', 'com.br', 'co.nz', 'co.in', 'com.tr', 'co.za', 'com.cn', 'com.mx', 'org.uk', 'co.kr', 'com.tw', 'com.hk'}
        def deep(host):
            labels = host.split('.')
            return len(labels) - (1 if '.'.join(labels[-2:]) in two_label_suffixes else 0) > 2
        def narrow(r):
            anchored, wild, host = shape(r)
            if anchored and wild and host and (exact != 'deep' or deep(host)):
                r = json.loads(json.dumps(r)); r['trigger']['url-filter'] = '^[^:]+://+' + r['trigger']['url-filter'][len(STD):]
            return r
        first = [narrow(r) for r in first]; second = [narrow(r) for r in second]
    assert len(first) <= limit and len(second) <= limit, (len(first), len(second))
    return [first, second]


def main():
    source, out, variant = sys.argv[1], sys.argv[2], sys.argv[3]
    shutil.rmtree(out, ignore_errors=True)
    shutil.copytree(source, out)
    manifest = json.load(open(os.path.join(source, 'manifest.json')))
    ads = [n for n in manifest['native'] if n['component'] == 'ads']
    shards = [json.loads(lzma.open(os.path.join(source, n['file'])).read()) for n in ads]
    if variant == 'same': new = shards
    elif variant == 'nowild': new = [[r for r in s if not shape(r)[1]] for s in shards]
    elif variant == 'nocss': new = [[r for r in s if kind(r) != 'C'] for s in shards]
    elif variant == 'nowild-nocss': new = [[r for r in s if not shape(r)[1] and kind(r) != 'C'] for s in shards]
    elif variant == 'wildshard': new = wildshard(shards)
    elif variant == 'wildshard-exact': new = wildshard(shards, exact=True)
    elif variant == 'wildshard-exact-deep': new = wildshard(shards, exact='deep')
    elif variant == 'wildshard-prefix':
        # The same language (bar URLs with user:password@ or odd schemes), fewer interpreter steps: the shared prefix of
        # wildcard rules as `^[a-z]+://([^/]+\.)?`, whose character classes take fewer range checks per character.
        new = wildshard(shards)
        def cheaper(r):
            anchored, wild, host = shape(r)
            if anchored and wild:
                r = json.loads(json.dumps(r)); r['trigger']['url-filter'] = '^[a-z]+://([^/]+\\.)?' + r['trigger']['url-filter'][len(STD):]
            return r
        new = [[cheaper(r) for r in s] for s in new]
    elif variant == 'wildshard-lean':
        # For pages of sites that no conditional wildcard rule names: a rule with if-domain can only fire on those
        # sites, so leaving the wildcard ones out changes nothing anywhere else. (The app would attach the full
        # list 1 on the named sites; `lean-sites.txt` lists them.)
        new = wildshard(shards)
        dropped = [r for r in new[0] if shape(r)[1] and 'if-domain' in r['trigger']]
        new[0] = [r for r in new[0] if not (shape(r)[1] and 'if-domain' in r['trigger'])]
        sites = sorted({d.lstrip('*') for r in dropped for d in r['trigger']['if-domain']})
        open(os.path.join(out, 'lean-sites.txt'), 'w').write('\n'.join(sites) + '\n')
        print(f"lean: {len(dropped)} conditional wildcard rules left out; they name {len(sites)} sites")
    else: raise SystemExit('unknown variant ' + variant)
    for n, rules in zip(ads, new):
        os.remove(os.path.join(out, n['file']))
        data = json.dumps(rules, ensure_ascii=False, separators=(',', ':')).encode()
        n['file'] = n['file'].replace('.json.lzma', f'.{variant}.json')
        open(os.path.join(out, n['file']), 'wb').write(data)
        n['bytes'], n['rules'], n['sha256'] = len(data), len(rules), hashlib.sha256(data).hexdigest()
        wild = sum(1 for r in rules if shape(r)[1])
        print(f"{n['file']}: {len(rules)} rules, {wild} wildcard rules, {sum(1 for r in rules if kind(r) == 'E')} exceptions, {sum(1 for r in rules if kind(r) == 'C')} hiding rules")
    json.dump(manifest, open(os.path.join(out, 'manifest.json'), 'w'), indent=1)


if __name__ == '__main__':
    main()
