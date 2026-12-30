# Reads host.m's log and checks what ChromiumBlocker promises. Exit 0 when everything holds.
import json, re, sys
lines = [l.split("BLK ", 1)[1].rstrip("\n") for l in open(sys.argv[1], errors="replace") if "BLK " in l]
ok = True
def check(cond, name, detail=""):
    global ok
    print(("  ok   " if cond else "  FAIL ") + name + ("" if cond else "  " + detail))
    ok = ok and cond
def result(name, last=False):
    found = {}
    for l in lines:
        m = re.match(r"[\d.]+ %s \([\d]+ ms\) -> (.*)$" % re.escape(name), l)
        if m:
            found = json.loads(m.group(1))
            if not last: return found
    return found
def page(name):
    for l in lines:
        m = re.match(r"[\d.]+ PAGE %s blocked=(\d+) url=(\S+) page=(.*)$" % name, l)
        if m: return int(m.group(1)), m.group(2), json.loads(m.group(3) or "{}")
    return -1, "", {}
held = [int(m.group(1)) for l in lines for m in [re.match(r"[\d.]+ HELD tab blocked=(\d+)", l)] if m]
release = [float(l.split()[0]) for l in lines if l.endswith("hold released")]
commit = [float(l.split()[0]) for l in lines if "HELD commit" in l]
state = result("state.js", last=True).get("value") or {}
check(bool(release) and bool(commit) and commit[0] >= release[0], "page loads held until configured",
      f"release {release} commit {commit}")
check(bool(held) and held[0] >= 4, "held page blocked once released", f"{held}")
applied = result("apply.js")
check("value" in applied, "kite.apply", json.dumps(applied)[:300])
lint = (result("lint.js").get("value") or {})
check(lint.get("checked", 0) > 150 and not lint.get("bad"), "user filters parse", json.dumps(lint)[:500])
n, url, p = page("T1-params")
check(n >= 4, "ads and trackers blocked", f"{n}")
check(url.endswith("/page.html?id=1"), "tracking parameters removed", url)
check(p.get("hide") == "none", "Kite's cosmetic rule hides", json.dumps(p))
check(p.get("r", {}).get("/ok.png") == "load", "the page's own image loads", json.dumps(p))
n, url, p = page("T2-debounce")
check(url.endswith("/dest.html"), "tracking redirector skipped", url)
n, url, p = page("T3-allowed")
check(n == 0 and p.get("hide") == "block", "site switched off: nothing blocked", f"{n} {p.get('hide')}")
n, url, p = page("T4-on")
check(n >= 4, "site switched on again", f"{n}")
n, url, p = page("T5-off")
check(n == 0, "ad blocking off: nothing blocked", f"{n}")
n, url, p = page("T6-on-again")
check(n >= 4, "ad blocking on again", f"{n}")
ext = result("apply-external.js").get("value") or {}
check("example.org" in ext.get("added", []), "a site trusted in uBlock Origin is reported back", json.dumps(ext))
print(f"  note lists {len(state.get('lists', []))}: {state.get('entries')}")
print(f"  note filters: network {state.get('netFilters')}, cosmetic {state.get('cosmeticFilters')}, user {state.get('userFilterLines')} lines, trusted {state.get('userFiltersTrusted')}, auto-update every {state.get('autoUpdatePeriodHours')} h")
sys.exit(0 if ok else 1)
