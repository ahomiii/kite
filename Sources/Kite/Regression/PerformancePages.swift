#if DEBUG
import AppKit
@testable import BlockerKit
import WebKit

// What Kite's scripts cost a page. Each script runs in a web view of the case's own, after a script that counts what
// it asks of the page (in Kite's isolated world, whose prototypes and globals the page doesn't share).
extension PerformanceRegression {
    /// Counts reads of an accessor in `counts[key]`.
    private static let counting = """
    globalThis.counts = {};
    globalThis.countReads = (owner, name, key) => {
      counts[key] = 0;
      const old = Object.getOwnPropertyDescriptor(owner, name);
      Object.defineProperty(owner, name, { configurable: true, get() { counts[key]++; return old.get.call(this); } });
    };
    globalThis.countCalls = (owner, name, key, only = () => true) => {
      counts[key] = 0;
      const old = owner[name];
      owner[name] = function (...args) { if (only(...args)) counts[key]++; return old.apply(this, args); };
    };
    """

    /// Answers the generic hiding script: no rule for any name.
    private final class NoRules: NSObject, WKScriptMessageHandlerWithReply {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            replyHandler("", nil)
        }
    }

    private static func hidingView(_ t: RegressionTest, _ counters: String, after: String = "") -> WKWebView {
        t.plainView([counting + counters, InjectionBuilder.genericCosmeticsScript, after]) {
            $0.userContentController.addScriptMessageHandler(NoRules(), contentWorld: FeatureWorld.world, name: GenericCosmeticsHandler.name)
        }
    }

    private static func numbers(_ value: Any?) -> [Double] { (value as? [Any] ?? []).map { ($0 as? NSNumber)?.doubleValue ?? .nan } }

    static let pages: [RegressionCase] = [
        RegressionCase("10f23f82 autofill-reads-once", "Speedometer ran a third slower: the autofill script read the whole form on every Enter and click", engine: .webkit) { t in
            let fields = (0..<200).map { "<label>Item \($0) <input id=i\($0) name=item\($0)></label>" }.joined()
            let port = await t.pages("<!doctype html><form onsubmit='return false'>\(fields)<button type=button id=b>Add</button></form>")
            let view = t.plainView([])
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            // `classify` begins with the field's autocomplete attribute.
            _ = await t.kiteJS(view, counting + "countCalls(Element.prototype, 'getAttribute', 'fields', name => name === 'autocomplete')")
            view.evaluateJavaScript(AutofillScript.source(test: true), in: nil, in: FeatureWorld.world)
            let found = numbers(await t.kiteJS(view, """
                const ready = typeof __kiteAf === 'object';
                counts.fields = 0;
                const type = id => { const f = document.getElementById(id); f.value = 'x'; f.dispatchEvent(new InputEvent('input', { bubbles: true })); };
                for (let i = 0; i < 100; i++) {
                  type('i0');
                  document.getElementById('i0').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
                  document.querySelector('form').dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
                  document.getElementById('b').click();
                }
                const same = counts.fields;
                type('i1');
                return [ready, same, counts.fields];
                """))
            guard t.check(found.count == 3 && found[0] == 1, "the script is in the page", "\(found)") else { return }
            t.check(found[1] == 1, "a hundred items added: the field typed into is judged once, the other 199 never", "\(found[1]) fields read")
            t.equal(found[2], 2, "another field typed into is judged too")
        },

        RegressionCase("15dd125e hiding-scan-batched", "Element hiding slowed pages that change a lot", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><div id=box></div>")
            let view = hidingView(t, "countReads(Element.prototype, 'localName', 'scanned');")
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            let found = numbers(await t.kiteJS(view, """
                const box = document.getElementById('box'), wait = ms => new Promise(done => setTimeout(done, ms));
                await wait(100);
                counts.scanned = 0;
                // Fifty versions of a list, each seen by the observer (a microtask) before the next.
                for (let i = 0; i < 50; i++) { box.innerHTML = '<p class=a><b></b></p>'.repeat(50); await null; }
                const during = counts.scanned;
                await wait(300);
                return [during, counts.scanned];
                """))
            guard t.check(found.count == 2, "the page ran") else { return }
            t.equal(found[0], 0, "nothing is looked at while the page is still changing")
            t.check(found[1] >= 100 && found[1] <= 210, "afterwards the version that stayed is, once", "\(found[1]) elements for 100")
        },

        RegressionCase("287e3ca3 no-token-lists", "Element hiding gave every element of a page a permanent class list, growing its memory", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><body>" + (0..<3000).map { "<div class='c\($0) d'></div>" }.joined())
            let view = hidingView(t, "countReads(Element.prototype, 'localName', 'scanned'); countReads(Element.prototype, 'classList', 'lists');")
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            await t.sleep(0.3)
            let found = numbers(await t.kiteJS(view, "return [counts.scanned, counts.lists]"))
            guard t.check(found.count == 2 && found[0] >= 3000, "the page's elements were looked at", "\(found)") else { return }
            t.equal(found[1], 0, "without asking one of them for its classList")
        },

        RegressionCase("ba504c7c frame-size-not-forced", "Pages with many frames lost some 100 ms to forced layouts", engine: .webkit) { t in
            let html = "<!doctype html><title>f</title>" + String(repeating: "<iframe src='/frame' width=300 height=100></iframe>", count: 4)
            guard let (_, port) = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data((path == "/" ? html : "<!doctype html><p class=x>frame</p>").utf8)
                return response
            }) else { return }
            // A page on screen; this view has no window.
            let view = hidingView(t, "countReads(window, 'innerWidth', 'sizes'); Object.defineProperty(Document.prototype, 'visibilityState', { get: () => 'visible' });", after: "globalThis.atStart = counts.sizes;")
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            let found = numbers(await t.kiteJS(view, "return Array.from(frames, f => f.atStart ?? -1)"))
            t.check(found.count == 4 && found.allSatisfy { $0 == 0 }, "no frame asks for its size while it starts", "\(found)")
        },

        RegressionCase("62adfeb4 responses-not-copied", "Pages with many fetch calls ran 15 to 18 % slower because Kite copied each response", engine: .webkit) { t in
            guard let (_, port) = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                if path.hasPrefix("/data") { response.type = "application/json"; response.body = Data("{\"a\":[1,2,3]}".utf8) }
                else { response.body = Data("<!doctype html><title>fetch</title>".utf8) }
                return response
            }) else { return }
            t.setDefault(VideoDownloadPrefs.enabledKey, true)
            let count = "window.plainFetch = fetch; window.copies = 0; for (const name of ['clone']) { const old = Response.prototype[name]; Response.prototype[name] = function () { window.copies++; return old.call(this); }; }"
            let view = t.plainView([]) {
                $0.userContentController.addUserScript(WKUserScript(source: count, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
                VideoSniffer.install(on: $0.userContentController)
            }
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            let found = numbers(try? await view.callAsyncJavaScript("""
                let read = 0;
                for (let i = 0; i < 30; i++) {
                  const r = await fetch('/data' + i), how = ['json', 'text', 'arrayBuffer', 'blob'][i % 4];
                  if (await r[how]()) read++;
                }
                const own = window.copies;
                const r = await fetch('/data'); r.clone(); await r.text();
                return [fetch !== window.plainFetch ? 1 : 0, read, own, window.copies];
                """, arguments: [:], in: nil, contentWorld: .page))
            t.check(found == [1, 30, 0, 1], "with Kite watching, thirty answers read by the page, none copied (the page's own copy is counted)", "\(found)")
        },

        RegressionCase("c1dda1a5 many-links-capped", "Pages with thousands of links stuttered when the pointer moved", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><body>" + (0..<3000).map { "<a href='/p\($0)'>l\($0)</a> " }.joined())
            // Every link counts as on screen (this view has no window to say so).
            let observer = """
            globalThis.IntersectionObserver = class {
              constructor(f) { this.f = f; this.q = []; }
              observe(e) { if (this.q.push(e) === 1) queueMicrotask(() => { const q = this.q; this.q = []; this.f(q.map(target => ({ target, isIntersecting: true }))); }); }
              disconnect() {}
            };
            """
            let view = t.plainView([counting + observer])
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            view.evaluateJavaScript(LinkNetScript.source, in: nil, in: FeatureWorld.world)
            let found = numbers(await t.kiteJS(view, """
                const net = window.__kiteLinkNet;
                net.config({ on: true, test: true, live: false, log: true });
                await new Promise(done => setTimeout(done, 50));
                countCalls(Element.prototype, 'getBoundingClientRect', 'boxes');
                let most = 0;
                for (let i = 1; i <= 20; i++) {
                  counts.boxes = 0;
                  net._clock(10000 + i * 600);
                  document.dispatchEvent(new MouseEvent('mousemove', { clientX: 20 + i * 10, clientY: 20 + i * 10, bubbles: true }));
                  most = Math.max(most, counts.boxes);
                }
                return [net._stats().visible, most];
                """))
            guard t.check(found.count == 2 && found[0] == 3000, "3,000 links on screen", "\(found)") else { return }
            t.check(found[1] > 0 && found[1] <= 300, "a move of the pointer reads the boxes of 300 at most", "\(found[1])")
        },

        RegressionCase("92ce373d dark-styled-once", "With website dark mode on, pages were styled twice as they opened", engine: .webkit) { t in
            let was = WebsiteDarkMode.enabled
            WebsiteDarkMode.setEnabled(true)
            t.afterwards { WebsiteDarkMode.setEnabled(was) }
            // The mark on the root is what the whole page's style depends on.
            let port = await t.pages("""
            <!doctype html><html><head><script>
            window.first = document.documentElement.getAttribute('data-kite-dark'); window.changes = 0;
            new MutationObserver(l => { changes += l.length; }).observe(document.documentElement, { attributes: true, attributeFilter: ['data-kite-dark'] });
            </script></head><body style='background:#fff;color:#000'><p>light</p></body></html>
            """)
            let view = t.plainView([])
            WebsiteDarkMode.attach(view, url: nil)
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            let looked = await t.kiteJS(view, "if (!globalThis.kiteDark) return false; kiteDark(); await null; return true") as? Bool
            let found = try? await view.callAsyncJavaScript("return String(window.first) + ' ' + window.changes", arguments: [:], in: nil, contentWorld: .page) as? String
            t.check(looked == true && found == "on 0", "a light page is marked before anything of it is read, and never again", found ?? "nothing")
        },

        RegressionCase("cdf4da75 dark-looks-paced", "Speedometer fell from 35 to 30 with website dark mode on: it looked at the page too often", engine: .webkit) { t in
            let was = WebsiteDarkMode.enabled
            WebsiteDarkMode.setEnabled(true)
            t.afterwards { WebsiteDarkMode.setEnabled(was) }
            let port = await t.pages("<!doctype html><body style='background:#fff;color:#000'><p>light</p></body>")
            // The script's clock, timers and size reports, run by hand.
            let view = t.plainView([counting + """
            const fake = globalThis.fake = { now: 1000, timers: [], sizes: [], clock: performance };
            performance.now = () => fake.now;
            globalThis.setTimeout = (f, d = 0) => fake.timers.push({ at: fake.now + d, f });
            globalThis.clearTimeout = id => { if (fake.timers[id - 1]) fake.timers[id - 1].f = null; };
            globalThis.requestAnimationFrame = () => 0;
            globalThis.ResizeObserver = class { constructor(f) { fake.sizes.push(f); } observe() {} disconnect() {} };
            countCalls(globalThis, 'getComputedStyle', 'looks', e => e === document.documentElement);
            """])
            WebsiteDarkMode.attach(view, url: nil)
            guard await t.load(view, "http://127.0.0.1:\(port)/") else { return }
            let found = numbers(await t.kiteJS(view, """
                fake.timers = fake.timers.map(() => ({ at: Infinity, f: null }));   // those of the load
                const before = fake.timers.length;
                for (let i = 0; i < 50; i++) document.body.click();
                const clicks = fake.timers.length - before;
                counts.looks = 0;
                for (let i = 0; i < 500; i++) {
                  fake.now += 4;
                  for (const f of fake.sizes) f();
                  for (const timer of fake.timers) if (timer.f && timer.at <= fake.now) { const f = timer.f; timer.f = null; f(); }
                }
                return [clicks, counts.looks];
                """))
            guard t.check(found.count == 2, "the page ran") else { return }
            t.equal(found[0], 0, "clicks a script makes lead to no look")
            t.check(found[1] >= 2 && found[1] <= 7, "500 changes of size in 2 s: a look every 400 ms", "\(found[1]) looks")
        },
    ]
}
#endif
