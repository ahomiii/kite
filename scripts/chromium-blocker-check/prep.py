# Writes the driver calls host.m runs (js/*.js) from Kite's dump (`Kite -KiteChromiumBlockerDump want.json`):
#   prep.py <want.json> <out dir> <extension id> <test server port>
# Each script is ChromiumBlockerScript.driver with kite.apply(...) / kite.state() as ChromiumBlocker builds it,
# plus variants for the site switch, ad blocking off, a change made in uBlock Origin itself, and a parser check.
import json, sys, os
src, out, ext_id, port = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = json.load(open(src))
driver, off, want = d["driver"], d["offDirective"], d["want"]
# One test-only cosmetic rule, to see that user filters (Kite's rules) hide elements.
want["userFilters"] += "127.0.0.1##.kite-test-hide\n"
def script(expr, ms):
    s = driver.replace("%OFF%", json.dumps(off)).replace("%ORIGIN%", json.dumps("chrome-extension://" + ext_id))
    s = s.replace("%LEFT%", str(ms))
    return s.replace("%EXPRESSION%", expr)
def apply(w, ms=90000):
    return script("kite.apply(%s)" % json.dumps(w), ms)
os.makedirs(out, exist_ok=True)
open(f"{out}/state.js", "w").write(script("kite.state()", 30000))
w = dict(want); w["reloadWaitMs"] = 80000
open(f"{out}/apply.js", "w").write(apply(w))
again = dict(w); open(f"{out}/apply-again.js", "w").write(apply(again, 20000))
allow = dict(w); allow["whitelist"] = ["127.0.0.1"]; allow["synced"] = []
open(f"{out}/apply-allow.js", "w").write(apply(allow, 20000))
# After the allow step uBO has 127.0.0.1; Kite turns it on again (synced says it was there).
on = dict(w); on["whitelist"] = []; on["synced"] = ["127.0.0.1"]
open(f"{out}/apply-on.js", "w").write(apply(on, 30000))
offw = dict(w); offw["off"] = True; offw["keepLists"] = True; offw["autoUpdate"] = False
open(f"{out}/apply-off.js", "w").write(apply(offw, 20000))
# uBO-side change: someone trusted example.org in uBO; Kite's synced list doesn't have it -> reported as added.
ext = dict(w); ext["synced"] = []
open(f"{out}/apply-external.js", "w").write(apply(ext, 20000))
print("ok", len(want["userFilters"].splitlines()), "user filter lines")
open(f"{out}/inject.js", "w").write(script("send({what:'getWhitelist'}).then(t => send({what:'setWhitelist', whitelist: [...t.whitelist, 'example.org'].join('\\n')})).then(() => 'injected')", 10000))
lint = "import(extensionOrigin + '/js/static-filtering-parser.js').then((sfp) => { const p = new sfp.AstFilterParser({trustedSource: true, nativeCssHas: true}); const bad = []; let n = 0; for (const line of %s.split('\\n')) { if (!line.trim() || line.startsWith('!')) continue; n++; p.parse(line); if (p.hasError()) bad.push(line); } return {checked: n, bad}; })" % json.dumps(want["userFilters"])
open(f"{out}/lint.js", "w").write(script(lint, 20000))
