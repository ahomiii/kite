# Regression tests

Every bug fixed in Kite since its first build, and the test that keeps it fixed.

- Run them: `scripts/regression-test.sh` (options at the top of the script). iPhone and iPad cases are in `iOS/KiteTests/Regression*.swift`; as of 25 December 2026 the iOS app needs `Sources/Kite/Model/PageAddress.swift` added to `iOS/project.yml`, and Xcode 27.3, before `scripts/ios-build.sh` can build them.
- Mac cases are in `Sources/Kite/Regression/`, one per bug, named after the commit that fixed it. Older self-tests are named by file and line as of 25 December 2026.
- A new case counts only after it was seen failing with its fix taken out (in a throwaway worktree, never committed).
- **present** means the bug, or part of it, still exists; see `docs/known-bugs/README.md`. **untestable** means production code would have to change first.
- A row found both in a commit and in a session appears twice; "duplicate" names the other row by its number.

## Ad blocker

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.100 | 2026-11-29 | bbe4ac17 | both | Exceptions in one list did not cancel blocks from another, breaking sites | Tests/BlockerKitSmoke/main.swift:1431 and :1499-1515 |
| 1.101 | 2026-11-29 | bbe4ac17 | both | Old downloaded lists were used instead of newer ones shipped with an app update | Tests/BlockerKitSmoke/main.swift:2739 (scenario stale-download, run by scripts/blocker-smoke.sh) |
| 1.102 | 2026-11-29 | bbe4ac17 | mac | Test runs changed the user's ad-block lists and exceptions | Sources/Kite/Web/BlockerSelfTest.swift:417 |
| 1.123 | 2026-11-29 | b82d8e2b | both | A request blocked by rules in two lists was counted twice | Tests/BlockerKitSmoke/main.swift:1416 |
| 1.124 | 2026-11-29 | b82d8e2b | both | YouTube's home masthead ad was hidden but its muted video kept playing | Tests/BlockerKitSmoke/main.swift:999 |
| 1.28 | 2026-11-29 | e9393900 | mac | A new tab could load without any ad-block lists | `e9393900 reused-controller` (seen failing without the fix) |
| 1.36 | 2026-11-29 | 3e99f4f2 | mac | The toolbar lion stayed coloured after Shields was switched off | **feature removed** Shields button and panel were removed; the per-site switch is a menu item (SiteBlocking, Sources/Kite/Web/BlockerSelfTest.swift:448-453) |
| 1.69 | 2026-11-29 | 15a251a5 | mac | Switching the blocker off in a private window was saved for good | Sources/Kite/UI/Brave/BraveSelfTest.swift:220-224; Sources/Kite/Web/BlockerSelfTest.swift:532-537 |
| 1.71 | 2026-11-29 | 15a251a5 | mac | Shields showed "up" for a site while ad blocking was off altogether | Panel replaced by SiteBlocking: Sources/Kite/Web/BlockerSelfTest.swift:513-514 (no site switch while off) |
| 1.99 | 2026-11-29 | bbe4ac17 | both | One filter rule WebKit refuses disabled the whole list | Tests/BlockerKitSmoke/main.swift:2711-2723 (scenario bad-rule) |
| 2.3 | 2026-11-30 | bb507e97 | both | Slow first paint on ordinary sites with blocking on (about 45-200 ms extra): every whole-site exception was weighed against every request | Tests/BlockerKitSmoke/main.swift:1537 (one merged rule with both sites), 1539 (idempotent), 1553-1560 (same decisions) |
| 2.43 | 2026-12-01 | 424d2f08 | both | Trackers such as chartbeat, cxense and crazyegg were not blocked | `424d2f08 badfilter-exact-options` (seen failing without the fix); iOS: duplicate: 2.43 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 424d2f08 badfilter-exact-options seen failing without the fix |
| 2.44 | 2026-12-01 | 424d2f08 | both | Many uBlock rules did nothing or did the wrong thing (scriptlet arguments, HTML filters, :remove-attr, $redirect) | Tests/BlockerKitSmoke/main.swift:1690 (table of rules from 1660) |
| 2.47 | 2026-12-01 | 424d2f08 | both | Ads showed while a new rule set was compiling after an update | Tests/BlockerKitSmoke/main.swift:553; iOS/KiteTests/BlockerUpdateTests.swift:45 |
| 2.48 | 2026-12-01 | b185b317 | both | An update that changed the site list of a built-in script rule switched that rule off | Tests/BlockerKitSmoke/main.swift:2520, 2531 |
| 2.49 | 2026-12-01 | 0a3ee072 | both | Update filter lists now failed on a hotspot or in Low Data Mode, saying the Mac is offline | `0a3ee072 update-now-metered` (seen failing without the fix; session setters observed through the runtime, no seam); iOS: duplicate: 2.49 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 0a3ee072 update-now-metered seen failing without the fix; session setters observed through the runtime, no seam |
| 7.132 | 2026-12-01 | 424d2f08 | mac | $badfilter rules cancelled more rules than they name | BlockerKitSmoke/main.swift:1709-1711 |
| 7.133 | 2026-12-01 | 424d2f08 | mac | No ad blocking for 5-13 s after an app update | BlockerSelfTest.swift:394-396 |
| 7.134 | 2026-12-01 | 0a3ee072 | mac | "Update now" did nothing on a metered network | duplicate: 0a3ee072 update-now-metered same bug as 2.49 |
| 2.57 | 2026-12-02 | 9142ca1a | both | A $denyallow rule also unblocked requests other lists block | Tests/BlockerKitSmoke/main.swift:1459, 1461, 1462 |
| 2.58 | 2026-12-02 | 9142ca1a | both | Blocked ad frames and images left empty holes in pages | Tests/BlockerKitSmoke/main.swift:1444, 1445 |
| 2.65 | 2026-12-02 | 61b85a93 | both | Google's old ad loader (googletagservices gpt.js) was allowed on every site | Tests/BlockerKitSmoke/main.swift:1399, 1411 |
| 2.78 | 2026-12-03 | 6fcfc81c | both | After a partly failed first update EasyPrivacy, Peter Lowe's and all cookie-notice rules stopped working | `6fcfc81c first-update-partly-failed` (seen failing without the fix); iOS: duplicate: 2.78 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 6fcfc81c first-update-partly-failed seen failing without the fix |
| 3.1 | 2026-12-03 | dbce8db3 | both | uBlock Origin's own scriptlet rules with named options did nothing or were dropped (183 rules); on YouTube, prefetched player data kept all its ads | tests/BlockerKitSmoke/main.swift:947 (prefetch loses ads, title kept), :949, :950, :953 |
| 3.2 | 2026-12-03 | 76bbfa91 | both | After a list edited a shipped privileged rule in place, the first update removed the rule altogether until the next Kite release | tests/BlockerKitSmoke/main.swift:2532 |
| 3.3 | 2026-12-03 | 76bbfa91 | mac | Embedded YouTube players started before their ad rules were in the frame | tests/BlockerKitSmoke/main.swift:1069 (embed early and late = 1) |
| 3.4 | 2026-12-03 | 07e76904 | both | With uBO's rule set alone a YouTube video opened by a click was requested twice and started about 1 s later | `07e76904 youtube-one-request-rewriter` (seen failing without the fix); iOS: duplicate: 3.4 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 07e76904 youtube-one-request-rewriter seen failing without the fix |
| 3.5 | 2026-12-03 | c7c54165 | both | Downloaded AdGuard/uBO lists could never bring new trusted scriptlets, and YouTube ran a stale AdGuard copy once AdGuard changed its raw JS | tests/BlockerKitSmoke/main.swift:2541-2577 (fresh == freshExpected, effectiveYouTubeScripts) |
| 3.6 | 2026-12-03 | dd234f50 | both | uBO rules for frames below a site (site>>) matched nothing, so pop-under guards and consent dialogs in third-party frames were not handled | tests/BlockerKitSmoke/main.swift:1042 |
| 6.15 | 2026-12-03 | dbce8db3 | both | YouTube showed ads: the player data prefetched with an in-page navigation kept all its ads | tests/BlockerKitSmoke/main.swift:943,945,947,949,950 |
| 6.16 | 2026-12-03 | dbce8db3 | both | Eleven of uBlock's YouTube Quick Fixes rules were downloaded but dropped in conversion (e.g. iframe bypass guard) | `dbce8db3 ubo-scriptlets-kept` (seen failing without the fix); iOS: duplicate: 6.16 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: dbce8db3 ubo-scriptlets-kept seen failing without the fix |
| 7.80 | 2026-12-03 | dbce8db3 | mac | Ads showed on YouTube: uBlock Origin's scriptlet rules were read with the wrong argument rules | BlockerKitSmoke/main.swift:1052-1054,1635-1655 |
| 7.81 | 2026-12-03 | 76bbfa91 | mac | YouTube ads came back after a filter list update | BlockerKitSmoke/main.swift:2535,2571 |
| 7.82 | 2026-12-03 | 76bbfa91 | mac | Ads showed in embedded YouTube players | BlockerKitSmoke/main.swift:1070 |
| 7.83 | 2026-12-03 | dd234f50 | mac | uBO rules for frames below a site never applied | BlockerKitSmoke/main.swift:1043,1655 |
| 7.84 | 2026-12-03 | 6fcfc81c | both | If one filter list failed its first download its rules were lost | duplicate: 6fcfc81c first-update-partly-failed same bug as 2.78; iOS: duplicate: 7.84 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; duplicate there: 6fcfc81c first-update-partly-failed same bug as 2.78 |
| 3.10 | 2026-12-07 | 63761a26 | both | A list's CSS rule could make pages fetch a URL (beacons, attribute exfiltration through url(), image-set, escapes) | `63761a26 css-that-fetches` (seen failing without the fix); iOS: duplicate: 3.10 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 63761a26 css-that-fetches seen failing without the fix |
| 3.11 | 2026-12-07 | 63761a26 | both | An untrusted list could run a trusted scriptlet by writing //scriptlet(,'trusted-…'), which the name check read differently from the engine | `63761a26 trusted-scriptlet-disguised` (seen failing without the fix); iOS: duplicate: 3.11 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 63761a26 trusted-scriptlet-disguised seen failing without the fix |
| 3.12 | 2026-12-07 | 63761a26 | both | One list shard refused by an older WebKit left the browser without any ad blocking | `63761a26 one-bad-list` (seen failing without the fix); iOS: duplicate: 3.12 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 63761a26 one-bad-list seen failing without the fix |
| 3.122 | 2026-12-07 | cdfa6b42 | mac | Ad blocking rules written for Safari 26 were ignored or misapplied on macOS 13's WebKit | tests/BlockerKitSmoke/main.swift:2079-2090 |
| 3.13 | 2026-12-07 | 63761a26 | mac | On macOS 14/15 with Safari 17/18 an exception limited to one frame's site applied everywhere, unblocking ads | **untestable**:  the decision is a static let behind #available(macOS 26), always false on this Mac; needs a function of (macOS version, WebKit version) in LegacyTriggers |
| 3.14 | 2026-12-07 | 63761a26 | mac | Generic element hiding did nothing on macOS 13 before Safari 16.4 | `63761a26 hiding-without-constructed-sheets` (seen failing without the fix) |
| 3.9 | 2026-12-07 | 63761a26 | both | A list selector containing { } could add the list's own CSS to every page (untrusted list, tracking beacons) | `63761a26 selector-with-css` (seen failing without the fix); iOS: duplicate: 3.9 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 63761a26 selector-with-css seen failing without the fix |
| 3.221 | 2026-12-08 | c2446b9a | mac | Turning the ad blocker off for a site in a private window turned it off in normal windows too | Sources/Kite/UI/Brave/BraveSelfTest.swift:221; Sources/Kite/Web/BlockerSelfTest.swift:532 |
| 3.230 | 2026-12-08 | c2446b9a | both | A malformed filter rule crashed the list converter | `c2446b9a malformed-rule-crash` (seen failing without the fix); iOS: duplicate: 3.230 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: c2446b9a malformed-rule-crash seen failing without the fix |
| 4.31 | 2026-12-08 | c7ee0b0e,07f94659 | ios | The per-site ad-blocker switch did nothing in private tabs | iOS/KiteTests/BlockerPageTests.swift:209 |
| 7.175 | 2026-12-08 | c2446b9a | mac | A private window's ad blocker choice changed normal windows too | BraveSelfTest.swift:220-224; BlockerSelfTest.swift:532-537; BlockerKitSmoke/main.swift:1078 |
| 4.102 | 2026-12-09 | 15dd125e | mac | Sites with a generic-hiding exception were still scanned | Tests/BlockerKitSmoke/main.swift:1254-1268 |
| 4.110 | 2026-12-09 | bc8e8bc9 | both | Unsubscribe pages broke | Tests/BlockerKitSmoke/main.swift tracking-parameter block near 2050; iOS/KiteTests/LinkTrackingTests.swift:21 |
| 4.111 | 2026-12-09 | bc8e8bc9 | both | Requests allowed by a site exception with a request method were blocked | Tests/BlockerKitSmoke/main.swift:519,2096 |
| 4.116 | 2026-12-09 | 9aae40f6 | both | Pages stayed blank for up to 4 s when their A/B-test vendor was blocked | Tests/BlockerKitSmoke/main.swift:1698-1874 |
| 4.117 | 2026-12-09 | 9aae40f6 | both | Sites relying on a blocked A/B-test script broke or stayed hidden | Tests/BlockerKitSmoke/main.swift:1714,1800 |
| 4.118 | 2026-12-09 | 14fb7669 | both | Reloading the same address left the page hidden again | `14fb7669 reload-hidden-again` (seen failing without the fix); iOS: duplicate: 4.118 in gap-blocker.tsv code shared with the Mac, no iOS part of its own; tested there: 14fb7669 reload-hidden-again seen failing without the fix |
| 6.33 | 2026-12-09 | bc8e8bc9 | both | Some tracking parameters stayed in links (hsCtaTracking, _gl and others) | `bc8e8bc9 tracking-parameters` (seen failing without the fix); iOS: covered: LinkTrackingTests.testNewerParametersAndUnsubscribePages iOS side; fails without the fix |
| 6.34 | 2026-12-09 | bc8e8bc9 | both | Unsubscribe pages broke because their mkt_tok / ck_subscriber_id was stripped | tests/BlockerKitSmoke/main.swift:2052,2054; iOS/KiteTests/LinkTrackingTests.swift:26 |
| 6.35 | 2026-12-09 | bc8e8bc9 | both | Site exceptions limited to a request method did not apply, so allowed sites were still blocked | tests/BlockerKitSmoke/main.swift:2109 |
| 7.190 | 2026-12-09 | 14fb7669 | mac | Pages stayed blank for 2-4 s when their A/B testing script was blocked | BlockerKitSmoke/main.swift:1386,1698-1739 |
| 7.195 | 2026-12-09 | bc8e8bc9 | mac | Unsubscribe links broke and some tracking parameters stayed | BlockerKitSmoke/main.swift:1930-1945; LinkTrackingTests.swift |
| 7.196 | 2026-12-09 | bc8e8bc9 | mac | Site exceptions that name a request method stopped applying | `bc8e8bc9 exception-with-method` (seen failing without the fix) |
| 4.129 | 2026-12-11 | c599258e | mac | Opening a blocked address did nothing or closed the tab | `c599258e blocked-page` (seen failing without the fix) |
| 7.69 | 2026-12-11 | c599258e | mac | Links in a video description did nothing or closed their tab | duplicate: c599258e blocked-page same bug as 4.129 |
| 4.210 | 2026-12-15 | 494ffe23 | mac | Some advanced regex rules never ran | **not-a-bug**:  the removed prefilter was fuzzed against NSRegularExpression: 284,127 matching pattern/text pairs, none wrongly skipped; no failing input to test |
| 5.81 | 2026-12-19 | 06b8feef | both | A new profile, or one after a macOS update, blocked none of the biggest trackers for 15 s and more | Sources/Kite/Web/BlockerSelfTest.swift:394; Tests/BlockerKitSmoke/main.swift:2662 |
| 5.82 | 2026-12-19 | c3f45a2c | mac | Remove tracking from links did nothing with the ad blocker off, although its switch was on | Sources/Kite/Web/BlockerSelfTest.swift:213 |
| 6.54 | 2026-12-19 | 06b8feef | mac | On the very first launch pages were unprotected for about 14 s until the filter lists had compiled | Sources/Kite/Web/BlockerSelfTest.swift:394 |
| 7.219 | 2026-12-19 | 06b8feef | mac | At the first launch nothing was blocked until every list had compiled | BlockerSelfTest.swift:394-397 |
| 5.63 | 2026-12-21 | 62adfeb4 | mac | Turning the ad blocker off for a site in one profile erased the exceptions another profile had saved | Sources/Kite/Web/BlockerSelfTest.swift:485 |
| 5.93 | 2026-12-21 | 609f5dd8 | mac | In Chromium, ad blocking turned off could still block on the first page after Kite had stopped at the wrong moment | `609f5dd8 off-from-the-first-page` (seen failing without the fix (13 of 25 first pages changed); Chromium, two child launches) |
| 7.237 | 2026-12-21 | 62adfeb4 | mac | Turning the blocker off for a site in one profile undid another profile's choices | BlockerSelfTest.swift:484 (other-profile check) |
| 7.249 | 2026-12-21 | 62adfeb4 | mac | Hiding rules for name.* sites did not work in frames | `62adfeb4 wildcard-site-in-frame` (seen failing without the fix) |

## Agents

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.10 | 2026-11-29 | e9393900 | mac | A client without a session id was let into a shared, already approved session | Sources/Kite/Agent/AgentSecurityChecks.swift:281; scripts/agent-test.sh:882 |
| 1.104 | 2026-11-29 | 14529a94 | mac | Agents saw nothing inside cross-origin iframes and could not act there | scripts/agent-test.sh:660-675 |
| 1.105 | 2026-11-29 | 14529a94 | mac | CSS :hover menus and page focus did not work in headless windows | scripts/agent-test.sh:685-686 |
| 1.106 | 2026-11-29 | 14529a94 | mac | A permission request in a headless window waited forever | scripts/agent-test.sh:698-703 |
| 1.107 | 2026-11-29 | 14529a94 | mac | A stuck page made each agent call wait for its full timeout and could not be recovered | scripts/agent-test.sh:720-729 |
| 1.108 | 2026-11-29 | 14529a94 | mac | Agent calls waiting on a page that crashed waited until their timeout | `14529a94 crashed-page` (WebKit only. Guards that the call says the page crashed. The wait itself no longer reproduces with the fix out: WebKit and Chromium both end a crashed page's pending scripts themselves) |
| 1.109 | 2026-11-29 | 14529a94 | mac | Clicking by text missed unlabeled checkboxes and shadow DOM, or hit a partial match | `14529a94 click-by-text` (exact over partial, unlabeled checkbox, shadow DOM; both engines) |
| 1.11 | 2026-11-29 | e9393900 | mac | Approval prompts took the focus, defaulted to Allow and could be repeated without limit | `e9393900 approval-limits` (default button and three a minute. One prompt at a time is not covered: a background run answers each at once; needs a hook to hold one. Focus: see 6.70) |
| 1.110 | 2026-11-29 | 14529a94 | mac | An action that opened a JavaScript dialog was reported as failed | scripts/agent-test.sh:696 |
| 1.111 | 2026-11-29 | 14529a94 | mac | Agents were told the previous page's title | `14529a94 stale-title` (WebKit only: with the fix out Chromium still gives the right title) |
| 1.112 | 2026-11-29 | 14529a94 | mac | A full-page screenshot of a very tall page was shrunk until unreadable | scripts/agent-test.sh:717 |
| 1.117 | 2026-11-29 | deb708ae | mac | Agent clicks missed when hovering moved the layout | `deb708ae moving-target` |
| 1.118 | 2026-11-29 | deb708ae | mac | A click that started a download waited for a page load until the timeout | `deb708ae click-download` (WebKit only; a page still loading and a download link) |
| 1.119 | 2026-11-29 | deb708ae | mac | evaluate_js failed when the script returned something that is not JSON | scripts/agent-test.sh:707 |
| 1.2 | 2026-11-29 | e9393900 | mac | An agent could open or script kite://, file: and about: pages | Sources/Kite/Agent/AgentSecurityChecks.swift:33; scripts/agent-test.sh:549-550 (navigate to file: and kite:// refused) |
| 1.26 | 2026-11-29 | e9393900 | mac | Agents could list the user's private downloads | `e9393900 users-private-downloads` |
| 1.5 | 2026-11-29 | e9393900 | mac | Agent download and bookmarks_add accepted non-web URLs | `e9393900 non-web-addresses` |
| 1.6 | 2026-11-29 | e9393900 | mac | A huge, infinite or NaN number in a tool call could crash Kite | `e9393900 huge-numbers` (with the fix out the process traps (Double to Int)) |
| 1.7 | 2026-11-29 | e9393900 | mac | Malformed HTTP to the agent server (bad or conflicting Content-Length, bad chunks, oversized body) was misparsed or unbounded | Sources/Kite/Agent/AgentSecurityChecks.swift:324-339 |
| 1.8 | 2026-11-29 | e9393900 | mac | Idle or half-open connections kept the agent server busy and locked agents out | Sources/Kite/Agent/AgentSecurityChecks.swift:330 and :374; scripts/agent-test.sh:865 |
| 1.9 | 2026-11-29 | e9393900 | mac | A port preference near 65535 overflowed when the next ports were tried (crash) | `e9393900 last-port` (with the fix out the process traps) |
| 1.139 | 2026-11-30 | 3476610f | mac | upload_file froze the browser while macOS asked about a protected folder | `3476610f upload-check-stall` (main-thread stall measured while 20,000 missing paths are checked) |
| 1.147 | 2026-11-30 | d199831c | mac | The setup command shown added Kite to one project only, so it was missing elsewhere | `d199831c setup-scope` |
| 2.21 | 2026-12-01 | bc0447b1 | mac | A local program without the token could make Kite buffer 16 MB per connection (~1 GB) | Sources/Kite/Agent/AgentSecurityChecks.swift:322; scripts/agent-test.sh:855 |
| 2.22 | 2026-12-01 | bc0447b1 | mac | Idle or unauthorized connections could use up all 64 slots and lock real agents out | Sources/Kite/Agent/AgentSecurityChecks.swift:330; scripts/agent-test.sh:865 |
| 2.23 | 2026-12-01 | bc0447b1 | mac | The stdio bridge sent the access token to whatever program held the port in a stale agent.json | scripts/agent-test.sh:1002, 1003, 1004, 1011 |
| 2.25 | 2026-12-01 | bc0447b1 | mac | After fill_saved_login an agent could run scripts again once the page did pushState or a #fragment navigation | Sources/Kite/Agent/AgentSecurityChecks.swift:199; scripts/agent-test.sh:634, 638 |
| 2.26 | 2026-12-01 | bc0447b1 | mac | fill_saved_login filled a page where an agent script had already run and could be listening | Sources/Kite/Agent/AgentSecurityChecks.swift:204; scripts/agent-test.sh:626 |
| 2.27 | 2026-12-01 | bc0447b1 | mac | In release builds -KiteBackground let any program skip agent approval, and password test hooks were present | scripts/agent-test.sh:1020, 1055, 1059, 1066 |
| 2.28 | 2026-12-01 | bc0447b1 | mac | A permission prompt could be accepted by a click already on its way when it appeared | **untestable**:  AgentApproval.present answers a background run before it disables and arms the buttons; needs a hook after that point, or a prompt on a real display |
| 2.29 | 2026-12-01 | bc0447b1 | mac | An agent's name could close the prompt's quotation marks or add lines and fake its text | Sources/Kite/Agent/AgentSecurityChecks.swift:65 |
| 2.30 | 2026-12-01 | bc0447b1 | mac | Text from web pages reached agents without any note that it is untrusted | scripts/agent-test.sh:877, 879; Sources/Kite/Agent/AgentSecurityChecks.swift:67 |
| 7.100 | 2026-12-01 | a211d1a2 | mac | A second agent's first navigate landed in another agent's tab | AgentTabsSelfTest.swift:296,384-387 |
| 7.128 | 2026-12-01 | bc0447b1 | mac | Agents could read a saved password after filling it (scripts, state change of the page) | AgentSecurityChecks.swift:196-208 |
| 7.129 | 2026-12-01 | bc0447b1 | mac | A client could spoof its name in the approval prompt with odd characters | AgentSecurityChecks.swift:65 |
| 2.56 | 2026-12-02 | 97efd5bc a142cf50 | mac | An agent's key press the page ignored (Cmd-W, T, Q, Z) acted on the user's Kite through the menu bar | Sources/Kite/Model/UndoSelfTest.swift:670, 671, 692 |
| 7.137 | 2026-12-02 | 97efd5bc | mac | Keys an agent pressed that the page ignored reached the menu bar and could close tabs | UndoSelfTest.swift:670 |
| 2.116 | 2026-12-03 | d6ab12a6 | mac | An agent's invisible window could take the user's keys | Sources/Kite/UI/Shared/FocusSelfTest.swift:675, 677, 680 |
| 6.18 | 2026-12-03 | 343e8a6b | mac | A "Log in" link from another app (Cursor) went to Kite but no window or tab appeared | `343e8a6b link-to-users-kite` (starts a second invisible Kite; WebKit run only (not engine code)) |
| 7.138 | 2026-12-03 | cffa04a1 | mac | Pages of agents that had stopped kept running at full rate | AgentTabsSelfTest.swift:309-311 |
| 7.90 | 2026-12-03 | d6ab12a6 | mac | An agent's off-screen window could take the user's keyboard | FocusSelfTest.swift:677-680 |
| 3.134 | 2026-12-04 | b5d84686 | mac | An agent could set a cookie for a site other than the given address | `b5d84686 cookie-domain` |
| 3.139 | 2026-12-04 | b5d84686 | mac | An emulated location could be applied to or removed from the wrong tab after a tab closed | `b5d84686 location-script-kept` (asserts closed tabs' location scripts are dropped (20 kept with the fix out); the address reuse itself depends on the allocator) |
| 3.140 | 2026-12-04 | b5d84686 | mac | A large file upload by an agent froze Kite or read far past the 50 MB limit | `b5d84686 upload-limit` (1 GB sparse file, peak memory; the main-thread half is 3476610f upload-check-stall's kind and not measured here) |
| 3.141 | 2026-12-04 | b5d84686 | mac | Agents could change automatic updates, beta updates and password settings | `b5d84686 protected-settings` |
| 3.142 | 2026-12-04 | b5d84686 | mac | Approval prompts could name the wrong agent when two worked at once | **untestable**:  AgentApproval.confirm returns true before it builds the prompt in every background run (AppDelegate.testSkipsPrompts), so the text never exists; needs a hook in confirm/present that hands over the NSAlert |
| 3.143 | 2026-12-04 | b5d84686 | mac | get_cookies / delete_cookies with a wrong tab id silently used the normal profile's cookies | `b5d84686 cookies-unknown-tab` (get_cookies fails without the fix; delete_cookies is checked too) |
| 3.144 | 2026-12-04 | b5d84686 | mac | A web page's log messages could be recorded from Kite's own pages for agents | `b5d84686 own-page-logs` (WebKit only) |
| 3.107 | 2026-12-06 | 07f4020f | mac | wait_for_load networkidle always timed out after a page's XHR send() threw | Sources/Kite/Agent/AgentTabsSelfTest.swift:224 |
| 6.70 | 2026-12-06 | d12373ff | mac | Kite running in the background for agents or tests stole the keyboard and switched the user's Space | `d12373ff background-activation` (the fix was taken out as "gate never asked" with AppKit's activation call also left out, so the proof could not take the user's focus) |
| 7.155 | 2026-12-06 | 07f4020f | mac | wait_for_load networkidle never finished after an XHR that failed to send | AgentTabsSelfTest.swift:224 |
| 3.15 | 2026-12-07 | 63761a26 | mac | An agent inventing MCP session ids made Kite's session table grow without limit | `63761a26 session-table` |
| 3.16 | 2026-12-07 | 63761a26 | mac | A web page could crash Kite by posting a huge pending count to the agent network log | `63761a26 log-overflow` (WebKit only; with the fix out the process traps) |
| 3.17 | 2026-12-07 | 63761a26 | mac | An agent script could run in a kite:// page or local file if the tab navigated back between the access check and the script | `63761a26 own-pages-guard` (WebKit only; runs the guarded script on kite://about, not the navigation race itself) |
| 3.18 | 2026-12-07 | 63761a26 | mac | Page titles and addresses in list_tabs, history_search, bookmarks_list, wait_for and reading_list reached agents without the untrusted-data note | `63761a26 untrusted-note` (all five tools, through the hub) |
| 3.19 | 2026-12-07 | 63761a26 | mac | An agent's first navigate opened a tab not credited to that agent, so its next call used another tab | Sources/Kite/Agent/AgentTabsSelfTest.swift:321-323 |
| 3.20 | 2026-12-07 | 63761a26 | mac | A confirm() in one of the user's own tabs could be accepted silently by an agent's auto-accept | Sources/Kite/Agent/AgentUserTabChecks.swift:80, :85, :140, :150 |
| 3.133 | 2026-12-08 | 8f0bf5d2 | mac | Ungrouping an agent's group put its tabs into the user's saved session | `8f0bf5d2 ungroup-agent-group` |
| 3.203 | 2026-12-08 | c2446b9a | mac | After Stop, the rest of an agent's batch and running tool call went on | `c2446b9a stop-ends-batch` |
| 3.205 | 2026-12-08 | c2446b9a | mac | wait_for state=detached succeeded for an element that was only hidden | `c2446b9a detached-hidden` |
| 3.206 | 2026-12-08 | c2446b9a | mac | Downloads an agent started from its private tab had an id it couldn't use | `c2446b9a private-download-id` (WebKit only. In Chromium the id is accepted but a private download never finishes today (present-day finding, see the report): run the same case with engine .any to see it) |
| 3.207 | 2026-12-08 | c2446b9a | mac | set_cookie refused today's expiry timestamps and made session cookies without saying so | `c2446b9a cookie-expiry` |
| 7.163 | 2026-12-08 | c2446b9a | mac | Agent snapshots showed a password once the page revealed it | `c2446b9a revealed-password` |
| 7.165 | 2026-12-08 | c2446b9a | mac | Stop did not stop the rest of a running batch | duplicate: c2446b9a stop-ends-batch row 3.203 |
| 7.167 | 2026-12-08 | c2446b9a | mac | fill_saved_login filled on a site with a bypassed certificate error | `c2446b9a login-bypassed-certificate` |
| 7.181 | 2026-12-08 | c2446b9a | mac | wait_for detached matched hidden elements still on the page | duplicate: c2446b9a detached-hidden row 3.205 |
| 7.182 | 2026-12-08 | c2446b9a | mac | set_cookie refused today's expiry times | duplicate: c2446b9a cookie-expiry row 3.207 |
| 7.183 | 2026-12-08 | c2446b9a | mac | Private downloads started by an agent got no usable id | duplicate: c2446b9a private-download-id row 3.206 |
| 4.150 | 2026-12-14 | 6d1d1d77 | mac | A malformed tab id made a tool act on the current tab | Sources/Kite/Agent/AgentSecurityChecks.swift:53,55 |
| 4.151 | 2026-12-14 | 6d1d1d77 | mac | A stopped session could go on calling tools | Sources/Kite/Agent/AgentSecurityChecks.swift:60 (start of a call; not mid-call) |
| 4.152 | 2026-12-14 | 6d1d1d77 | mac | Evicted sessions stayed usable | Sources/Kite/Agent/AgentSecurityChecks.swift:385 |
| 4.153 | 2026-12-14 | 6d1d1d77 | mac | Stop or disable during connection or approval still granted access | `6d1d1d77 off-during-connection` (covers switching the API off while a request arrives. NOT covered: Stop while an approval prompt is open and then Allow; a background run always answers Don't Allow (AgentApproval.present), it needs a hook there to hold and allow a prompt) |
| 4.154 | 2026-12-14 | 6d1d1d77 | mac | A failed token save left the old token valid without saying so | `6d1d1d77 token-save-failure` |
| 4.155 | 2026-12-14 | 6d1d1d77 | mac | Switching the agent API off while it started left the server running | `6d1d1d77 off-while-starting` (ports 23831-23839 occupied so that the start takes a while) |
| 4.156 | 2026-12-14 | 6d1d1d77 | mac | history_delete reported success when it failed | `6d1d1d77 history-delete-failure` (a trigger in the throwaway History.sqlite makes deletes fail) |
| 4.157 | 2026-12-14 | 6d1d1d77 | mac | Agents could change the password sync setting | Sources/Kite/Agent/AgentSecurityChecks.swift:11 |
| 4.158 | 2026-12-14 | 6d1d1d77 | mac | Agent tabs the user pinned or grouped were lost on restart | Sources/Kite/Agent/AgentTabsSelfTest.swift:91,96 |
| 5.6 | 2026-12-16 | 3a12feca | mac | One busy agent kept every page any agent had ever used loaded and running, and the last page of an agent's off-screen window never slept | Sources/Kite/Agent/AgentTabsSelfTest.swift:250; Sources/Kite/Agent/AgentTabsSelfTest.swift:261 |
| 6.52 | 2026-12-16 | 3a12feca | mac | One busy agent kept every page any agent had used loaded and running; the last page of each agent window never slept | Sources/Kite/Agent/AgentTabsSelfTest.swift:250,261 and the process exit after it |
| 7.201 | 2026-12-16 | 3a12feca | mac | One busy agent kept every other agent's pages awake | AgentTabsSelfTest.swift:250-265 |
| 5.31 | 2026-12-18 | ed8419d2 | mac | An agent's duplicate_tab opened the copy as the user's front tab | Sources/Kite/Agent/AgentUserTabChecks.swift:200; Sources/Kite/Agent/AgentUserTabChecks.swift:201 |
| 5.32 | 2026-12-18 | ed8419d2 | mac | An agent's reopen_tab put the closed page in front of the user | Sources/Kite/Agent/AgentUserTabChecks.swift:203 |
| 5.33 | 2026-12-18 | 3f6e7b72 | mac | A dialog in the user's own tab was answered automatically or by an agent that only read the tab | Sources/Kite/Agent/AgentUserTabChecks.swift:80; Sources/Kite/Agent/AgentUserTabChecks.swift:114 |
| 5.34 | 2026-12-18 | 3f6e7b72 | mac | A sign-in or permission question in the user's tab went to an agent instead of to the user | Sources/Kite/Agent/AgentUserTabChecks.swift:140 |
| 5.35 | 2026-12-18 | 3f6e7b72 | mac | A user's tab an agent had once touched stayed marked as agent-controlled, and what it logged later reached the agent | Sources/Kite/Agent/AgentUserTabChecks.swift:164; Sources/Kite/Agent/AgentUserTabChecks.swift:169 |
| 7.202 | 2026-12-18 | ec948e5c | mac | What one of Kite's own pages printed could reach an agent's console log | AgentUserTabChecks.swift:169 and SecuritySelfTest.swift:125-129 |
| 7.203 | 2026-12-18 | 3f6e7b72 | mac | An agent could answer dialogs in the user's own tab after touching it once | AgentUserTabChecks.swift:80-172 |
| 7.204 | 2026-12-18 | ed8419d2 | mac | duplicate_tab and reopen_tab changed the tab in front of the user | AgentUserTabChecks.swift:200-208 |
| 5.41 | 2026-12-19 | 7183f12f | mac | With Kite covered by other windows on a busy Mac each agent step froze Kite for seconds | Sources/Kite/Agent/AgentTabsSelfTest.swift:206 |
| 5.42 | 2026-12-19 | 7183f12f | mac | A full-page screenshot by an agent froze the window while the picture was compressed | Sources/Kite/Agent/AgentTabsSelfTest.swift:190 |
| 5.39 | 2026-12-21 | 62adfeb4 | mac | A mailto: or other app link clicked in an agent's hidden window blocked every later such link, also the user's | Sources/Kite/Agent/AgentSecurityChecks.swift:142 |
| 7.225 | 2026-12-21 | 62adfeb4 | mac | get_html could show a saved password a page mirrors into its markup, and selectors could guess it | AgentSecurityChecks.swift:158-170 |
| 7.226 | 2026-12-21 | 62adfeb4 | mac | An unseen "open in app" question in an agent's window blocked the user's own links to other apps | AgentSecurityChecks.swift:142 |
| 5.44 | 2026-12-25 | 21fb0d60 | mac | Headless: the first new_tab answered with a window description instead of the tab | scripts/headless-test.sh:133 |

## Dark mode

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 4.133 | 2026-12-14 | fefa830a | mac | Controls flashed light during transitions and updates | **feature removed** force-dark rewritten (Resources/Pages/website-dark.js); Sources/Kite/Web/WebsiteDarkSelfTest.swift:246,372 cover it |
| 4.134 | 2026-12-14 | fefa830a | mac | Chart outlines and guides were invisible | **feature removed** replaced by the filter-based version, tested in Sources/Kite/Web/WebsiteDarkSelfTest.swift |
| 4.144 | 2026-12-14 | 81377f97 | mac | Black buttons, icons, muted text and placeholders were illegible | **feature removed** rewritten; Sources/Kite/Web/WebsiteDarkSelfTest.swift:343-355 |
| 4.201 | 2026-12-15 | b6d531ad | mac | Buttons gained borders and light corner masks | **feature removed** rewritten; Sources/Kite/Web/WebsiteDarkSelfTest.swift:269-271,355 |
| 4.204 | 2026-12-15 | 3b39d79c | mac | Light borders, wrong chart colours and pseudo-element fades | **feature removed** rewritten; fades Sources/Kite/Web/WebsiteDarkSelfTest.swift:269-270 |
| 7.59 | 2026-12-15 | b6d531ad | mac | Force dark mode drew white outlines and masks | **feature removed** replaced by engine recoloring in fa731290; borders covered at WebsiteDarkSelfTest.swift:351 |
| 7.60 | 2026-12-15 | 3b39d79c | mac | Force dark mode gave wrong borders and chart colors | **feature removed** replaced in fa731290; svg page part at WebsiteDarkSelfTest.swift:91 |
| 5.15 | 2026-12-17 | 1c36cfdf | mac | The website dark mode script made pages much slower (Speedometer regression) | **feature removed** script replaced by engine-side recoloring in fa731290 (website-dark.css, WebsiteDarkMode.swift) |
| 6.71 | 2026-12-17 | 1c36cfdf | mac | With Force dark mode on, busy pages ran at about half speed (the owner's Speedometer 17.9); dark mode was the suspect, never proven as the only cause | `1c36cfdf thousands-of-items` (seen failing with the pacing of looks taken out (100 looks instead of a few); 1c36cfdf itself was later rewritten) |
| 5.25 | 2026-12-18 | 7cb507d0 | mac | Force Dark Mode left the rest of a page light when a ::before rule had a comma inside :is() | **feature removed** website-dark.js walk replaced by engine recoloring in fa731290; its checks were removed with it |
| 5.26 | 2026-12-18 | 7cb507d0 | mac | Force Dark Mode never finished on pages that keep changing | **feature removed** same script, replaced in fa731290 |
| 5.27 | 2026-12-18 | 7cb507d0 | mac | Force Dark Mode flashed light on load | **feature removed** same script, replaced in fa731290; the new one has its own check that no light frame shows (WebsiteDarkSelfTest 'never shows a light frame') |
| 7.53 | 2026-12-18 | 7cb507d0 | mac | Force dark mode looked horrible: pages converted only halfway | **feature removed** the walking script is gone, replaced by engine recoloring in fa731290; present behaviour covered by WebsiteDarkSelfTest.swift:246,338-372 |
| 5.28 | 2026-12-19 | 540c290c | mac | Force Dark Mode walked a page a second time whenever a style sheet reported its load | **feature removed** same script, replaced in fa731290 |
| 5.29 | 2026-12-19 | 540c290c | mac | In Force Dark Mode a field's placeholder faded from light and laid the field out in every frame | **feature removed** same script, replaced in fa731290 |
| 5.30 | 2026-12-19 | 540c290c | mac | In Force Dark Mode most elements changed in a burst stayed light or kept stale colors | **feature removed** same script, replaced in fa731290 |
| 5.131 | 2026-12-21 | 9a9a497b | mac | Forced dark mode: a light picture behind a headline made the lightened headline unreadable, also for pictures that load late | `9a9a497b picture-behind-headline` (seen failing without the fix) |
| 5.132 | 2026-12-21 | 9a9a497b | mac | Forced dark mode in Chromium left black SVG logos black on dark | Sources/Kite/Web/WebsiteDarkSelfTest.swift:357 |
| 7.18 | 2026-12-21 | fa731290 | mac | Force dark mode was inconsistent: some elements dark, others left light, colors odd | WebsiteDarkSelfTest.swift:338-372 |
| 7.19 | 2026-12-21 | 9a9a497b | mac | Forced dark: headlines on pictures unreadable, late pictures and black logos wrong | WebsiteDarkSelfTest.swift:274,355-357 |
| 5.133 | 2026-12-22 | 92ce373d | mac | Forced dark mode restyled each page twice while loading | `92ce373d styled-twice` (seen failing without the fix) |
| 5.134 | 2026-12-22 | cdf4da75 | mac | Forced dark mode kept examining busy pages, also at every click made by the page itself | `cdf4da75 busy-page` (seen failing without the fix (pacing and page clicks each)) |
| 5.135 | 2026-12-22 | ab608e51 | mac | Forced dark mode: glowing shadows went away and came back again and again | Sources/Kite/Web/WebsiteDarkSelfTest.swift:240 |
| 7.20 | 2026-12-22 | ab608e51 | mac | Forced dark: a hidden shadow came back | `ab608e51 shadow-back` (seen failing without the fix) |
| 7.21 | 2026-12-22 | d3175e7a | mac | Colorful sidebar stayed light next to a page Kite had darkened | ArcGlassSelfTest.swift:671-677 |
| 5.136 | 2026-12-25 | 96927478 | mac | Forced dark mode in Chromium left sites and blocks that ask for color-scheme only light bright | Sources/Kite/Web/WebsiteDarkSelfTest.swift:265; Sources/Kite/Web/WebsiteDarkSelfTest.swift:268 |
| 5.137 | 2026-12-25 | 96927478 | mac | Forced dark mode in Chromium: small white fades at row ends glowed | Sources/Kite/Web/WebsiteDarkSelfTest.swift:269; Sources/Kite/Web/WebsiteDarkSelfTest.swift:270 |
| 5.138 | 2026-12-25 | 96927478 | mac | Forced dark mode in Chromium: white text on yellow buttons and light pictures was unreadable | Sources/Kite/Web/WebsiteDarkSelfTest.swift:273; Sources/Kite/Web/WebsiteDarkSelfTest.swift:274 |
| 7.6 | 2026-12-25 | 96927478 | mac | Force dark mode in Chromium left sites that ask to stay light, white fades and light spots | WebsiteDarkSelfTest.swift:265-274 |

## Full screen

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.131 | 2026-11-29 | 3a4a2eb9 | mac | Cmd-L, Cmd-F and Cmd-K did nothing visible while a page was full screen | `3a4a2eb9 command-bar-from-full-screen` (Cmd-K; Cmd-L and Cmd-F are in ShortcutSelfTest) |
| 1.90 | 2026-11-29 | cdcf24a4 | mac | Full-screen video went into a separate window outside the browser, losing the tab and shortcuts | Sources/Kite/Web/PageFullscreenSelfTest.swift:142-161; Sources/Kite/App/ShortcutSelfTest.swift:1484-1512 |
| 2.5 | 2026-11-30 | a9034fb3 | mac | Entering or leaving video full screen showed the page layout stretched, then up to four re-layouts (YouTube) | **feature removed** Kite's emulated API was replaced by WebKit's native fullscreen (_webViewDidEnterFullscreen) plus PageFullscreenStage; the visible result is guarded frame by frame at Sources/Kite/Web/PageFullscreenSelfTest.swift:158 |
| 7.93 | 2026-11-30 | 12728934 | mac | F was slow, with a macOS Space animation | `b4377541 video-at-once` (F shows the live picture with 0 ms hold; also asserts no native full-screen style or request, but only the hold/live-picture checks were seen failing. No wall-clock limit) |
| 7.96 | 2026-11-30 | a9034fb3 | mac | Entering and leaving full screen showed intermediate layouts | PageFullscreenSelfTest.swift:148-159 |
| 2.38 | 2026-12-01 | f1d9493e | mac | Entering or leaving full screen on YouTube showed stale and intermediate layouts for 0.2-0.5 s and an empty page area | Sources/Kite/Web/PageFullscreenSelfTest.swift:158, 219, 226 (raster geometry of every frame) |
| 7.97 | 2026-12-01 | f1d9493e | mac | Four page layouts over about 400 ms when leaving full screen | PageFullscreenSelfTest.swift:158,226 |
| 2.51 | 2026-12-02 | ea6d17ee | mac | A playing video was black for ~0.3-0.5 s when entering and leaving full screen | Sources/Kite/Web/PageFullscreenSelfTest.swift:219, 226, 232, 261 |
| 2.52 | 2026-12-02 | ea6d17ee d3d3e772 | mac | Full screen video sat off-centre | Sources/Kite/Web/PageFullscreenSelfTest.swift:148, 347. The first commit used the whole screen including the camera strip; today the picture is centred in the area below it (Sources/Kite/Web/PageFullscreenSelfTest.swift:150) |
| 2.54 | 2026-12-02 | 82109eb0 | mac | ~150 ms of black when a click reached the page without a pointerdown (trackpad button held) | **feature removed** Entering now uses native fullscreen and looks the video up at fullscreenchange. The mousedown/click fallback no longer exists (PageFullscreen.swift:1284 listens to pointerdown only), which now affects only the remembered inline geometry for leaving |
| 2.55 | 2026-12-02 | 82109eb0 | mac | A shifted or half transparent picture of the page could be shown when leaving full screen during a Space swipe | **feature removed** Window snapshots as leaving cover were replaced by the live video mirror (PageFullscreenStage) |
| 6.10 | 2026-12-02 | d3d3e772 | mac | The page container or split pane resized a web view that fullscreen had already moved to another parent, so the video was displaced | `a76cb81c split-pane-keeps-off` (page area and split pane) |
| 6.8 | 2026-12-02 | ea6d17ee | mac | F for fullscreen was not instant: old layout, intermediate layouts and a black video showed for up to 0.5 s | Sources/Kite/Web/PageFullscreenSelfTest.swift:142,158,219,226 (hosted video layer geometry on every transaction) |
| 6.9 | 2026-12-02 | ea6d17ee | mac | A video in fullscreen was sometimes not centered vertically | Sources/Kite/Web/PageFullscreenSelfTest.swift:148,347,355,361,365,369 |
| 7.91 | 2026-12-02 | ea6d17ee | mac | Video was black for about 300 ms entering and 400-500 ms leaving full screen | PageFullscreenSelfTest.swift:219-232,261-282 |
| 7.92 | 2026-12-02 | d3d3e772 | mac | Full-screen video was not vertically centred on a notched Mac | PageFullscreenSelfTest.swift:347,355 |
| 2.114 | 2026-12-03 | d6ab12a6 | mac | Entering full screen put the focus into the site's search box | Sources/Kite/UI/Shared/FocusSelfTest.swift:334, 550 |
| 3.90 | 2026-12-03 | 03df3f3d | mac | Entering page fullscreen switched windows before the page was drawn full size (wrong geometry, flash) | Sources/Kite/Web/PageFullscreenSelfTest.swift:150, :158, :219 |
| 3.91 | 2026-12-03 | 54d3826e | mac | Pressing F twice quickly, or before the video's size settled, lost fullscreen or left wrong geometry | Sources/Kite/Web/PageFullscreenSelfTest.swift:289, :395 |
| 3.92 | 2026-12-03 | b4377541 | mac | Page fullscreen entered and left with a visible delay and gap on playing video | `b4377541 video-at-once` |
| 6.13 | 2026-12-03 | 03df3f3d | mac | Netflix (and at times YouTube) in fullscreen sat low on the screen instead of in the middle | Sources/Kite/Web/PageFullscreenSelfTest.swift:148,150,158,355,361,365 |
| 6.14 | 2026-12-03 | 54d3826e | mac | After leaving fullscreen with F, half of the video was grey for about a second | Sources/Kite/Web/PageFullscreenSelfTest.swift:158,226,261,279,282 |
| 7.88 | 2026-12-03 | d6ab12a6 | mac | Entering page full screen moved the focus into the site's search box | FocusSelfTest.swift:334,547-556 |
| 7.94 | 2026-12-03 | 03df3f3d | mac | A streaming site's full-screen video sat too low | `03df3f3d laid-out-before-shown` (a script-sized player on a loopback page stands in for the DRM player) |
| 7.95 | 2026-12-03 | 54d3826e | mac | Leaving full screen showed a half-grey video | PageFullscreenSelfTest.swift:226,261-282 |
| 3.118 | 2026-12-07 | d12373ff | mac | An agent's hidden window could go full screen, taking a Space of the user's screen | `d12373ff agent-window-full-screen` |
| 4.65 | 2026-12-08 | c1dda1a5 | mac | Frames dropped during full-screen video | `c1dda1a5 no-idle-work` (tab compaction guard; the preload and snapshot guards are not covered) |
| 7.57 | 2026-12-13 | 84faa8fc | mac | On a Mac with a wide camera notch the Horizontal tab strip lay under the camera | SettingsSelfTest.swift:201-205 |
| 4.138 | 2026-12-14 | fefa830a | mac | Revealing the menu bar in edge-to-edge full screen fought macOS | **feature removed** replaced by the latch in daf5a4b5, Sources/Kite/App/SettingsSelfTest.swift:1247-1263 |
| 4.142 | 2026-12-14 | daf5a4b5 | mac | Edge-to-edge full screen stayed on the desktop Space | Sources/Kite/App/SettingsSelfTest.swift:1240-1245 |
| 4.143 | 2026-12-14 | daf5a4b5 | mac | Menu bar and Dock couldn't be revealed, or flickered | Sources/Kite/App/SettingsSelfTest.swift:1247-1263 (state machine only) |
| 7.55 | 2026-12-14 | fefa830a | mac | In edge-to-edge full screen the menu bar came down with a lag | `fefa830a menu-bar-lag` (the edge decision answers at the first look; the timing on screen needs a real display) |
| 7.56 | 2026-12-14 | daf5a4b5 | mac | A 33 pt black strip covered the top of the page in edge-to-edge full screen | `daf5a4b5 black-strip-on-top` (both layouts) |
| 4.200 | 2026-12-15 | b6d531ad | mac | Full-screen video ran under the notch or was clipped | Sources/Kite/Web/PageFullscreenSelfTest.swift:355-370 |
| 4.205 | 2026-12-15 | 3b39d79c | mac | A black menu-bar strip showed while swiping to the full-screen Space | Sources/Kite/App/SettingsSelfTest.swift:1306 |
| 7.58 | 2026-12-15 | b6d531ad | mac | Video in full screen from edge-to-edge mode was clipped by the safe area | PageFullscreenSelfTest.swift:352-364 |
| 7.64 | 2026-12-15 | 3b39d79c | mac | Leaving edge-to-edge full screen's Space showed a wrong switch animation | `3b39d79c space-switch-level` (the level decision only; the animation itself needs a real Space switch) |
| 5.12 | 2026-12-17 | 1d5c7e57 | mac | In edge-to-edge full screen the picture froze while sound went on, when hovering the menu bar or when a notification came | `1d5c7e57 picture-freezes` (flag on a real tab page: Space switch, tab switch, finish) |
| 5.14 | 2026-12-17 | 1c36cfdf | mac | Leaving fullscreen with F was visibly slower than with Esc | Sources/Kite/Web/PageFullscreenSelfTest.swift:280 |
| 5.16 | 2026-12-17 | 02bd267d | mac | F showed the bare video without the site's controls for players that size the video by script, letterbox it or dock the control bar | Sources/Kite/Web/PageFullscreenSelfTest.swift:443; Sources/Kite/Web/PageFullscreenSelfTest.swift:459 |
| 5.17 | 2026-12-17 | 02bd267d | mac | On a site with its own F shortcut that does not call preventDefault, Kite's F raced it and could put another element in fullscreen | Sources/Kite/Web/PageFullscreenSelfTest.swift:479 |
| 7.224 | 2026-12-17 | 02bd267d | mac | Custom player controls vanished in full screen, only the bare video showed | PageFullscreenSelfTest.swift:440-459 |
| 7.49 | 2026-12-17 | 1d5c7e57 | mac | In edge-to-edge full screen, moving the mouse to the menu bar froze page and video while sound went on | SettingsSelfTest.swift:1315 and the suppress/restore check after it |
| 5.18 | 2026-12-18 | e04e7a9e | mac | The macOS screenshot thumbnail stayed hidden behind edge-to-edge full screen and full-screen video, unless it was dragged (second fix f7cb3619) | **untestable**:  full-screen video part: PageFullscreen.updatePresentation returns early in background runs and ScreenshotThumbnail.showing is private; needs a hook for each. SettingsSelfTest covers the edge full screen decision and the detection |
| 5.24 | 2026-12-18 | e04e7a9e | mac | In edge-to-edge full screen Kite covered Chrome's passkey sheet | Sources/Kite/Passkeys/PasskeySelfTest.swift:211; Sources/Kite/App/SettingsSelfTest.swift:1306 |
| 7.47 | 2026-12-18 | e04e7a9e | mac | macOS screenshot thumbnail stayed hidden in edge-to-edge full screen | SettingsSelfTest.swift:1301-1304 |
| 7.48 | 2026-12-18 | f7cb3619 | mac | After the first fix the thumbnail still did not show unless it was dragged | SettingsSelfTest.swift:1309-1313 |
| 5.100 | 2026-12-21 | 1631f661 | mac | Element fullscreen in Chromium was refused, or put the whole Kite window with its sidebar in full screen | Sources/Kite/Engine/ChromiumParitySelfTest.swift:450; Sources/Kite/Engine/ChromiumParitySelfTest.swift:474 |
| 5.120 | 2026-12-21 | 53bcf130 | mac | F did not work, or ignored the setting, in players embedded after the page had loaded in Chromium | Sources/Kite/Engine/ChromiumParitySelfTest.swift:427; Sources/Kite/Engine/ChromiumParitySelfTest.swift:414 |
| 5.152 | 2026-12-21 | ac3156fa | mac | F did not leave fullscreen in embedded players or when a text field behind the video had the focus | Sources/Kite/Web/PageFullscreenSelfTest.swift:513; Sources/Kite/Web/PageFullscreenSelfTest.swift:538 |
| 5.153 | 2026-12-21 | ac3156fa | mac | Leaving with F put some sites straight back in fullscreen | Sources/Kite/Web/PageFullscreenSelfTest.swift:562 |
| 5.154 | 2026-12-21 | ac3156fa | mac | Holding F down went in and out of fullscreen | `ac3156fa held-f` (site with its own F; on a plain video the bug did not show without the fix) |
| 5.155 | 2026-12-21 | ac3156fa | mac | A busy page was thrown out of fullscreen when it took longer than 0.45 s | `ac3156fa busy-page-keeps-screen` |
| 5.156 | 2026-12-21 | ac3156fa | mac | A fullscreen canvas game lost its F key to Kite's shortcut | Sources/Kite/Web/PageFullscreenSelfTest.swift:576 |
| 7.245 | 2026-12-21 | 62adfeb4 | mac | A click on a video inside a web component was not found for full screen | `62adfeb4 video-in-component` |
| 7.25 | 2026-12-21 | ac3156fa | mac | F did not enter or leave full screen on most sites in Chromium (embedded players, busy pages, hidden fields) | ChromiumParitySelfTest.swift:386-404; PageFullscreenSelfTest.swift:511-576 |

## Import and first start

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.60 | 2026-11-29 | f5e3fc4c | mac | A bookmark file with a folder cycle or very deep nesting recursed until the import crashed | `f5e3fc4c endless-bookmark-folders` (crashes without the fix) |
| 1.143 | 2026-11-30 | 7ac8f266 | mac | The import-only window did not work | Sources/Kite/Features/Onboarding/OnboardingSelfTest.swift:621-627 |
| 1.144 | 2026-11-30 | 7ac8f266 | mac | The default-browser step showed an old answer after the user had changed it | **feature removed** Setup has no default-browser step now (Sources/Kite/Features/Onboarding/OnboardingSelfTest.swift:260 lists the steps) |
| 1.145 | 2026-11-30 | 7ac8f266 | mac | The welcome took the focus from another app at first launch | **untestable**:  Onboarding only activates Kite when AppDelegate.isBackground is false: the check needs a run without -KiteBackground, which can take the user's focus. Seam it would need: a recorder for the activation request in OnboardingOverlay.present. App/RealLaunchProbe.swift:255 still expects an activation and contradicts the fix |
| 1.146 | 2026-11-30 | d199831c | mac | The agent setup command in the welcome broke in the middle of words | **feature removed** Setup now copies a short prompt (AgentGuide.setupPrompt) and shows no command |
| 6.72 | 2026-12-01 | a211d1a2 | mac | The import card on the new tab page was squeezed in a 500 pt wide window | covered: OnboardingSelfTest importEntryPoints: "new-tab import card at 500 pt" seen failing with the 448 pt inset put back |
| 7.99 | 2026-12-01 | a211d1a2 | mac | Setup showed a banded gradient, an off-centre icon and small print | **feature removed** replaced by the valley welcome (a06d67ed); centring covered at OnboardingSelfTest.swift:272 |
| 3.157 | 2026-12-04 | b5d84686 | mac | A damaged browser storage file crashed the import | `b5d84686 damaged-storage-file` (crashes without the fix) |
| 3.158 | 2026-12-04 | b5d84686 | mac | A damaged Safari cookie file crashed the import | **not-a-bug**:  the parser from before b5d84686 was put back and gave no cookies and no crash for 14 kinds of damage; all its reads were bounds-checked already, so no case can fail without the fix |
| 3.159 | 2026-12-04 | b5d84686 | mac | A damaged zoom value imported from Chrome gave an infinite page zoom | `b5d84686 damaged-zoom` |
| 7.103 | 2026-12-06 | f5f7308d | mac | On opening Kite only the setup showed, frozen; the app did not respond | OnboardingSelfTest.swift:290 |
| 7.104 | 2026-12-06 | f5f7308d | mac | Closing the setup page quit Kite | OnboardingSelfTest.swift:311-314 |
| 3.29 | 2026-12-07 | 63761a26 | mac | Imported site data could be written into another site's localStorage, or skip a site, after one origin timed out | `63761a26 import-storage-after-a-timeout` |
| 6.25 | 2026-12-07 | cf8a0c6d | mac | Kite could not be kept as the default browser: setting it did not work and the choice was lost with the new bundle id | `cf8a0c6d default-browser-asked-again-once` (the system's own question can't be tested) |
| 3.123 | 2026-12-08 | e1cd4dcd | mac | Bookmarks of a signed-in Chrome weren't imported | Sources/Kite/Features/Import/ImportSelfTest.swift:507, :511 |
| 3.124 | 2026-12-08 | e1cd4dcd | mac | A Chrome profile with only encrypted bookmarks failed without a useful explanation | Sources/Kite/Features/Import/ImportSelfTest.swift:518 |
| 3.125 | 2026-12-08 | e1cd4dcd | mac | When macOS blocks access to another browser's data the import told the user to quit that browser | Sources/Kite/Features/Import/ImportSelfTest.swift:526-528; Sources/Kite/Features/Onboarding/OnboardingSelfTest.swift:650-655 |
| 3.126 | 2026-12-08 | e1cd4dcd | mac | Imported bookmarks had blank icons until first visited | Sources/Kite/Features/Import/ImportSelfTest.swift:560 |
| 3.215 | 2026-12-08 | c2446b9a | mac | Site data of one account could be imported over a different signed-in account in Kite | `c2446b9a other-account-keeps-its-data` |
| 3.216 | 2026-12-08 | c2446b9a | mac | Passwords the Keychain refused were reported as imported | `c2446b9a refused-passwords-are-not-counted` |
| 3.217 | 2026-12-08 | c2446b9a | mac | With a login in both Chrome's profile and account store, the older password could win | `c2446b9a newest-password-of-one-browser` |
| 3.218 | 2026-12-08 | c2446b9a | mac | A damaged history time from another browser crashed the import | `c2446b9a damaged-history-time` (fails because the damaged times are kept; the crash itself did not come back in the case) |
| 3.219 | 2026-12-08 | c2446b9a | mac | Imported HTML bookmarks with & in the address opened broken links | `c2446b9a html-bookmark-ampersand` |
| 3.229 | 2026-12-08 | c2446b9a | mac | The import's rows in setup never updated | `c2446b9a import-rows-update` |
| 6.26 | 2026-12-08 | e1cd4dcd | mac | Bookmarks were not imported from Chrome 158 for a signed-in user | Sources/Kite/Features/Import/ImportSelfTest.swift:507,511,518,572 |
| 6.27 | 2026-12-08 | e1cd4dcd | mac | On macOS 27 an import from Chrome/Edge failed without saying why | Sources/Kite/Features/Import/ImportSelfTest.swift:526,528 |
| 7.169 | 2026-12-08 | c2446b9a | mac | Import mixed local storage of one account with cookies of another | duplicate: 3.215 |
| 7.171 | 2026-12-08 | c2446b9a | mac | Import counted passwords the Keychain had refused as added | duplicate: 3.216 |
| 7.178 | 2026-12-08 | c2446b9a | mac | An older duplicate password of a Chromium browser won over the newer | duplicate: 3.217 |
| 7.180 | 2026-12-08 | c2446b9a | mac | Imported bookmark addresses kept HTML escapes | duplicate: 3.219 |
| 7.185 | 2026-12-08 | c2446b9a | mac | Import rows in setup did not update | OnboardingSelfTest.swift:459-461 |
| 5.64 | 2026-12-21 | 62adfeb4 | mac | Import could take Chrome's v11 ciphertext for a plain password or cookie | Sources/Kite/Features/Import/ImportSelfTest.swift:572 |
| 5.86 | 2026-12-21 | a545abcc | mac | Opera 103 and later profiles were listed twice in the import | `a545abcc opera-profile-once` |
| 7.238 | 2026-12-21 | 62adfeb4 | mac | Encrypted v11 values of Chrome were taken as plain text | ImportSelfTest.swift:570-572 |

## Keyboard and focus

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.113 | 2026-11-29 | 4ee4d997 | mac | The address bar's focus ring was cut to half its width | `4ee4d997 focus-ring-whole` (rendered pixels outside the bar) |
| 1.122 | 2026-11-29 | 0bd5b2a0 | mac | In the Safari layout the address text moved when editing began, and the field looked focused in background windows | **feature removed** The Safari layout was removed |
| 1.126 | 2026-11-29 | 3a4a2eb9 | mac | Back, Forward and Stop from the menu could be answered by WKWebView instead of Kite | `3a4a2eb9 back-goes-to-kite` (both engines) |
| 1.127 | 2026-11-29 | 3a4a2eb9 | mac | Many shortcuts did nothing or something else on non-US keyboards (Hungarian) | Sources/Kite/App/ShortcutSelfTest.swift:1608 |
| 1.128 | 2026-11-29 | 3a4a2eb9 | mac | Shortcuts did nothing with no window or a non-browser window in front, and Cmd-W closed the wrong one | Sources/Kite/App/ShortcutSelfTest.swift:1744-1778 |
| 1.129 | 2026-11-29 | 3a4a2eb9 | mac | A page could swallow browser shortcuts such as Cmd-T and Cmd-W | Sources/Kite/App/ShortcutSelfTest.swift:1253-1287; Sources/Kite/App/PerfSelfTest.swift:460 |
| 1.133 | 2026-11-29 | 66428ea8 | mac | Ctrl-Tab did not switch tabs while a page had the focus (or only after seconds) | Sources/Kite/App/PerfSelfTest.swift:466-467; Sources/Kite/App/ShortcutSelfTest.swift:902 and :1220 |
| 1.35 | 2026-11-29 | 3e99f4f2 | mac | Cmd-S (Toggle Sidebar) did nothing: the menu item was disabled | Sources/Kite/App/ShortcutSelfTest.swift:1065 |
| 1.47 | 2026-11-29 | f5e3fc4c | mac | Arc shortcuts did not work on other keyboard layouts | Sources/Kite/App/ShortcutSelfTest.swift:1608 (layout tests) |
| 1.48 | 2026-11-29 | f5e3fc4c | mac | Cmd-W closed the tab behind a Peek, or the whole split, instead of the pane in front | Sources/Kite/UI/Shared/ParitySelfTest.swift:314 and :333; Sources/Kite/App/ShortcutSelfTest.swift:1438 and :1462 |
| 1.49 | 2026-11-29 | f5e3fc4c | mac | Page commands (reload, zoom, find) acted on the tab behind the Peek | Sources/Kite/UI/Arc/ArcSelfTest.swift:511; Sources/Kite/App/ShortcutSelfTest.swift:1457 |
| 1.63 | 2026-11-29 | f5e3fc4c | mac | The Ctrl-Tab switcher stayed open when the window or app lost focus while Ctrl was held | **untestable**:  TabSwitcher.present ignores lost focus when AppDelegate.isBackground; needs a test switch there or an active, on-screen Kite |
| 1.64 | 2026-11-29 | f5e3fc4c | mac | Cmd-= did not zoom in (only Cmd-Shift-=) | Sources/Kite/App/ShortcutSelfTest.swift:912 |
| 1.75 | 2026-11-29 | 15a251a5 | mac | Address autocomplete was applied again after later results, and Return could open something other than what was shown | Sources/Kite/UI/Brave/BraveSelfTest.swift:356-401 |
| 1.76 | 2026-11-29 | 15a251a5 | mac | Autocomplete broke text typed with an input method (marked text) | Sources/Kite/UI/Brave/BraveSelfTest.swift:428 (address bar only) |
| 1.77 | 2026-11-29 | 15a251a5 | mac | The suggestions dropdown stayed on screen when the window lost focus | Sources/Kite/UI/Brave/BraveSelfTest.swift:435 |
| 1.98 | 2026-11-29 | a8600ebd | mac | A window made from a tab focused the address bar and selected its URL | Sources/Kite/UI/Brave/BraveSelfTest.swift:943 |
| 1.141 | 2026-11-30 | cbbf3049 | mac | No shortcut worked in a normal launch (no Cmd-T, Cmd-W, Cmd-Q) | Sources/Kite/App/RealLaunchProbe.swift:103-112; Sources/Kite/App/PerfSelfTest.swift:426 |
| 7.101 | 2026-11-30 | cbbf3049 | mac | No keyboard shortcut worked in the installed app | PerfSelfTest.swift:426 |
| 2.37 | 2026-12-01 | d2d1d7a5 03fb0fa6 | mac | Clicking the address put a caret in it instead of selecting the URL, also for the click that brings the window back | Sources/Kite/UI/Brave/BraveSelfTest.swift:326, 330, 336 |
| 6.4 | 2026-12-01 | d2d1d7a5 | mac | A click on the address did not select the whole URL (Horizontal); it had to be reported again a day later | Sources/Kite/UI/Brave/BraveSelfTest.swift:326,330,336 (and FocusSelfTest.swift:729) |
| 2.61 | 2026-12-02 | d3d3e772 | mac | After returning to Kite's Space keys did nothing until a click | Sources/Kite/UI/Shared/FocusSelfTest.swift:302, 320, 366 (space switch route) |
| 2.111 | 2026-12-03 | d6ab12a6 | mac | Keys did nothing until a click after returning to Kite by Cmd-Tab, Dock, wake, unlock, display change or closing a window | Sources/Kite/UI/Shared/FocusSelfTest.swift:302, 320, 341, 366, 666 |
| 2.112 | 2026-12-03 | d6ab12a6 | mac | After clicking a tab or the empty sidebar, keys went to the tab strip instead of the page | Sources/Kite/UI/Shared/FocusSelfTest.swift:382, 387, 397 |
| 2.113 | 2026-12-03 | d6ab12a6 | mac | Keys were lost after switching to a tab that was still painting | Sources/Kite/UI/Shared/FocusSelfTest.swift:414 |
| 2.73 | 2026-12-03 | fcebbcc4 | mac | Pressing Esc in a page that ignored it opened the Task Manager | `fcebbcc4 esc-opens-task-manager` |
| 2.98 | 2026-12-03 | d9c248d7 | ios | Cmd-F did nothing on a hardware keyboard | iOS/KiteTests/WebFeatureTests.swift:463 |
| 6.11 | 2026-12-03 | d6ab12a6 | mac | After swiping to Kite's Space (from another app), Space or typing did nothing until the page was clicked (YouTube, Netflix, Google Docs) | Sources/Kite/UI/Shared/FocusSelfTest.swift:211,302,320,341,366,368 (104 of its checks failed on the unfixed code) |
| 6.12 | 2026-12-03 | d6ab12a6 | mac | A click on an inactive Kite window only activated it: a second click was needed to act | Sources/Kite/UI/Shared/FocusSelfTest.swift:699,703,711,717,729 |
| 7.139 | 2026-12-03 | fcebbcc4 | mac | Esc opened the Task Manager | duplicate: fcebbcc4 esc-opens-task-manager same bug as 2.73 |
| 7.85 | 2026-12-03 | d6ab12a6 | mac | After switching Space or app an extra click was needed before keys reached the page | FocusSelfTest.swift:302-341,625 |
| 7.86 | 2026-12-03 | d6ab12a6 | mac | Clicking a tab left the keys in the tab strip | FocusSelfTest.swift:382-397 |
| 7.87 | 2026-12-03 | d6ab12a6 | mac | Keys were lost on a tab still painting | FocusSelfTest.swift:414 |
| 7.89 | 2026-12-03 | d6ab12a6 | mac | The first click on an inactive Kite window did nothing | FocusSelfTest.swift:699-719 |
| 3.94 | 2026-12-06 | f5f7308d | mac | Esc didn't close the command bar when the page or a menu took the key | Sources/Kite/UI/Shared/ParitySelfTest.swift:375, :379; Sources/Kite/App/ShortcutSelfTest.swift:974 |
| 3.43 | 2026-12-07 | 63761a26 | mac | Down arrow in the address bar selected suggestions below the visible rows and Return opened one the user couldn't see | `63761a26 suggestion-below-popup` |
| 3.131 | 2026-12-08 | 8f0bf5d2 | mac | The first click in an inactive window did nothing on some controls (New Tab row, Clear, find bar, restore bar, toolbar, bookmarks bar) | `8f0bf5d2 first-click-counts` |
| 4.19 | 2026-12-08 | f1ee0afa | ios | Address bar showed the tail of a long data: address | iOS/KiteTests/SecurityReviewTests.swift:24,36 |
| 4.24 | 2026-12-08 | e4fb87b3 | ios | Find on Page vanished when folding | `RegressionPadChromeTests.testFindOnPageComesBackAfterAFold` |
| 4.9 | 2026-12-08 | a4f772dd | ios | Rotating the device lost a half-typed address | iOS/KiteUITests/PhoneUITests.swift:244; iOS/KiteTests/PhoneChromeTests.swift:90 |
| 7.184 | 2026-12-08 | c2446b9a | mac | Enter cancelled a dialog instead of confirming | `c2446b9a enter-confirms-dialog` |
| 4.95 | 2026-12-09 | 51f1151b | ios | A field in a sheet or alert lost focus when folding | iOS/KiteTests/PhoneChromeTests.swift:158 |
| 4.96 | 2026-12-09 | 51f1151b | ios | Unlocking private tabs didn't give the keyboard back to the window | `RegressionPrivateLockTests.testUnlockingGivesTheKeyboardBack` |
| 4.145 | 2026-12-14 | 81377f97 | mac | Late suggestions moved Return away from the row picked by keyboard | Sources/Kite/UI/Brave/BraveSelfTest.swift:366 |
| 4.213 | 2026-12-16 | 364373a5 | mac | Hovering a suggestion changed what Return opens | Sources/Kite/UI/Brave/BraveSelfTest.swift:400-402 |
| 4.214 | 2026-12-16 | 364373a5 | mac | Pasting or deleting triggered inline completion | Sources/Kite/UI/Brave/BraveSelfTest.swift:413-417 |
| 4.215 | 2026-12-16 | 364373a5 | mac | History rows were hidden or out of order in suggestions | `364373a5 history-row-of-open-tab` |
| 5.121 | 2026-12-21 | 53bcf130 | mac | Keys did not reach a Chromium page until it was clicked | `53bcf130 keys-reach-chromium-page` (Chromium only) |
| 5.157 | 2026-12-25 | be425779 | mac | After a swipe to a full-screen Kite the keys still went to the previous app | Sources/Kite/UI/Shared/FocusSelfTest.swift:625; Sources/Kite/UI/Shared/FocusSelfTest.swift:574 |
| 5.158 | 2026-12-25 | be425779 | mac | A key press was lost when the window, not the page, had the focus | Sources/Kite/UI/Shared/FocusSelfTest.swift:597 |
| 5.159 | 2026-12-25 | a40607e5 | mac | In Chromium every key after F went nowhere until a click | Sources/Kite/Engine/ChromiumParitySelfTest.swift:453 |
| 7.3 | 2026-12-25 | be425779 | mac | After swiping back to a full-screen Kite, F, Space and arrows did nothing until a click | FocusSelfTest.swift:625 |

## Logins and engine sync

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 3.54 | 2026-12-03 | 6ad7f19f | both | Restarting Kite signed the other devices out: session cookies dropped by the restart were sent as sign-outs | tests/LoginSyncSmoke/main.swift:288 |
| 3.55 | 2026-12-03 | 74a36e93 | both | Opening a site on a device that hadn't synced yet signed the other devices out | tests/LoginSyncSmoke/main.swift:300-301, :318 |
| 3.56 | 2026-12-03 | 74a36e93 | both | A site that refused a synced sign-in would sign the originating device out | tests/LoginSyncSmoke/main.swift:241-242, :309; Sources/Kite/Features/LoginSyncSelfTest.swift:396 |
| 3.57 | 2026-12-03 | 74a36e93 | both | A running Kite never got another device's later changes through iCloud | **no automatic test** Sources/Kite/Features/LoginSyncSelfTest.swift:204 and :210 cover it, but only in a build signed for iCloud with a real account |
| 3.58 | 2026-12-03 | 74a36e93 | both | SameSite=None was lost on synced cookies | Sources/Kite/Features/LoginSyncSelfTest.swift:302 |
| 7.152 | 2026-12-03 | 74a36e93 | mac | Opening a site on a device that had not synced signed the other devices out | LoginSyncSelfTest.swift:391-399; LoginSyncSmoke/main.swift |
| 3.196 | 2026-12-04 | b5d84686 | both | Synced storage failed for sites on an explicit default port or with an item named __proto__ | `b5d84686 storage-names-and-ports`; iOS: duplicate: 3.196 in gap-credentials.tsv code shared with the Mac, no iOS part of its own; tested there: b5d84686 storage-names-and-ports |
| 3.197 | 2026-12-04 | b5d84686 | both | Two storage reads at once could run in the same helper page and mix sites | `b5d84686 overlapping-storage-reads` (without the fix the reads never finish: fails as "no result"); iOS: duplicate: 3.197 in gap-credentials.tsv code shared with the Mac, no iOS part of its own; tested there: b5d84686 overlapping-storage-reads without the fix the reads never finish: fails as "no result" |
| 3.198 | 2026-12-04 | b5d84686 | mac | Deleting a site's cookies in a private window was treated as a local clean-up of the normal profile | `b5d84686 private-clean-up` |
| 3.30 | 2026-12-07 | 63761a26 | both | Login sync could read or write one site's localStorage as another's after a load timed out | `63761a26 storage-read-after-a-timeout` (Mac/kit side); iOS: duplicate: 3.30 in gap-credentials.tsv code shared with the Mac, no iOS part of its own; tested there: 63761a26 storage-read-after-a-timeout Mac/kit side |
| 3.38 | 2026-12-07 | 63761a26 | both | After signing out, a reload put old session storage back into the tab (preloaded page) | Sources/Kite/Predict/ModifierClickSelfTest.swift:186 |
| 3.213 | 2026-12-08 | c2446b9a | both | A failed iCloud record read lost the change, or a later save replaced data this device never saw | **untestable**:  CloudKitTransport talks to a CKDatabase it makes itself from CKContainer: needs a signed copy with iCloud and an account. Seam it would need: an injectable database (or the three calls fetch changes / fetch records / modify behind a protocol) in Sources/LoginSyncKit/CloudKitTransport.swift; iOS: **untestable**: 3.213 in gap-credentials.tsv code shared with the Mac, no iOS part of its own; untestable there: CloudKitTransport talks to a CKDatabase it makes itself from CKContainer: needs a signed copy with iCloud and an account. Seam it would need: an injectable database (or the three calls fetch changes / fetch records / modify behind a protocol) in Sources/LoginSyncKit/CloudKitTransport.swift |
| 7.166 | 2026-12-08 | c2446b9a | mac | Login sync skipped records after a failed CloudKit read | **untestable**:  same as 3.213: CloudKitTransport talks to a CKDatabase it makes itself from CKContainer: needs a signed copy with iCloud and an account. Seam it would need: an injectable database (or the three calls fetch changes / fetch records / modify behind a protocol) in Sources/LoginSyncKit/CloudKitTransport.swift |
| 7.173 | 2026-12-08 | c2446b9a | mac | Storage values meant to stay on this Mac were uploaded by login sync | `Tests/LoginSyncSmoke signInsAndLeftovers: "storage left from the replaced session stays on its device"` |
| 4.100 | 2026-12-09 | dc721dad | mac | Passkey sign-in failed on a page with a refresh tag | Sources/Kite/Passkeys/PasskeySelfTest.swift:197-203 |
| 4.105 | 2026-12-09 | 15dd125e | mac | Open tabs reloaded at each routine sign-in cookie refresh | `Tests/LoginSyncSmoke signInsAndLeftovers: "a refreshed cookie of a signed-in site isn't"` |
| 4.106 | 2026-12-09 | 15dd125e | mac | A sign-in reload interrupted playing media or full screen | `15dd125e media-is-not-interrupted` (playing media; full screen itself needs a visible window and is not checked) |
| 6.29 | 2026-12-09 | dc721dad | mac | Passkeys through Chrome failed on Apple ID ("the document changed") | Sources/Kite/Passkeys/PasskeySelfTest.swift:195,197,199,201,203 |
| 6.30 | 2026-12-09 | dc721dad | mac | Half of the time Chrome did not open for a passkey | `dc721dad helper-stays-warm` (also dc721dad helper-yields-to-the-default-browser for the other half) |
| 7.108 | 2026-12-09 | dc721dad | mac | Apple ID passkey sign-in through Chrome failed | PasskeySelfTest.swift:195-203 |
| 7.109 | 2026-12-09 | dc721dad | mac | Refused passkey requests gave no hint why | PasskeySelfTest.swift:152,159-160 |
| 7.110 | 2026-12-09 | dc721dad | mac | Every passkey click started Chrome from cold | duplicate: 6.30 one start for two requests is checked there |
| 7.72 | 2026-12-09 | 15dd125e | mac | Tabs reloaded by themselves right after loading (synced sites) | duplicate: 4.105, 4.106 |
| 4.161 | 2026-12-14 | 6d1d1d77 | mac | Renaming a profile switched its synced account; equal names shared one | Sources/Kite/App/SettingsSelfTest.swift:178,180 |
| 5.73 | 2026-12-18 | 58d6e46e | both | A crash could store CloudKit's change token before the engine's state, so changes were never fetched again | Sources/LoginSyncKit/StateFileChecks.swift:160 |
| 6.31 | 2026-12-18 | e04e7a9e | mac | Chrome was started for sites that only asked whether passkeys exist, and the helper lingered | Sources/Kite/Passkeys/PasskeySelfTest.swift:205,228,236,239,241 |
| 5.128 | 2026-12-21 | 53bcf130 | mac | A page taken over from a preload got its old session storage back at a reload, undoing a sign-out | Sources/Kite/Predict/ModifierClickSelfTest.swift:186 |
| 7.243 | 2026-12-21 | 62adfeb4 | mac | A site where a passkey had been used was not prepared at the next visit | PasskeySelfTest.swift:241 |
| 5.147 | 2026-12-25 | 4fa2ee4d | mac | Sites signed the user out after an engine switch or restart because one engine had lost a cookie | Sources/Kite/Engine/ChromiumLoginSelfTest.swift:382; Sources/Kite/Engine/ChromiumLoginSelfTest.swift:346 |
| 5.148 | 2026-12-25 | 4fa2ee4d | mac | Moving a tab to the other engine could replace its fresh sign-in with the other engine's old cookie | Sources/Kite/Engine/ChromiumLoginSelfTest.swift:399 |
| 5.149 | 2026-12-25 | 4fa2ee4d | mac | Sites that keep their sign-in in localStorage were signed out after an engine switch | Sources/Kite/Engine/ChromiumLoginSelfTest.swift:410; Sources/Kite/Engine/ChromiumLoginSelfTest.swift:413 |
| 7.7 | 2026-12-25 | 4fa2ee4d | mac | Switching the engine signed the owner out of sites | ChromiumLoginSelfTest.swift:399,410-417 |

## Media, sessions and pages

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.1 | 2026-11-28 | bbf2ccc2 | mac | The same page appeared many times in history, once per #fragment | `bbf2ccc2 history-fragments` |
| 1.103 | 2026-11-29 | 14529a94 | mac | Sites with HTTP basic/digest sign-in never asked for a password | scripts/agent-test.sh:678-682; Sources/Kite/Agent/AgentUserTabChecks.swift:140 |
| 1.132 | 2026-11-29 | b021bd4a | mac | Some menu items were enabled but did nothing | Sources/Kite/UI/Shared/ParitySelfTest.swift:212; Sources/Kite/App/ShortcutSelfTest.swift:615-634 |
| 1.27 | 2026-11-29 | e9393900 | mac | Closing the last window lost its tabs for the next launch | `e9393900 last-window-tabs` |
| 1.31 | 2026-11-29 | e9393900 | mac | A page that crashes at every load was reloaded forever | `e9393900 crash-loop` |
| 1.52 | 2026-11-29 | f5e3fc4c | mac | View Source froze on large pages | **present**: f5e3fc4c source-of-large-page the plain-text limit is fixed and tested; View Source still freezes on many-line pages below the 2 MB limit (8,000 lines / 176 KB: over 38 s, measured under heavy load). Failing case: docs/known-bugs/source-lines.swift.txt |
| 1.53 | 2026-11-29 | f5e3fc4c | mac | Opening the same profile twice ran two processes on the same data | `f5e3fc4c second-launch` (WebKit run only (heavy)) |
| 1.56 | 2026-11-29 | f5e3fc4c | mac | Reader mode could show the article of the page just left, or stay "active" after a failed load | `f5e3fc4c reader-left-page` |
| 1.61 | 2026-11-29 | f5e3fc4c | mac | A history visit was lost while another connection held the database | `f5e3fc4c history-locked` |
| 1.67 | 2026-11-29 | 15a251a5 | mac | Private downloads showed in normal windows and in the Dock progress | `15a251a5 private-dock-progress` |
| 1.89 | 2026-11-29 | 15a251a5 | mac | VoiceOver could not read or press panel rows, the bookmarks bar, tabs and the New Tab button | `15a251a5 voiceover` |
| 1.95 | 2026-11-29 | 22908418 | mac | Streaming sites could tell Kite from Safari (window.webkit present, different version, changed fullscreen functions) and refused or degraded playback | Sources/Kite/Web/MediaCompat.swift:241, :254-261 and :286-301 |
| 1.138 | 2026-11-30 | 3476610f | mac | The whole browser froze while macOS's Downloads-folder prompt was open | `3476610f downloads-folder-prompt` |
| 1.140 | 2026-11-30 | 3476610f | mac | Test runs saved downloads and PDFs into the user's real Downloads folder | `3476610f test-downloads-folder` |
| 1.148 | 2026-11-30 | ea8e14de | mac | Quitting with several windows restored only one at the next launch | Sources/Kite/App/RealLaunchProbe.swift:443-453 (second launch) |
| 2.15 | 2026-12-01 | 865eb57a | mac | A server could give a download a hidden name, a path or a direction-override name that hides the extension | Sources/Kite/Web/WebSecurityChecks.swift:462, 464, 466, 469 |
| 2.16 | 2026-12-01 | 865eb57a | mac | Downloaded files were not marked as coming from the web by Kite (no Gatekeeper origin) | Sources/Kite/Web/WebSecurityChecks.swift:277 (quarantine type and Kite as agent) |
| 2.50 | 2026-12-02 | 03fb0fa6 | mac | A session file Kite could not read was overwritten, losing the user's tabs | Sources/Kite/Model/AppSideSelfTest.swift:735, 754 |
| 2.60 | 2026-12-02 | 836047ec | mac | Script-driven motion stepped at 60 fps on a 120 Hz display while scrolling ran at 120 | Sources/Kite/App/EngineSelfTest.swift:168, 175 |
| 2.63 | 2026-12-02 | 0803293c | mac | Blank page for 120-155 ms between pages and a white flash in dark mode | Sources/Kite/App/PerfSelfTest.swift:200-203, 214-216 (that a cover is up until paint; its dark colour is not checked) |
| 6.6 | 2026-12-02 | 61753d23 | mac | A site with an invalid certificate showed only an error with Try again: no way to continue to it | `61753d23 certificate-bypass` |
| 6.7 | 2026-12-02 | 03fb0fa6 | mac | After a quit, shutdown or restart the previous tabs could not be brought back in one click | Sources/Kite/App/SettingsSelfTest.swift:686,688,690,697; Model/AppSideSelfTest.swift:580,581,755 |
| 2.101 | 2026-12-03 | 42b79a7b | ios | The strip behind the status bar had the app's colour, not the page's, or a stale one after navigation | **present**: testStatusBarStripHasThePagesBackground (docs/known-bugs/ios.swift.txt) a page without a theme-color still gets the app's own colour: Tab.swift:156 makes the web view non-opaque, and then underPageBackgroundColor answers the view's backgroundColor. The theme-color half is tested: RegressionPhoneChromeTests.testStatusBarStripHasThePagesColour |
| 2.102 | 2026-12-03 | 42b79a7b | ios | The Reader button did not appear when Reader became available | **feature removed** Reader moved from the iPhone bar into the page menu, which is built when opened |
| 2.103 | 2026-12-03 | 42b79a7b | ios | The start page showed old favorites after a bookmark change | `RegressionSettingsTests.testTheStartPageFollowsItsFavorites` |
| 2.104 | 2026-12-03 | 42b79a7b | ios | Tapping the page menu or reload button in the address bar also started editing the address | `RegressionPhoneChromeTests.testTapsOnThePillsButtonsDoNotEdit` |
| 2.106 | 2026-12-03 | c74a73e3 | ios | The software keyboard slid up under every menu (iOS 27) | `RegressionPhoneChromeTests.testTheBrowserAsFirstResponderIsNotEditable` (asserts the answer iOS asks for (isEditable), not the keyboard sliding up) |
| 2.107 | 2026-12-03 | c74a73e3 | ios | The Reader and page menu buttons in the iPhone address bar looked the same | **feature removed** The iPhone bar has no Reader button any more |
| 2.70 | 2026-12-03 | 30781a96 | mac | An on-screen run with its own data folder forgot cookies and sign-ins at every launch | `30781a96 own-data-folder` |
| 2.80 | 2026-12-03 | ae3b50a3 | ios | Kite's link menu and its camera/microphone choices never ran: WebKit did not call the methods | iOS/KiteTests/WebFeatureTests.swift:434-438 |
| 2.81 | 2026-12-03 | 74067d75 | ios | The history list still showed entries after Clear History | iOS/KiteUITests/LibraryScreenshotTests.swift:114 |
| 2.82 | 2026-12-03 | 74067d75 | ios | The Clear History sheet was too short to show its button | iOS/KiteUITests/LibraryScreenshotTests.swift:113 taps the button |
| 2.83 | 2026-12-03 | 74067d75 | ios | Two Done buttons while editing the library | `RegressionSettingsTests.testOneDoneButtonWhileEditingTheLibrary` |
| 2.84 | 2026-12-03 | 51ad53aa | ios | The collapsed address bar cut off the site name | `RegressionPhoneChromeTests.testCollapsedPillShowsTheWholeSite` |
| 2.85 | 2026-12-03 | 51ad53aa | ios | The address bar's placeholder was cut off and a reload button showed on an empty tab | `RegressionPhoneChromeTests.testBlankPillShrinksItsPlaceholderAndHidesReload` |
| 2.88 | 2026-12-03 | 216ef271 42b79a7b | ios | The top of a page slid under the bars when the tab bar appeared or an iPad window went compact and back | `RegressionPadChromeTests.testTopOfThePageStaysVisibleWhenTheTabBarAppears, testTopOfThePageStaysVisibleAcrossAChromeSwitch` (fails with this fix and the settling of 4.1 both out: 4.1 alone covers for it in places) |
| 2.89 | 2026-12-03 | 38e3e34e | ios | Site icons in the iPad suggestions were not scaled to their tile | `RegressionPadChromeTests.testSuggestionIconsFitTheirTile` |
| 2.90 | 2026-12-03 | ade29ea4 | ios | Blank page before the first paint when opening or restoring a page | `RegressionSnapshotTests.testTheStartPageStaysUntilTheFirstPaint, testARestoredTabShowsItsPictureUntilTheFirstPaint` |
| 2.94 | 2026-12-03 | d9c248d7 | ios | Desktop websites sent a user agent unlike Safari's, so sites could serve the wrong page | iOS/KiteTests/WebFeatureTests.swift:79, 81 |
| 2.95 | 2026-12-03 | d9c248d7 | ios | The offline page could reload in a loop when the network already looked up | `RegressionPageTests.testTheOfflinePageDoesNotReloadWhileTheNetworkLooksUp` |
| 2.96 | 2026-12-03 | d9c248d7 | ios | The address on an error page turned into a tappable link | **present**: testTheAddressOnAnErrorPageIsNotALink (docs/known-bugs/ios.swift.txt) x-apple-data-detectors="false" does not stop WebKit: the address is still a link, and so is the site name in the message above it (iOS/Kite/Web/ErrorPages.swift:142) |
| 2.97 | 2026-12-03 | d9c248d7 | ios | The permission sheet had the wrong height and toast labels collapsed to several lines | `RegressionPageTests.testThePermissionSheetIsAsTallAsItsContent, testAToastIsOneLine` |
| 2.99 | 2026-12-03 | 42b79a7b | ios | The bottom bar grew by its own inset after rotation and covered toasts | iOS/KiteUITests/PhoneUITests.swift:210-215, 239 |
| 3.64 | 2026-12-03 | b7248ba4 | mac | A tab woken ahead of time was written to history and counted as used though nobody opened it | Sources/Kite/Predict/PreloadSelfTest.swift:805-806, :815 |
| 7.107 | 2026-12-03 | 343e8a6b | mac | Links opened from other apps vanished: macOS gave them to a hidden test copy of Kite | `343e8a6b link-to-user` |
| 3.148 | 2026-12-04 | b5d84686 | mac | Bookmark and reading-list edits in the last second before quitting were lost | `b5d84686 edits-before-quit` |
| 3.150 | 2026-12-04 | b5d84686 | mac | Bookmarks, reading list, permissions and session saves could finish out of order, leaving an older file | `b5d84686 save-order` (WebKit run only (heavy)) |
| 3.152 | 2026-12-04 | b5d84686 | mac | View Source sent expired cookies and cookies of a similarly named path | `b5d84686 source-cookies` (cookie path only; the expired-cookie part is not tested) |
| 3.153 | 2026-12-04 | b5d84686 | mac | View Source of a FIFO or device file hung | `b5d84686 source-of-fifo` |
| 3.161 | 2026-12-04 | b5d84686 | mac | A stored default could make Kite open in another profile | `b5d84686 stored-profile` |
| 3.163 | 2026-12-04 | b5d84686 | mac | Buttons inside an article changed the reader's own settings | `b5d84686 reader-buttons` |
| 3.164 | 2026-12-04 | b5d84686 | mac | Page titles with control or right-to-left characters, or a leading dot, gave misleading or hidden saved files | `b5d84686 saved-page-name` |
| 3.167 | 2026-12-04 | b5d84686 | mac | The task manager could crash or shuffle rows when sorted descending with equal values | `b5d84686 task-order` (The shuffled rows, in the real table; the crash itself was not provoked) |
| 3.168 | 2026-12-04 | b5d84686 | mac | Dragging a bookmark folder into its own subfolder lost the folder or hung Kite | `b5d84686 folder-into-itself` |
| 3.171 | 2026-12-04 | b5d84686 | mac | The host www.com (and www.localhost) was shown without its www. part | `b5d84686 host-www` |
| 3.172 | 2026-12-04 | b5d84686 | mac | A shortened IPv6 address lost its real host | **not-a-bug**:  By reading, not run: for a bracketed IPv6 host the old and new elideHost build the same text (one label, same tail), so no test can tell them apart |
| 3.187 | 2026-12-04 | b5d84686 | mac | A restarted download could be matched with another window's download of the same address (private and normal mixed) | `b5d84686 restart-in-private` |
| 3.188 | 2026-12-04 | b5d84686 | mac | Starting a 21st download dropped the oldest from the list even while it was running | `b5d84686 list-of-20` |
| 3.101 | 2026-12-06 | b28621a5 | mac | A damaged Bookmarks.plist was overwritten with an empty tree, losing every bookmark | `b28621a5 damaged-bookmarks` (WebKit run only (heavy)) |
| 3.102 | 2026-12-06 | fd416d6e | mac | Closing the last user window while an agent's hidden window was open didn't save the session | `fd416d6e last-window-beside-agent` |
| 3.104 | 2026-12-06 | 2634739a | mac | A click in the downloads list acted on another download when a new one had started | Sources/Kite/Web/WebSecurityChecks.swift:286-291 |
| 3.105 | 2026-12-06 | a74eed27 | mac | Save Page As HTML garbled pages in Latin-1 or Shift_JIS | Sources/Kite/Web/WebSecurityChecks.swift:349 |
| 3.106 | 2026-12-06 | a74eed27 | mac | Save Page As HTML silently cut pages over 8 MB | `a74eed27 save-large-page` (WebKit run only (heavy)) |
| 3.96 | 2026-12-06 | f5f7308d | mac | A download of unknown size showed a stuck, nearly empty progress bar | `f5f7308d unknown-size` |
| 3.99 | 2026-12-06 | 7608a04e | mac | Closing a window lost its tabs' back/forward lists (next launch, Reopen, Undo Close Window) | Sources/Kite/Model/UndoSelfTest.swift:503 |
| 7.153 | 2026-12-06 | 2634739a | mac | A button on the downloads page acted on the wrong download when the list had changed | SettingsSelfTest downloadsChecks (removes the doomed one, keeps the other) |
| 7.154 | 2026-12-06 | a74eed27 | mac | Save Page as HTML re-encoded or cut the page | WebSecurityChecks.swift:349 |
| 7.160 | 2026-12-06 | 804be6de | mac | A tab muted while asleep played sound when woken; a speaker icon stayed on slept tabs | UndoSelfTest.swift:230-237 |
| 7.161 | 2026-12-06 | b28621a5 | mac | A damaged bookmarks file was overwritten and lost | AppSideSelfTest.swift:226-233 |
| 7.65 | 2026-12-06 | 7608a04e | mac | Tabs reopened after closing the window had lost their back/forward history | UndoSelfTest.swift:503 |
| 7.66 | 2026-12-06 | fd416d6e | mac | Open tabs were gone after closing the window while an agent window was open | duplicate: fd416d6e last-window-beside-agent same as 3.102 |
| 3.27 | 2026-12-07 | 63761a26 | mac | Several Kite profile processes each downloaded and installed the same update | **untestable**:  UpdaterController.start never runs in a background/test run. Seam needed: a function that says whether this profile process may check for updates |
| 3.32 | 2026-12-07 | 63761a26 | mac | A learned model over 512 KB was refused by the server and uploaded again every hour | **untestable**:  ImproveKite.endpoint is a fixed https address from Info.plist, so a test would use the network. Seam needed: a replaceable endpoint |
| 3.34 | 2026-12-07 | 63761a26 | mac | A page's video manifest or metadata with huge numbers crashed Kite (Int conversions and additions trapped) | `63761a26 hostile-hls, 63761a26 hostile-dash, 63761a26 hostile-estimate` (without the fix the test process crashes) |
| 3.47 | 2026-12-07 | 63761a26 | mac | When a link on a kite:// page became a download, the page's own buttons stopped working until reload | `63761a26 kite-page-download` |
| 3.49 | 2026-12-07 | 63761a26 | mac | A page's alert with megabytes of text froze every Kite window | `63761a26 huge-alert` |
| 3.50 | 2026-12-07 | 63761a26 | mac | Two downloads of the same name started together were written to the same file | `63761a26 same-name-together` |
| 7.106 | 2026-12-07 | d12373ff | mac | Video button took long to recognise a page's video and the picker's layout was broken | VideoDownloadSelfTest.swift:327,597-604; ChromiumMediaSelfTest.swift:281-289 |
| 3.132 | 2026-12-08 | 8f0bf5d2 | mac | A failed copy at launch deleted the previous session backup | `8f0bf5d2 failed-session-copy` |
| 3.208 | 2026-12-08 | c2446b9a | mac | Removing a running download from the list left it running, without quarantine and with its name reserved | `c2446b9a remove-running` |
| 3.224 | 2026-12-08 | c2446b9a | mac | Clear All in a window's downloads list also cleared private windows' records | `c2446b9a clear-all-private` |
| 4.1 | 2026-12-08 | 7a602128 | ios | iPad: a page loaded in a background tab starts under the toolbar and tab bar | `RegressionPadChromeTests.testPageLoadedInTheBackgroundStartsBelowTheBars` |
| 4.10 | 2026-12-08 | c9f41459 | ios | After folding, the tab overview no longer showed the current card | `RegressionOverviewTests.testTheCurrentCardStaysInViewAcrossAFold` |
| 4.11 | 2026-12-08 | c9f41459 | ios | Overview picture of the current page kept the pre-fold shape | `RegressionSnapshotTests.testAFoldTakesTheCurrentPagesPictureAgain` |
| 4.12 | 2026-12-08 | c9f41459 | ios | Overview's top buttons cut by the display edge when there is no status bar | `RegressionOverviewTests.testTopButtonsClearTheEdgeWithoutAStatusBar` |
| 4.13 | 2026-12-08 | c9f41459 | ios | Placeholder of an empty address pill was truncated | `RegressionPhoneChromeTests.testBlankPillUsesTheRoomOfTheHiddenReloadButton` |
| 4.14 | 2026-12-08 | c9f41459 | ios | The bottom bar's glass pieces melted into one another at rest | `RegressionPhoneChromeTests.testBarPiecesStaySeparateGlassAtRest` |
| 4.15 | 2026-12-08 | f1ee0afa | ios | Page stopped short of the right edge on the Duo's inner display | iOS/KiteUITests/DuoUITests.swift:56 (needs the unfolded Duo) |
| 4.18 | 2026-12-08 | f1ee0afa | ios | Suggestions panel ended in the middle of a row | iOS/KiteUITests/DuoUITests.swift:93 |
| 4.2 | 2026-12-08 | 7a602128 | ios | Suggestions unreadable over busy pages | `RegressionPadChromeTests.testSuggestionsPanelIsNearlyOpaque` |
| 4.20 | 2026-12-08 | f1ee0afa | ios | Failed page loads were stored as visits | iOS/KiteTests/WebFeatureTests.swift:237 |
| 4.21 | 2026-12-08 | f624b671 | ios | iPhone landscape: the scrolling suggestions list was cut mid-row | iOS/KiteUITests/DuoUITests.swift:93 (also runs in iPhone landscape) |
| 4.22 | 2026-12-08 | e4fb87b3 | ios | Crash (endless recursion) when unfolding during a tab swipe | iOS/KiteTests/PhoneChromeTests.swift:130 |
| 4.25 | 2026-12-08 | fd51aa7b | ios | A second fold during a chrome swap was ignored, leaving the wrong chrome | `RegressionPadChromeTests.testAFoldDuringAChromeSwapIsNotLost` |
| 4.29 | 2026-12-08 | d8cc076a | ios | iPad page menu listed Share although the Share button was visible | `RegressionPadChromeTests.testPageMenuListsShareOnlyWithoutTheButton` |
| 4.3 | 2026-12-08 | 58da5d4d | ios | iPad sidebar's first row was taller than the others | `RegressionPadChromeTests.testSidebarRowsHaveOneHeight` |
| 4.33 | 2026-12-08 | 5dcf1fc0 | ios | Downloads failed as soon as the app went to the background | iOS/KiteTests/DownloadsBackgroundTests.swift:9 |
| 4.58 | 2026-12-08 | b15ba114 | mac | A download from a new-tab link left a blank tab | Sources/Kite/Web/WebSecurityChecks.swift:327 |
| 4.59 | 2026-12-08 | b15ba114 | mac | Quick downloads showed nothing in the sidebar | `b15ba114 quick-download-card` |
| 4.8 | 2026-12-08 | 6a5ee977 | ios | Start page section titles out of line with the squares after rotation | iOS/KiteUITests/StartPageUITests.swift:46 |
| 4.82 | 2026-12-08 | 49b6acdc | ios | Endless alert loops locked the app | iOS/KiteTests/SecurityReviewTests.swift:229 |
| 7.114 | 2026-12-08 | 528466ad | mac | README and notices said filter lists update daily while the app checks hourly | **feature removed** not a behaviour; README.md:106 now says hourly |
| 7.170 | 2026-12-08 | c2446b9a | mac | A hostile DASH manifest could ask for endless segments | `c2446b9a dash-total` (WebKit run only (heavy)) |
| 7.174 | 2026-12-08 | c2446b9a | mac | Removing a running download left the transfer going and its name reserved | duplicate: c2446b9a remove-running same as 3.208 |
| 7.177 | 2026-12-08 | c2446b9a | mac | Clear All on the downloads page removed downloads of other windows | duplicate: c2446b9a clear-all-private same as 3.224 |
| 7.188 | 2026-12-08 | 8f0bf5d2 | mac | A failed copy deleted the previous Last Session backup | AppSideSelfTest.swift:702-719 |
| 4.124 | 2026-12-09 | 0ab4e299 | ios | Zoom corners didn't match the display's | iOS/KiteTests/PhoneUIUnitTests.swift:34 |
| 4.94 | 2026-12-09 | 51f1151b | ios | Bottom bar floated above a page's keyboard | `RegressionPhoneChromeTests.testBottomBarGoesUnderThePagesKeyboard` |
| 4.97 | 2026-12-09 | 51f1151b | ios | User agent version differed from Safari's | iOS/KiteUITests/WebFeatureUITests.swift:179 |
| 4.98 | 2026-12-09 | a9e62d45 | ios | Swiping the app away lost all tabs | iOS/KiteTests/SessionLeftoverTests.swift:25,53,68 |
| 4.99 | 2026-12-09 | a9e62d45 | ios | Nearly invisible bars took touches during the overview zoom | `RegressionOverviewTests.testFadedBarsTakeNoTouchesDuringTheZoom` |
| 6.38 | 2026-12-09 | 0ab4e299 | ios | In the tab overview a tab showed only a grey card with the Kite logo instead of its page | iOS/KiteTests/PerformanceTests.swift:222 testSnapshotReadableWhileItsFileIsWritten |
| 6.39 | 2026-12-09 | 0ab4e299 | ios | Tabs opened in the background or still loading had no picture in the tab overview either | `RegressionSnapshotTests.testAPaintedPageStillLoadingHasItsPicture` |
| 6.41 | 2026-12-09 | 05184c0e | ios | Settings could not be found in the iPhone app | iOS/KiteUITests/SettingsEntryUITests.swift:69,71,94 |
| 7.76 | 2026-12-09 | 0ab4e299 | ios | Tab overview showed a grey card instead of the page (snapshot lost when going to the background) | PerformanceTests.swift:222 |
| 7.77 | 2026-12-09 | 0ab4e299 | ios | Tab overview stayed grey for tabs left while loading or changed after the picture | `RegressionSnapshotTests.testAPaintedPageStillLoadingHasItsPicture, testThePageOnScreenIsPicturedAfterEachLoad` (same two causes as 4.123 and 4.125) |
| 7.78 | 2026-12-09 | 0ab4e299 | ios | Tab previews vanished when the phone ran low on storage | covered: SnapshotStoreTests.testSnapshotReadableWhileItsFileIsWritten fails with the pictures back in Caches |
| 7.79 | 2026-12-09 | 05184c0e | ios | Settings could not be reached: scrolled off the iPhone page menu, missing on iPad | SettingsEntryUITests.swift:63,83 |
| 7.192 | 2026-12-10 | 185b1361 | ios | The session was not saved while a page kept changing | SessionStoreTests.swift:162 |
| 4.160 | 2026-12-14 | 6d1d1d77 | mac | An unreadable autofill file was overwritten with an empty one | **untestable**:  AutofillStore has a private init and skips its file with -KitePasswordStore memory; without that it uses the real Keychain. Seam needed: an init taking a file URL and an in-memory key |
| 4.162 | 2026-12-14 | 6d1d1d77 | mac | An unreadable profile list was replaced by an empty one | `6d1d1d77 unreadable-profiles` |
| 4.163 | 2026-12-14 | 6d1d1d77 | mac | Deleting a profile that was just starting wiped it | Sources/Kite/App/SettingsSelfTest.swift:191 |
| 4.166 | 2026-12-14 | 6d1d1d77 | mac | A session saved after Back had the wrong history | Sources/Kite/Predict/PreloadSelfTest.swift:1050 |
| 4.175 | 2026-12-14 | 6d1d1d77 | mac | An unfinished download had its final name, and a name clash could overwrite a file | Sources/Kite/Web/WebSecurityChecks.swift:478; Sources/Kite/Web/DownloadPrintChecks.swift:192 |
| 4.176 | 2026-12-14 | 6d1d1d77 | mac | Resuming a paused download could act on another with the same address, or start twice | `6d1d1d77 resume-by-address` |
| 4.177 | 2026-12-14 | 6d1d1d77 | mac | Names with very long extensions were over the limit or empty | `6d1d1d77 long-extension` |
| 4.181 | 2026-12-14 | 6d1d1d77 | ios | A damaged or unreadable store was overwritten | `RegressionStoreTests.testADamagedStoreIsSetAsideNotOverwritten, testAnUnreadableStoreIsLeftAlone` |
| 4.186 | 2026-12-14 | 6d1d1d77 | ios | Partial files showed in Files, and expiry left a wrong state | `RegressionStoreTests.testAnUnfinishedDownloadIsNotInFilesAndPausesAtOnce` |
| 4.190 | 2026-12-14 | 904757c5 | mac | Video downloads hung on Intel Macs | **no automatic test** needs Intel hardware; scripts/build-video-tools.sh runs the helper with a 60 s limit |
| 7.113 | 2026-12-14 | 6d1d1d77 | mac | Profiles and private sessions were not kept fully apart (sign-in zone, deleting a starting profile) | SettingsSelfTest.swift profileIsolation (checks "profile names cannot share a sign-in zone" and the two deletion checks) |
| 4.209 | 2026-12-15 | c7c91d23 | mac | A bookmark with a one-letter host matched by its title text | Sources/Kite/Model/AppSideSelfTest.swift:986 |
| 4.211 | 2026-12-15 | bc3ccb75 | mac | Crash at launch when the session file's date was far in the future | `bc3ccb75 far-off-date` (uses a far-past date; the disk clamps far-future ones) |
| 4.221 | 2026-12-16 | 52aae25f | mac | A page opened by key or click ran at 60 fps on a 120 Hz display | Sources/Kite/App/EngineSelfTest.swift:195-207 |
| 5.5 | 2026-12-16 | d0a463c6 | mac | Save Video right after a page's load missed a player whose iframe address a script had just set | Sources/Kite/Features/Video/VideoDownloadSelfTest.swift:484 |
| 5.7 | 2026-12-16 | bbe914d5 | mac | The first video download after an install or update waited 13 to 22 s | `bbe914d5 one-ytdlp-program` (seen failing with a doctored copy of the test app) |
| 5.8 | 2026-12-16 | bbe914d5 | mac | A video's AC-3 sound could not be saved as .mka | `bbe914d5 ac3-to-mka` (seen failing with a doctored copy of the test app) |
| 7.197 | 2026-12-16 | d0a463c6 | mac | A video in an embedded player was missed when the player was still starting | VideoDownloadSelfTest.swift:571-585,679 |
| 5.68 | 2026-12-18 | 12f8eacd | mac | A damaged reading list or site permissions file was silently overwritten, losing its content | Sources/Kite/Model/AppSideSelfTest.swift:231 |
| 5.69 | 2026-12-18 | 12f8eacd | mac | A damaged history database stayed broken instead of being set aside | Sources/Kite/Model/AppSideSelfTest.swift:384; Sources/Kite/Model/AppSideSelfTest.swift:360 |
| 5.70 | 2026-12-18 | 12f8eacd | mac | Clearing the last hour of history also deleted a page's older visits | Sources/Kite/Model/AppSideSelfTest.swift:304 |
| 5.75 | 2026-12-18 | dc300741 | mac | A download the server refused (404, 500) was saved as a finished file with the error page in it | Sources/Kite/Web/DownloadPrintChecks.swift:152 |
| 5.76 | 2026-12-18 | dc300741 | mac | A resumed download answered with an error ended as finished with wrong content | Sources/Kite/Web/DownloadPrintChecks.swift:217 |
| 5.77 | 2026-12-18 | dc300741 | mac | Download Linked File never showed in the download list | Sources/Kite/Web/DownloadPrintChecks.swift:165 |
| 5.78 | 2026-12-18 | dc300741 | mac | Downloads behind an HTTP sign-in failed without asking for the password | Sources/Kite/Web/DownloadPrintChecks.swift:297; Sources/Kite/Web/DownloadPrintChecks.swift:314 |
| 5.79 | 2026-12-18 | dc300741 | mac | Hidden partial files stayed in Downloads after a cancel, a failure, a quit or a crash | Sources/Kite/Web/DownloadPrintChecks.swift:196; Sources/Kite/Web/DownloadPrintChecks.swift:262; Sources/Kite/Web/DownloadPrintChecks.swift:233 |
| 5.80 | 2026-12-18 | a412d36e | mac | window.print() did nothing | Sources/Kite/Web/DownloadPrintChecks.swift:354; Sources/Kite/Web/DownloadPrintChecks.swift:383 |
| 7.209 | 2026-12-18 | 12f8eacd | mac | A damaged reading list or permissions file was overwritten | AppSideSelfTest.swift:226-233 |
| 7.210 | 2026-12-18 | 12f8eacd | mac | A damaged history database turned history off for good | AppSideSelfTest.swift:384-392 |
| 7.214 | 2026-12-18 | dc300741 | mac | Error pages were saved as finished downloads | DownloadPrintChecks.swift:151-152 |
| 7.215 | 2026-12-18 | dc300741 | mac | Downloads behind a sign-in never asked for the password | DownloadPrintChecks.swift:283-320 |
| 7.216 | 2026-12-18 | dc300741 | mac | Cancelled and interrupted downloads left hidden files in Downloads | DownloadPrintChecks.swift:192-266 |
| 7.217 | 2026-12-18 | dc300741 | mac | Download Linked File did nothing | DownloadPrintChecks.swift:165 |
| 7.218 | 2026-12-18 | a412d36e | mac | Print buttons on pages did nothing | DownloadPrintChecks.swift:336-395 |
| 5.101 | 2026-12-21 | 1631f661 | mac | Find in page found nothing in Chromium tabs | Sources/Kite/Engine/ChromiumParitySelfTest.swift:499 |
| 5.102 | 2026-12-21 | 1631f661 | mac | Printing a Chromium tab printed a blank page | Sources/Kite/Engine/ChromiumParitySelfTest.swift:608 |
| 5.103 | 2026-12-21 | 1631f661 | mac | Save as PDF of a Chromium tab wrote a blank page | **present**: 1631f661 export-pdf "Export as PDF" is fixed and tested; "Save Page As > PDF" and webarchive of a Chromium tab still use the empty WebKit view (no PDF, archive without the page). Failing case: docs/known-bugs/save-as-pdf.swift.txt |
| 5.104 | 2026-12-21 | 1631f661 | mac | Chromium tabs had no site icon, and other features reading the page got nothing | Sources/Kite/Engine/ChromiumParitySelfTest.swift:530 |
| 5.105 | 2026-12-21 | 1631f661 | mac | A tab that went to a WebKit site and back to Chromium showed the page it had before | Sources/Kite/Engine/ChromiumParitySelfTest.swift:779 |
| 5.106 | 2026-12-21 | 2074b471 | mac | Chromium tabs' page menu lacked Kite's items and Inspect and its shortcuts showed nothing | Sources/Kite/Engine/ChromiumParitySelfTest.swift:664; Sources/Kite/Engine/ChromiumParitySelfTest.swift:701 |
| 5.116 | 2026-12-21 | 53bcf130 | mac | About one newly opened Chromium tab in ten stayed white for good | Sources/Kite/Engine/ChromiumParitySelfTest.swift:184 |
| 5.117 | 2026-12-21 | 53bcf130 | mac | Back in a Chromium tab opened the page at the top instead of where it was | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:462 |
| 5.118 | 2026-12-21 | 53bcf130 | mac | Reader mode did not work in Chromium tabs: wrong address, styles refused by the site | Sources/Kite/Engine/ChromiumParitySelfTest.swift:551; Sources/Kite/Engine/ChromiumParitySelfTest.swift:553; Sources/Kite/Engine/ChromiumParitySelfTest.swift:568 |
| 5.119 | 2026-12-21 | 53bcf130 | mac | After a crash a Chromium tab had a data: address, and Reload showed the crash page again | Sources/Kite/Engine/ChromiumParitySelfTest.swift:586; Sources/Kite/Engine/ChromiumParitySelfTest.swift:593 |
| 5.122 | 2026-12-21 | 53bcf130 | mac | The window margins around a Chromium page did not follow the page's colors | Sources/Kite/Engine/ChromiumParitySelfTest.swift:225; Sources/Kite/Engine/ChromiumParitySelfTest.swift:227 |
| 5.123 | 2026-12-21 | 53bcf130 | mac | A Chromium tab slept before its first page had come woke as about:blank | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:491 |
| 5.126 | 2026-12-21 | 53bcf130 | mac | A Chromium tab taken over while loading was saved, and woke, on the page it came from | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:585; Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:591 |
| 5.57 | 2026-12-21 | 62adfeb4 | mac | A popup stayed frozen after the page that opened it had been idle for 20 minutes | Sources/Kite/App/MemorySelfTest.swift:794 |
| 5.59 | 2026-12-21 | 62adfeb4 | mac | After a quit or update every page came back scrolled to the top | Sources/Kite/Model/AppSideSelfTest.swift:485 |
| 5.62 | 2026-12-21 | 62adfeb4 | mac | The bookmark bubble could file a bookmark in the wrong folder when two folders have the same name | Sources/Kite/UI/Brave/BraveSelfTest.swift:247 |
| 5.88 | 2026-12-21 | 90bb8696 | mac | After a crash Kite on Chromium hung at launch behind macOS's question whether to reopen windows | **untestable**:  a test run registers the same defaults itself, and a run without isolation would touch the real profile. Seam needed: the registration as a function taking a UserDefaults |
| 5.89 | 2026-12-21 | 90bb8696 | mac | Kite on Chromium sometimes opened no window at launch | `90bb8696 launched-before-engine` |
| 5.90 | 2026-12-21 | 90bb8696 | mac | New Chromium tabs closed as soon as Kite opened them | Sources/Kite/Engine/ChromiumSelfTest.swift:84; Sources/Kite/Engine/ChromiumSelfTest.swift:90 |
| 5.91 | 2026-12-21 | 90bb8696 | mac | Calls to Kite's bridge in Chromium hung until the bridge had sent a first message | Sources/Kite/Engine/ChromiumSelfTest.swift:105 |
| 5.92 | 2026-12-21 | 90bb8696 | mac | Pictures of Chromium pages that are not on screen came back empty | Sources/Kite/Engine/ChromiumSelfTest.swift:130 |
| 5.94 | 2026-12-21 | a3cc9a04 | mac | A passkey request from a Chromium frame without an origin skipped the origin checks and their answer | `a3cc9a04 passkey-without-origin` |
| 5.95 | 2026-12-21 | 30812fe8 | mac | Kite on Chromium opened no window for seconds, or never, when macOS sent the launch event late | `30812fe8 late-launch-event, 30812fe8 launched-once` (late-launch-event failed in 2 of 3 runs without the fix (a race)) |
| 5.96 | 2026-12-21 | 33298f18 | mac | Kite's launch arguments were ignored once Chromium had started | `33298f18 launch-arguments` |
| 5.97 | 2026-12-21 | f5104604 | mac | Only one Chromium tab showed its page, all others stayed empty although they had loaded | Sources/Kite/Engine/ChromiumSelfTest.swift:99; Sources/Kite/Engine/ChromiumSelfTest.swift:147 |
| 5.98 | 2026-12-21 | 1631f661 | mac | alert, confirm and prompt in Chromium tabs were cancelled unseen or hung the page | Sources/Kite/Engine/ChromiumParitySelfTest.swift:287; Sources/Kite/Engine/ChromiumParitySelfTest.swift:307 |
| 5.99 | 2026-12-21 | 1631f661 | mac | File choosers did not open in Chromium tabs | Sources/Kite/Engine/ChromiumParitySelfTest.swift:333 |
| 6.62 | 2026-12-21 | f5104604 | mac | Only one Chromium tab painted; all others loaded but showed an empty page | Sources/Kite/Engine/ChromiumSelfTest.swift:99,147; ChromiumParitySelfTest.swift:130,135,144 |
| 6.63 | 2026-12-21 | 53bcf130 | mac | About one in ten newly opened Chromium tabs stayed white when selected | Sources/Kite/Engine/ChromiumParitySelfTest.swift:184 (freshTabs) |
| 6.64 | 2026-12-21 | 1631f661 | mac | In Chromium tabs alert/confirm/prompt were cancelled unseen | Sources/Kite/Engine/ChromiumParitySelfTest.swift:281,287,307 |
| 6.65 | 2026-12-21 | 1631f661 | mac | File uploads did nothing in Chromium tabs | Sources/Kite/Engine/ChromiumParitySelfTest.swift:331,333 |
| 6.66 | 2026-12-21 | 1631f661 | mac | F on YouTube in Chromium put the whole Kite window in full screen instead of the video | Sources/Kite/Engine/ChromiumParitySelfTest.swift:447,450,455 |
| 6.67 | 2026-12-21 | 1631f661 | mac | Find in page and Print worked on an empty page in Chromium tabs | Sources/Kite/Engine/ChromiumParitySelfTest.swift:499,502,608 |
| 6.68 | 2026-12-21 | 1631f661 | mac | Favicons and other script-based features got nothing from Chromium pages | Sources/Kite/Engine/ChromiumParitySelfTest.swift:530; ChromiumSelfTest.swift:105 |
| 6.69 | 2026-12-21 | 6b325f41 | mac | A hidden developer tools tab and its process ran all the time to sync cookies every 20 s | `6b325f41 cookie-tab-closes` |
| 7.23 | 2026-12-21 | 53bcf130 | mac | Back after opening a search result went to the top of the page, not to where the user was | ChromiumPreloadSelfTest.swift:462,477 |
| 7.230 | 2026-12-21 | 62adfeb4 | mac | Pages came back at the top after a restart | AppSideSelfTest.swift:485 |
| 7.24 | 2026-12-21 | 53bcf130 | mac | Clicking a tab sometimes showed a blank, black or white Chromium page | ChromiumParitySelfTest.swift:144-148,184 |
| 7.241 | 2026-12-21 | 62adfeb4 | mac | The video button missed streams sent with a wrong file type | VideoDownloadSelfTest.swift:641-651 |
| 7.242 | 2026-12-21 | 62adfeb4 | mac | Returning to a tab no longer looked for its video | `62adfeb4 video-after-return` |
| 7.27 | 2026-12-21 | 53bcf130 | mac | Lines at the top and bottom of the page did not follow the page's colors in Chromium | ChromiumParitySelfTest.swift:215-227 |
| 7.28 | 2026-12-21 | f5104604 | mac | After switching to Chromium no page showed, only an empty area | ChromiumSelfTest.swift:99,147 |
| 7.29 | 2026-12-21 | 1631f661 | mac | JavaScript alert, confirm and prompt in Chromium tabs were cancelled unseen | ChromiumParitySelfTest.swift:281-307 |
| 7.30 | 2026-12-21 | 1631f661 | mac | File choosers did not open in Chromium tabs | ChromiumParitySelfTest.swift:331-333 |
| 7.31 | 2026-12-21 | 1631f661 | mac | A Chromium page's full screen put the whole Kite window in a full-screen Space | ChromiumParitySelfTest.swift:449-455 |
| 7.32 | 2026-12-21 | 1631f661 | mac | Find in page, Print and Save as PDF worked on an empty view in Chromium tabs | ChromiumParitySelfTest.swift:499-505,608; Save as PDF itself is not checked |
| 7.33 | 2026-12-21 | 1631f661 | mac | Chromium tabs lost favicons declared with link rel=icon | ChromiumParitySelfTest.swift:530; ChromiumSelfTest.swift:105 |
| 7.34 | 2026-12-21 | 1631f661 | mac | A tab moved to WebKit and back to Chromium woke its old page instead of the new site | ChromiumParitySelfTest.swift:779 |
| 7.35 | 2026-12-21 | 2074b471 | mac | Developer tools and Kite's page menu items missing in Chromium tabs | ChromiumParitySelfTest.swift:664,701-704 |
| 5.150 | 2026-12-25 | e9af5dd7 | mac | The tab hover card showed the memory of an empty process for Chromium tabs | Sources/Kite/Engine/ChromiumParitySelfTest.swift:736; Sources/Kite/Engine/ChromiumParitySelfTest.swift:740 |
| 5.160 | 2026-12-25 | 363a1bdf | mac | Dropping a macOS screenshot thumbnail on a page did nothing | Sources/Kite/Web/FileDropSelfTest.swift:110 |
| 5.161 | 2026-12-25 | 0171981a | mac | A link opening a new tab in Chromium showed the New Tab page while the site loaded unseen | Sources/Kite/Web/NewTabLinkSelfTest.swift:112 |
| 7.1 | 2026-12-25 | 0171981a | mac | A link that opened a new tab stayed on a blank New Tab view for 5 s or more while its page loaded unseen | NewTabLinkSelfTest.swift:112 |
| 7.2 | 2026-12-25 | 363a1bdf | mac | A macOS screenshot thumbnail could not be dragged into a page's text box or upload area | FileDropSelfTest.swift:103,110 |
| 7.4 | 2026-12-25 | a40607e5 | mac | In Chromium tabs every key after the first F went to nobody until a click | `a40607e5 engine-window-keyboard` |

## Passwords, passkeys and autofill

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.17 | 2026-11-29 | e9393900 | mac | Password settings could be weakened without authentication, and the authentication grace period was shared by all pages | `e9393900 protection-needs-the-user` |
| 1.18 | 2026-11-29 | e9393900 | mac | A save offer or suggested password stayed after the tab went to another site or closed, so it could be saved for the wrong site | `e9393900 offer-goes-with-the-site` (the save offer; dropping it when the tab closes, and dropping a suggested password, have no check of their own) |
| 1.19 | 2026-11-29 | e9393900 | mac | Sites sharing a public suffix (alice.github.io, evil.github.io) counted as one site for passwords | Sources/Kite/App/SecuritySelfTest.swift:163-167 |
| 1.20 | 2026-11-29 | e9393900 | mac | A saved login was filled on load into hidden forms, where scripts could read it | Sources/Kite/Passwords/PasswordSelfTest.swift:142 (18 hidden forms) |
| 1.21 | 2026-11-29 | e9393900 | mac | Exported password CSV could run formulas in a spreadsheet | Sources/Kite/App/SecuritySelfTest.swift:175 (function; the export path itself is not run) |
| 1.22 | 2026-11-29 | e9393900 | mac | Two overlapping password reloads could leave the older list on screen | `e9393900 overlapping-reloads` |
| 2.12 | 2026-12-01 | 865eb57a | mac | A framed login form of another site became fillable while the top page was only on its way to that site | Sources/Kite/Web/WebSecurityChecks.swift:226, 231 |
| 2.24 | 2026-12-01 | bc0447b1 | mac | Saved logins were filled on load in an agent-driven tab (and its popups), where evaluate_js could read them without a prompt | scripts/agent-test.sh:614, 621, 654 |
| 2.35 | 2026-12-01 | 0e4d2deb 2c047c03 | mac | Saved logins whose keychain access was refused silently could not be filled or read, with no way to approve them | `0e4d2deb locked-logins-can-be-unlocked` (KeychainBackend on an in-memory keychain (imports rebound in the test)) |
| 6.3 | 2026-12-01 | 2c047c03 | mac | Filling a login saved by another Kite build raised the macOS login-keychain password dialog instead of Touch ID | `2c047c03 filling-never-asks-the-keychain` (every keychain call of KeychainBackend is silent, older items and Kite's own group) |
| 3.60 | 2026-12-03 | 9c1b9d87 | mac | A login page loaded ahead of time got no saved login when the tab showed it | Sources/Kite/Predict/PreloadSelfTest.swift:336, :344 |
| 3.70 | 2026-12-03 | b7248ba4 | mac | A woken tab didn't fill its saved login when selected | `b7248ba4 woken-tab-is-filled` |
| 3.138 | 2026-12-04 | b5d84686 | mac | A saved password could be filled where an agent's script in another tab of the same site could read it | `b5d84686 agent-in-another-tab` (another tab of the site; the window.open child has no check of its own) |
| 3.174 | 2026-12-04 | b5d84686 | mac | A generated password was filled into a page an agent was driving or had scripted | `b5d84686 no-generated-password-for-agents` |
| 3.175 | 2026-12-04 | b5d84686 | mac | Deleting a saved password didn't ask for Touch ID | `b5d84686 deleting-a-password-asks` |
| 3.120 | 2026-12-07 | c5770402 | mac | After Touch ID nothing was filled: 108 saved logins were locked to earlier builds | **no automatic test** Needs a signed build and the real keychain; test runs use the memory store |
| 3.121 | 2026-12-07 | 62bfa2ce | mac | Kite showed no saved logins at all | **gone**:  62bfa2ce's fix was replaced on purpose by 15dd125e: the listing always carries a silent context and items have no biometric access control |
| 3.52 | 2026-12-07 | 63761a26 | mac | An autofill save bubble could be covered and orphaned by the next bubble | `63761a26 one-save-bubble` |
| 6.23 | 2026-12-07 | c5770402 | mac | Logins imported from other browsers could not be filled: Touch ID was asked, then nothing happened | `c5770402 locked-login-is-not-overwritten` (the write that locked them; the locked read and Unlock are 0e4d2deb locked-logins-can-be-unlocked. The signed keychain group itself exists only in release builds) |
| 6.24 | 2026-12-07 | 62bfa2ce | mac | After the password import Kite showed no saved logins at all | **no automatic test** Needs a signed build with the team's keychain group and Touch ID items; memory stores never refuse a listing |
| 3.204 | 2026-12-08 | c2446b9a | mac | An agent could fill a saved password on a site whose bad certificate the user had accepted | `c2446b9a agent-login-on-a-bad-certificate` |
| 3.220 | 2026-12-08 | c2446b9a | mac | Changing a saved card could lose its number if the file couldn't be written | `c2446b9a card-number-survives-a-failed-save` |
| 4.16 | 2026-12-08 | f1ee0afa | ios | Save-password banner sat under the status column or was clipped | iOS/KiteUITests/DuoUITests.swift:73 |
| 4.17 | 2026-12-08 | f1ee0afa | ios | Save banner washed out over light pages | `RegressionPasswordTests.testTheSaveBannerHasItsOwnSurface` |
| 4.27 | 2026-12-08 | 30fc5b25 | ios | Card editor's empty expiry picker opened on January | `RegressionSettingsTests.testANewCardsExpiryOpensOnThisMonth` (cannot tell January from "this month" when run in January) |
| 4.28 | 2026-12-08 | 1c2eacc4 | ios | iPad: undo/paste shortcuts bar shown above the expiry wheel | `RegressionSettingsTests.testNoShortcutsAboveTheExpiryWheel` |
| 4.43 | 2026-12-08 | 8d40d8d2 | both | A received password change that couldn't be applied was lost after relaunch | Tests/PasswordSyncSmoke/main.swift:416 |
| 4.44 | 2026-12-08 | 8d40d8d2 | both | Two devices starting at once made duplicate records and lost logins | Tests/PasswordSyncSmoke/main.swift:440-445 |
| 4.45 | 2026-12-08 | 8d40d8d2 | both | Values were dropped after a merge | Tests/PasswordSyncSmoke/main.swift:445 |
| 4.46 | 2026-12-08 | 8d40d8d2 | both | A new device sent before its first fetch | Tests/PasswordSyncSmoke/main.swift:462 |
| 4.48 | 2026-12-08 | 8d40d8d2 | both | Changes made while sync was off were sent as deletions | Tests/PasswordSyncSmoke/main.swift:484 |
| 4.49 | 2026-12-08 | 8d40d8d2 | both | A newer local change was overwritten by an older incoming one | Tests/PasswordSyncSmoke/main.swift:505-507 |
| 4.50 | 2026-12-08 | 8d40d8d2 | both | One very long password blocked its whole record | Tests/PasswordSyncSmoke/main.swift:579 |
| 4.52 | 2026-12-08 | bad7c79a | mac | A synced login could appear without its password | `bad7c79a synced-login-keeps-its-password` |
| 4.54 | 2026-12-08 | bad7c79a | mac | Password changes just before quitting weren't sent | `bad7c79a quit-sends-passwords` |
| 4.56 | 2026-12-08 | 50019fe8 | ios | Deleting a password with sync off could be sent later as a deletion | iOS/KiteTests/PasswordSyncTests.swift:175 |
| 4.80 | 2026-12-08 | 49b6acdc | ios | Importing a huge file could exhaust memory | iOS/KiteTests/SecurityReviewTests.swift:180 |
| 7.172 | 2026-12-08 | c2446b9a | mac | Editing a card could lose its number if saving failed | duplicate: 3.220 |
| 4.104 | 2026-12-09 | 15dd125e | mac | Touch ID prompts appeared without the user asking | **no automatic test** needs the real keychain and biometrics; only the query flags could be asserted |
| 4.115 | 2026-12-09 | aeeb7fbf | ios | Each fill of a login asked for Face ID again | `RegressionPasswordTests.testFillingNeverAsksForFaceID` |
| 4.93 | 2026-12-09 | 51f1151b | ios | AutoFill bar lay under the Duo's sensor column | `RegressionPasswordTests.testTheAutofillBarClearsASideColumn` |
| 7.71 | 2026-12-09 | 15dd125e | mac | Constant Touch ID prompts at launch, saving, sync and updates | **no automatic test** the real Keychain and Touch ID are off limits in tests (memory store); PasswordSyncSelfTest.swift:154,161 covers only sync. The query dictionary could be checked |
| 4.159 | 2026-12-14 | 6d1d1d77 | mac | Saving a new card overwrote another with the same network and last 4 digits | `6d1d1d77 cards-with-the-same-ending` |
| 4.169 | 2026-12-14 | 6d1d1d77 | both | A saved password was replaced without asking | `6d1d1d77 suggested-password-does-not-replace` (Mac side; the iPhone side belongs to the ios group); iOS: `RegressionPasswordTests.testAStrongPasswordForASavedAccountAsksToUpdate` (the iOS side) |
| 4.170 | 2026-12-14 | 6d1d1d77 | both | A locked keychain was treated as empty, causing deletions or overwrites | Tests/PasswordSyncSmoke/main.swift:396-401; iOS/KiteTests/PasswordCSVTests.swift:19 |
| 4.171 | 2026-12-14 | 6d1d1d77 | mac | A login's usage data was removed though deleting it failed | `6d1d1d77 failed-delete-keeps-usage` |
| 5.19 | 2026-12-18 | e04e7a9e | mac | A passkey sign-in was refused after the user picked an autofill or password suggestion | `e04e7a9e click-in-a-suggestion-counts` |
| 5.20 | 2026-12-18 | e04e7a9e | mac | Passkey requests that came more than 5 s after the click (multi-step logins with redirects) were refused | `e04e7a9e click-counts-for-15-seconds` |
| 5.21 | 2026-12-18 | e04e7a9e | mac | After a passkey request hung or its page had left, every new request was refused as 'another request is running' | `e04e7a9e hung-passkey-request` |
| 5.22 | 2026-12-18 | e04e7a9e | mac | Passkey options with an ArrayBuffer from another realm (an iframe) were sent on wrongly | `e04e7a9e buffers-of-a-frame` |
| 5.23 | 2026-12-18 | e04e7a9e | mac | The helper Chrome stayed open in the Dock after a passkey sign-in, up to 5 minutes | `e04e7a9e chrome-goes-after-the-request` |
| 5.48 | 2026-12-18 | 8eafd1a2 | mac | A normal window with a session-only profile was treated as private, so passwords were not saved | Sources/Kite/Passwords/PasswordSelfTest.swift:273; the self-test itself runs on a session-only profile |
| 7.205 | 2026-12-18 | cd0d362b | mac | Passwords were filled into invisible login forms on load | PasswordSelfTest.swift:142 with cases 35-56 |
| 7.206 | 2026-12-18 | cd0d362b | mac | A page could open the saved-login list with focus() and catch an early click | PasswordSelfTest.swift:193-249 |
| 7.207 | 2026-12-18 | 8eafd1a2 | mac | Session-only profiles were treated as private and never offered to save passwords | PasswordSelfTest.swift:269-323; PasskeySelfTest.swift:243-244 |
| 7.244 | 2026-12-21 | 62adfeb4 | mac | Sign-in forms that appear late were not filled | `62adfeb4 late-sign-in-form` (takes 12 s: the form comes 8 s after the page) |

## Preloading and prediction

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 3.233 | 2026-12-03 | c84aacf7 | mac | Switching to Performance before the address bar was first used wasn't noticed, so search prediction stayed off | Sources/Kite/Predict/SearchPredictSelfTest.swift:179 |
| 3.234 | 2026-12-03 | 81f1fbac | mac | Search training that began before the stored net was read replaced the learned net without comparing them | `81f1fbac trained-before-loaded` (seen failing without the fix) |
| 3.236 | 2026-12-03 | bceefcad | mac | A hidden page was dropped when a site only redirected to its own safe address (http to https) | `bceefcad own-redirect` (seen failing without the fix) |
| 3.237 | 2026-12-03 | bceefcad | mac | After a quick click the next pointer movement toward the tabs was ignored | Sources/Kite/Predict/PointerPredictSelfTest.swift:1228 |
| 3.61 | 2026-12-03 | c84aacf7 | mac | A typed address in history was preloaded but never used; the page was loaded twice | Sources/Kite/Predict/SearchPredictSelfTest.swift:301, :1146 |
| 3.62 | 2026-12-03 | 0253dc03 | mac | The pointer predictor got no mouse moves unless another view asked for them | Sources/Kite/Predict/PointerPredictSelfTest.swift:1459 |
| 3.63 | 2026-12-03 | b7248ba4 | mac | A hidden page could follow a redirect or script to a sign-out or checkout address | Sources/Kite/Predict/PreloadSelfTest.swift:605-613, :634 |
| 3.66 | 2026-12-03 | b7248ba4 | mac | A search results page out of history escaped the search-page limit (CAPTCHA risk) | Sources/Kite/Predict/PreloadSelfTest.swift:619 |
| 3.67 | 2026-12-03 | b7248ba4 | mac | A hidden load that ended without a page was handed to the tab, which stayed empty | Sources/Kite/Predict/PreloadSelfTest.swift:357-362 |
| 3.68 | 2026-12-03 | b7248ba4 | mac | A woken tab nobody opened could start a download or ask for a permission | Sources/Kite/Predict/PreloadSelfTest.swift:919 |
| 3.69 | 2026-12-03 | b7248ba4 | mac | A woken tab went back to sleep while the pointer rested on it | Sources/Kite/Predict/PreloadSelfTest.swift:812 |
| 3.71 | 2026-12-03 | b7248ba4 | mac | Kite started headless by an agent and then opened by the user never preloaded until a restart | **untestable**:  AgentHeadless.isHidden is private(set) and a headless launch returns before the regression hook; needs a settable isHidden or the hook in headless launches |
| 3.72 | 2026-12-03 | b7248ba4 | mac | Deleting the typed text in the command bar left the pending preload running | `b7248ba4 emptied-bar-keeps-loading` (seen failing without the fix) |
| 3.73 | 2026-12-03 | 81f1fbac | mac | A pointer heading past the last tab woke that tab | Sources/Kite/Predict/PointerPredictSelfTest.swift:339 |
| 3.74 | 2026-12-03 | 81f1fbac | mac | When the predicted tab may not be woken, its neighbour was woken instead | Sources/Kite/Predict/PreloadSelfTest.swift:897 |
| 3.75 | 2026-12-03 | 81f1fbac | mac | A pointer that reappeared elsewhere, or a drag's end, counted as a movement toward the tabs | Sources/Kite/Predict/PointerPredictSelfTest.swift:1237, :1249 |
| 3.76 | 2026-12-03 | 81f1fbac | mac | Clicks after a small move on the tab strip were learned as misses | Sources/Kite/Predict/PointerPredictSelfTest.swift:1218 |
| 3.77 | 2026-12-03 | 81f1fbac | mac | Half-composed text of an input method started loads and was learned from | Sources/Kite/Predict/SearchPredictSelfTest.swift:707-710 |
| 3.78 | 2026-12-03 | 81f1fbac | mac | Picking "Switch to Tab" taught the address bar the wrong row | Sources/Kite/Predict/SearchPredictSelfTest.swift:675, :686 |
| 3.79 | 2026-12-03 | 81f1fbac | mac | Pointer training repeated every idle minute when the result couldn't be written | Sources/Kite/Predict/PointerPredictSelfTest.swift:1261 |
| 3.81 | 2026-12-03 | bceefcad | mac | A woken tab moved to another window was put to sleep there, or its visit was lost | Sources/Kite/Predict/PreloadSelfTest.swift:858-861 |
| 3.82 | 2026-12-03 | bceefcad | mac | A woken tab put to sleep elsewhere couldn't be woken again | Sources/Kite/Predict/PreloadSelfTest.swift:870 |
| 3.83 | 2026-12-03 | bceefcad | mac | Waking a tab that shows a form's answer sent the form again | Sources/Kite/Predict/PreloadSelfTest.swift:904-908 |
| 3.84 | 2026-12-03 | bceefcad | mac | Opening a preloaded page in a tab closed its open Web Inspector | `bceefcad inspector-closed` (seen failing without the fix) |
| 3.85 | 2026-12-03 | bceefcad | mac | Moving the pointer straight from a neighbour onto the woken tab let it fall asleep | Sources/Kite/Predict/PreloadSelfTest.swift:876 |
| 3.86 | 2026-12-03 | bceefcad | mac | Waking a tab adopted the hidden page of the same address and counted it as opened | Sources/Kite/Predict/PreloadSelfTest.swift:886 |
| 3.87 | 2026-12-03 | bceefcad | mac | An adopted page kept an old title and address in the tab | Sources/Kite/Predict/PreloadSelfTest.swift:411 |
| 3.88 | 2026-12-03 | 862690a4 | mac | A tab woken ahead of time could play sound and stay loaded though nobody opened it | Sources/Kite/Predict/PreloadSelfTest.swift:1202-1206, :1219 |
| 3.89 | 2026-12-03 | 862690a4 | mac | A hidden page nobody opened could stay in memory if "typing ended" never came | Sources/Kite/Predict/PreloadSelfTest.swift:1195-1196 |
| 7.146 | 2026-12-03 | b7248ba4 | mac | A tab woken ahead of time wrote history and counted as used | PreloadSelfTest.swift:805-815 |
| 7.147 | 2026-12-03 | b7248ba4 | mac | A page loaded ahead could redirect to a link that changes something | PreloadSelfTest.swift:613,634 |
| 7.148 | 2026-12-03 | b7248ba4 | mac | Raw tab identifiers were stored in the pointer data and could come back after clearing history | `b7248ba4 forgotten-tabs-come-back` (seen failing without the fix (raw id and write-back each)) |
| 7.149 | 2026-12-03 | 862690a4 | mac | A woken tab stayed awake, or slept while the pointer rested on it | PreloadSelfTest.swift:812,826,876,1219 |
| 7.150 | 2026-12-03 | 862690a4 | mac | A woken tab could start a download or send a form again | PreloadSelfTest.swift:904-919 |
| 7.151 | 2026-12-03 | 81f1fbac | mac | The pointer moving past the tabs woke tabs, or woke the neighbour | PreloadSelfTest.swift:799-801 and PointerPredictSelfTest heading checks |
| 3.149 | 2026-12-04 | b5d84686 | mac | What the predictors learned in the last seconds before quitting was lost, and a quick quit overwrote earlier learning | `b5d84686 learned-before-quitting` (seen failing without the fix (flush and merge each); pointer data only, not SearchPredictor) |
| 3.110 | 2026-12-06 | 92858727 | mac | Pages loading ahead went on spending data after the network became metered or in Low Power Mode | Sources/Kite/Predict/PreloadSelfTest.swift:1378, :1382 |
| 3.111 | 2026-12-06 | 5aef5779 | mac | After opening another page from the bar, the wrong hidden page stayed loaded for 8 s | Sources/Kite/Predict/PreloadSelfTest.swift:547 |
| 3.112 | 2026-12-06 | 534660ca | mac | A page preloaded as https://Example.com was loaded again when opened as https://example.com/ | Sources/Kite/Predict/PreloadSelfTest.swift:460-473 |
| 7.157 | 2026-12-06 | 5aef5779 | mac | Pages loaded ahead for a wrong guess stayed 8 s | PreloadSelfTest.swift:527-529 |
| 7.158 | 2026-12-06 | 92858727 | mac | Pages loaded ahead kept running after low power or a metered network began | PreloadSelfTest.swift:1359-1382 |
| 7.159 | 2026-12-06 | 534660ca | mac | A page loaded ahead was loaded a second time when its address was spelled differently | PreloadSelfTest.swift:473 |
| 3.116 | 2026-12-07 | a49b9770 | mac | In the Vertical layout the pointer predictor never worked: the whole window counted as the tab strip | Sources/Kite/Predict/PointerPredictSelfTest.swift:261 |
| 3.36 | 2026-12-07 | 63761a26 | mac | Links to log off / sign off could be loaded ahead of time and sign the user out | Sources/Kite/Predict/PreloadSelfTest.swift:455 (log+off); iOS/KiteTests/PredictPreloadTests.swift:160 |
| 3.39 | 2026-12-07 | 63761a26 | mac | A link still loaded ahead of time after preloading had been turned off (metered network, low power) | `63761a26 turned-off-while-starting` (seen failing without the fix (pressed link; a hovered one is now also stopped by dropAll clearing the hover)) |
| 3.40 | 2026-12-07 | 63761a26 | mac | Damaged or crafted learned-model files crashed Kite at launch or while typing (NaN, negative or huge counts) | `63761a26 damaged-models` (seen failing without the bounds (net counts, journal, sample header, typing statistics, overflowing scores); with the slot-statistics check also out the process trapped) |
| 6.22 | 2026-12-07 | d5172a99 | mac | After three typed letters and three more, preloading could stay with the guesses for the first three | Sources/Kite/Predict/PreloadSelfTest.swift:520,522,948 |
| 3.227 | 2026-12-08 | c2446b9a | mac | After switching to Performance, a preloaded page could replace a page the user had typed into | `c2446b9a typed-in-efficiency` (seen failing without the fix) |
| 4.4 | 2026-12-08 | de482a3a | ios | A press cancelled before its hidden load began still loaded the page | iOS/KiteTests/PredictLinkTests.swift:83 |
| 4.6 | 2026-12-08 | cc92c89d | ios | Opening a preloaded page made a second web view and loaded it twice | iOS/KiteTests/PredictPreloadTests.swift:38 (server.hits == 1, same web view) |
| 4.62 | 2026-12-08 | c1dda1a5 | mac | Clicking a preloaded link could show an error page that a normal load wouldn't | Sources/Kite/Predict/PreloadSelfTest.swift:1144 |
| 4.63 | 2026-12-08 | c1dda1a5 | mac | Story-viewer style routes opened broken after a preload | Sources/Kite/Predict/PreloadSelfTest.swift:1140 |
| 4.64 | 2026-12-08 | c1dda1a5 | mac | Links on sites that navigate themselves were loaded for nothing or broke | Sources/Kite/Predict/PreloadSelfTest.swift:1131,1134 (ban on, and default off) |
| 4.68 | 2026-12-08 | 30b887dc | mac | Any /search?q= address was treated as a trusted search page | Sources/Kite/Predict/PreloadSelfTest.swift:619 |
| 4.7 | 2026-12-08 | f8aa2810 | ios | A page typed in during Efficiency could, after a switch to Performance, lose the text to a preloaded page | **present**: testAPageTypedInDuringEfficiencyIsNotReplaced (docs/known-bugs/ios.swift.txt) what is typed while in Efficiency is never reported (LinkPreload.removeEverywhere stops the page's listeners and removes the handler), so after the switch a preloaded page can replace it. The fixed half (a report that arrives in Efficiency counts) is tested: RegressionPreloadTests.testAnEditReportedAsTheModeChangesCounts |
| 4.72 | 2026-12-08 | 49b6acdc | ios | Presses bypassed the hidden-load rate limit | iOS/KiteTests/PredictLinkTests.swift:307 |
| 4.73 | 2026-12-08 | 49b6acdc | ios | Hidden loads didn't tell the server they were prefetches | iOS/KiteTests/PredictLinkTests.swift:316 |
| 4.107 | 2026-12-09 | 15dd125e | both | Pressing a profile-switch link preloaded it and changed the session | `15dd125e session-changing-links` (seen failing without the fix); iOS: covered: PredictPreloadTests.testOnlySafeURLs iOS side; fails without the words |
| 4.112 | 2026-12-09 | bc8e8bc9,aeeb7fbf | both | A hidden preloaded page could submit a form | duplicate: bc8e8bc9 hidden-form-post same bug as 6.36; iOS: covered: PredictPreloadTests.testHiddenPageThatSendsAFormIsDropped iOS side; fails without the fix |
| 4.114 | 2026-12-09 | aeeb7fbf | ios | Story-viewer style routes opened broken after a preload | iOS/KiteTests/PredictLinkTests.swift:281 |
| 6.36 | 2026-12-09 | bc8e8bc9 | both | A page loaded ahead of time could submit a form by itself, unseen | `bc8e8bc9 hidden-form-post` (seen failing without the fix); iOS: covered: PredictPreloadTests.testHiddenPageThatSendsAFormIsDropped iOS side; fails without the fix |
| 6.37 | 2026-12-09 | bc8e8bc9 | both | A page loaded ahead of time for a link followed redirects to other sites, unseen | `bc8e8bc9 hidden-cross-site-redirect` (seen failing without the fix); iOS: covered: PredictLinkTests.testLinkPageRedirectingToAnotherSiteIsDropped iOS side; fails without the fix |
| 7.73 | 2026-12-09 | 15dd125e | mac | Choosing a profile on a streaming site reloaded or switched it at random | duplicate: 15dd125e session-changing-links same bug as 4.107 |
| 4.128 | 2026-12-10 | a236bca5 | mac | A link was requested twice | Sources/Kite/Predict/PreloadSelfTest.swift:1327 |
| 7.193 | 2026-12-10 | a236bca5 | mac | Pages with speculation rules fetched a pressed link twice | PreloadSelfTest.swift:1326-1327 |
| 4.132 | 2026-12-11 | c599258e | mac | Typed addresses and bookmarks opened in a new tab were learned as "other" | **present**: c599258e opened-as (WebKit) WebKit: tested, seen failing without the fix. Chromium: PRESENT today: a bookmark or typed address opened in a new tab is journalled as other (in the same tab it is right). Reproduce: engine .any on this case |
| 6.42 | 2026-12-11 | c599258e | mac | Preloading hardly loaded anything: the learned slot allocator refused every guess | Sources/Kite/Predict/SlotAllocatorSelfTest.swift:75,106 |
| 6.43 | 2026-12-11 | c599258e | mac | One pushState on a site stopped link preloading there for good | Sources/Kite/Predict/PreloadSelfTest.swift:1134 |
| 6.44 | 2026-12-11 | c599258e | mac | Trained nets stayed unused although they were better than the fixed rule | `c599258e nets-without-minimums` (seen failing without the fix) |
| 7.112 | 2026-12-11 | c599258e | mac | The next-site model never retrained | duplicate: c599258e opened-as same bug as 4.132, its Chromium part too |
| 4.184 | 2026-12-14 | 6d1d1d77 | ios | Interim suggestions cancelled the preload at every key | iOS/KiteTests/SuggestionEngineTests.swift:113-120 |
| 4.185 | 2026-12-14 | 6d1d1d77 | ios | New-tab preloading ran on expensive networks | `RegressionPreloadTests.testNewTabsLoadNothingAheadOnAnExpensiveNetwork` (proved with both network checks out; either alone still holds) |
| 4.189 | 2026-12-14 | 6d1d1d77 | ios | Learning postponed in Low Power Mode was lost | `RegressionPreloadTests.testLearningPutOffInLowPowerModeHappensLater` |
| 4.191 | 2026-12-14 | 0b53a96a | mac | A woken tab went back to sleep just before the click | Sources/Kite/Predict/PreloadSelfTest.swift:842-844 |
| 4.192 | 2026-12-14 | 0b53a96a | mac | A page hovered for long was dropped before the click | Sources/Kite/Predict/PreloadSelfTest.swift:1214 |
| 4.193 | 2026-12-14 | 0b53a96a | mac | Scrolling the tab strip under a still pointer kept the old target | Sources/Kite/Predict/PointerPredictSelfTest.swift:1386 |
| 4.199 | 2026-12-14 | 93cad989 | mac | A stale pointer wake blocked the wake for tab search | Sources/Kite/Predict/PreloadSelfTest.swift:757 |
| 6.45 | 2026-12-15 | d41d3cc4 | mac | Used preloads fell from 34 % to 10 %: every link or tab the pointer crossed was loaded | `d41d3cc4 crossed-not-meant` (seen failing without the fix) |
| 5.84 | 2026-12-19 | e471b214 | mac | A page loaded ahead for a link stayed loaded after switching to another tab | `e471b214 link-page-after-switching` (seen failing without the fix) |
| 5.124 | 2026-12-21 | 53bcf130 | mac | After switching Efficiency off, open Chromium pages no longer loaded links ahead | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:512; Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:515 |
| 5.125 | 2026-12-21 | 53bcf130 | mac | A quick click on a link being loaded ahead in Chromium started the request again | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:529 |
| 5.127 | 2026-12-21 | 53bcf130 | mac | Chromium kept its own preloading on with a constrained network or under memory pressure | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:220; Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:427 |
| 7.26 | 2026-12-21 | 53bcf130 | mac | Hovering search results did not really load them ahead in Chromium | ChromiumPreloadSelfTest.swift:447-456 |
| 7.42 | 2026-12-21 | b7c258e5 | mac | Hovering a sleeping split woke only one of its pages | SplitSelfTest.swift:817,835 |
| 7.44 | 2026-12-21 | 6b798f6a | mac | Moving the pointer to favorites did not preload them | PointerPredictSelfTest.swift:1743-1750 and the favourites checks of the same file |
| 5.145 | 2026-12-24 | d4b81886 | mac | A click faster than the preload made Kite stop loading that site's links ahead | Sources/Kite/Predict/SlotAllocatorSelfTest.swift:181 |
| 5.146 | 2026-12-24 | d4b81886 | mac | Hovering the same link again in another tab, or after Back, loaded nothing ahead | Sources/Kite/Engine/ChromiumPreloadSelfTest.swift:573 |
| 7.11 | 2026-12-24 | d4b81886 | mac | Preloading seemed not to work: after a few clicks a site stopped preloading and a link hovered before was not loaded again | ChromiumPreloadSelfTest.swift:570-573; SlotAllocatorSelfTest.swift:164 |

## Privacy and security

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.12 | 2026-11-29 | e9393900 | mac | Test switches (approval bypass, background mode) could be turned on through stored user defaults | `e9393900 stored-switches` |
| 1.13 | 2026-11-29 | e9393900 | mac | kite:// pages could connect, be framed or submit forms anywhere | `e9393900 own-pages-offline` (connect-src and form-action; framing is in SecuritySelfTest) |
| 1.14 | 2026-11-29 | e9393900 | mac | A web page could navigate to, open or frame kite:// and file: URLs | Sources/Kite/App/SecuritySelfTest.swift:145-154; Sources/Kite/Web/WebSecurityChecks.swift:97-116 |
| 1.15 | 2026-11-29 | e9393900 | mac | javascript: URLs ran through the bridge, Tab.load and bookmarks | Sources/Kite/App/SecuritySelfTest.swift:105-112 and :171-174; Sources/Kite/Web/WebSecurityChecks.swift:133 |
| 1.16 | 2026-11-29 | e9393900 | mac | A page could launch other apps by script, with no click and no prompt | Sources/Kite/Web/WebSecurityChecks.swift:242 and :249 |
| 1.23 | 2026-11-29 | e9393900 | mac | Shift-Cmd-T or Duplicate in a private window opened a normal tab | Sources/Kite/App/SecuritySelfTest.swift:76-79; Sources/Kite/App/ShortcutSelfTest.swift:1535 |
| 1.24 | 2026-11-29 | e9393900 | mac | Private data stayed after the last private window closed, and agents shared the user's private store | Sources/Kite/App/SecuritySelfTest.swift:84 and :91 |
| 1.25 | 2026-11-29 | e9393900 | mac | Private tabs fetched and stored favicons on disk | `e9393900 private-favicon` (two guards today (TabWebDelegate, FaviconStore.load): fails only with both out) |
| 1.3 | 2026-11-29 | e9393900 | mac | A tab an agent drove still got sensitive kite:// bridge commands (passwords, agent settings) | Sources/Kite/App/SecuritySelfTest.swift:125 and :127 |
| 1.32 | 2026-11-29 | e9393900 | mac | Cleared history was still in the write-ahead log, and favicons of visited sites stayed | `e9393900 clear-history-leftovers` (write-ahead log and icons) |
| 1.38 | 2026-11-29 | 3e99f4f2 | mac | Delete cookies and site data in the site info panel hung while a page was busy | `3e99f4f2 delete-site-data` (webkit only) |
| 1.4 | 2026-11-29 | e9393900 | mac | Agents could upload any readable file, or write screenshots over any path | Sources/Kite/App/SecuritySelfTest.swift:184-187; Sources/Kite/Agent/AgentSecurityChecks.swift:27 |
| 1.50 | 2026-11-29 | f5e3fc4c | mac | View Source and Save as HTML in a private tab used the normal profile's cookies | `f5e3fc4c private-source-cookies` (WebKit only: the fetch reads WebKit's cookie store) |
| 1.51 | 2026-11-29 | f5e3fc4c | mac | Site permission answers given in a private window were treated as normal ones | `f5e3fc4c private-permission` (a private page in no window's tab list, with a saved normal Allow) |
| 1.65 | 2026-11-29 | 15a251a5 | mac | Tearing off or moving a private tab lost its private group, and tabs could be dropped between private and normal windows | Sources/Kite/UI/Brave/BraveSelfTest.swift:162-190 |
| 1.68 | 2026-11-29 | 15a251a5 | mac | Resuming or restarting a private download could use the normal profile's cookies | `15a251a5 private-download-resume` (webkit only) |
| 1.72 | 2026-11-29 | 15a251a5 | mac | The address bar showed sign-in data and could emphasise a fake host (https://bank@evil) | Sources/Kite/UI/Brave/BraveSelfTest.swift:256-275 |
| 1.73 | 2026-11-29 | 15a251a5 | mac | A long host was cut at the end, hiding the real domain | Sources/Kite/UI/Brave/BraveSelfTest.swift:279 |
| 1.74 | 2026-11-29 | 15a251a5 | mac | Look-alike international domain names were shown as the name they imitate | Sources/Kite/UI/Brave/BraveSelfTest.swift:262-268 |
| 1.79 | 2026-11-29 | 15a251a5 | mac | A page starting a navigation could put another site's address in the bar while its own content was shown | Sources/Kite/UI/Brave/BraveSelfTest.swift:625; Sources/Kite/Web/WebSecurityChecks.swift:190-207 |
| 1.80 | 2026-11-29 | 15a251a5 | mac | Pages with insecure content or no server trust were shown as secure | `15a251a5 insecure-shown-secure` (webkit only) |
| 2.10 | 2026-12-01 | 865eb57a | mac | Dragging a link out of a web page onto the tab strip, sidebar or address bar could open kite:// or file:// URLs | Sources/Kite/Web/WebSecurityChecks.swift:486-492 (the decision; a real drop on each view is not exercised) |
| 2.11 | 2026-12-01 | 865eb57a | mac | A page script's own link.click() could bring up the open-another-app prompt (mailto: and custom schemes) | Sources/Kite/Web/WebSecurityChecks.swift:242, 249 |
| 2.13 | 2026-12-01 | 865eb57a | mac | A page could trap the user in endless alert/confirm dialogs | Sources/Kite/Web/WebSecurityChecks.swift:380, 385, 387 |
| 2.14 | 2026-12-01 | 865eb57a | mac | HTTP sign-in sheet did not say which server asked, so another site's request or a crafted realm could mislead | Sources/Kite/Web/WebSecurityChecks.swift:499, 504 |
| 2.17 | 2026-12-01 | 865eb57a | mac | Favicon requests carried cookies and credentials and accepted icons of any size | Sources/Kite/Web/WebSecurityChecks.swift:365, 509 (size; no cookies or credentials) |
| 2.18 | 2026-12-01 | 865eb57a | mac | View-source of a web page turned file: URLs into clickable links | Sources/Kite/Web/WebSecurityChecks.swift:172 |
| 2.20 | 2026-12-01 | 865eb57a 1fc2b762 | mac | Safari layout showed the search terms instead of the address on pages that were not the results page | **feature removed** Safari layout and its address field removed in 7bd8d152 |
| 2.31 | 2026-12-01 | bc0447b1 | mac | Kite's data folder was readable by other users of the Mac | Sources/Kite/Agent/AgentSecurityChecks.swift:261; scripts/agent-test.sh:875 |
| 2.32 | 2026-12-01 | 7b6bbfaf | mac | Any program using the web inspector service could read and script every page, kite://passwords included | Sources/Kite/Agent/AgentSecurityChecks.swift:73, 74, 76 |
| 2.33 | 2026-12-01 | 7b6bbfaf | mac | Camera, microphone and location choices made in a private window were saved to disk | Sources/Kite/Agent/AgentSecurityChecks.swift:83-86 |
| 2.40 | 2026-12-01 | f1d9493e | mac | The full screen hint did not name the site that took the screen | `f1d9493e fullscreen-hint-site` (WebKit only: in the test Chromium refused the page's full screen request) |
| 2.41 | 2026-12-01 | f1d9493e | mac | A frame could reuse another frame's user gesture to ask for full screen | **feature removed** WebKit's native API now enforces activation and iframe policy; the policy is checked at Sources/Kite/Web/PageFullscreenSelfTest.swift:523 |
| 2.45 | 2026-12-01 | 424d2f08 | both | A changed or hijacked filter list could run arbitrary JavaScript on pages | Tests/BlockerKitSmoke/main.swift:2535, 2563, 2581; Sources/Kite/Web/BlockerSelfTest.swift:411 |
| 2.46 | 2026-12-01 | 424d2f08 | both | Filter lists, their includes or redirects could be fetched over plain http | Tests/BlockerKitSmoke/main.swift:2472, 2475 |
| 2.6 | 2026-12-01 | 865eb57a | mac | A web server could open kite:// pages by answering a reload or Back with a redirect | Sources/Kite/Web/WebSecurityChecks.swift:97, 105, 116 (redirect, reload, Back); 126 (real Back still works) |
| 2.7 | 2026-12-01 | 865eb57a | mac | Address bar could show a page's target URL while another document was still on screen (spoofing) | Sources/Kite/Web/WebSecurityChecks.swift:198, 207 |
| 2.8 | 2026-12-01 | 865eb57a | mac | A web page could navigate the tab or a new window to a whole-page data: URL | Sources/Kite/Web/WebSecurityChecks.swift:142, 146 |
| 2.9 | 2026-12-01 | 865eb57a | mac | javascript: could be loaded into a tab showing a kite:// page | Sources/Kite/Web/WebSecurityChecks.swift:133 |
| 7.115 | 2026-12-01 | 865eb57a | mac | A web page could reach a kite:// page through a redirect or reload | SecuritySelfTest.swift:145-151; WebSecurityChecks.swift:97-129 |
| 7.116 | 2026-12-01 | 865eb57a | mac | The address bar showed an address the page chose before it was loaded | WebSecurityChecks.swift:190-214 |
| 7.117 | 2026-12-01 | 865eb57a | mac | The password frame check used a pending URL as the page's origin | WebSecurityChecks.swift:224 and following checks |
| 7.118 | 2026-12-01 | 865eb57a | mac | A page could open the "open in app" prompt without a click | WebSecurityChecks.swift:242-249 |
| 7.119 | 2026-12-01 | 865eb57a | mac | Zoom chosen in a private window was written to disk | WebSecurityChecks.swift:514-519 |
| 7.120 | 2026-12-01 | 865eb57a | mac | Pages could load data: URLs as a whole page | WebSecurityChecks.swift:142-155 |
| 7.121 | 2026-12-01 | 865eb57a | mac | A kite:// or file: link dragged from a page onto tabs or address bar opened | `1fc2b762 dragged-internal-link` |
| 7.122 | 2026-12-01 | 865eb57a | mac | A page could trap the user in endless dialogs | WebSecurityChecks.swift:379-387 (iOS SecurityReviewTests.swift:229) |
| 7.123 | 2026-12-01 | 865eb57a | mac | Favicon requests could send cookies or load without a size limit | `865eb57a icon-cookies` |
| 7.124 | 2026-12-01 | bc0447b1 | mac | Requests without a token could upload a large body to the agent server | AgentSecurityChecks.swift:322-326 |
| 7.125 | 2026-12-01 | bc0447b1 | mac | Web pages could probe the agent server with requests that have no Origin | AgentSecurityChecks.swift:291-316 |
| 7.126 | 2026-12-01 | bc0447b1 | mac | The bridge could hand the token to a fake server on the port | AgentSecurityChecks.swift:351 |
| 7.127 | 2026-12-01 | bc0447b1 | mac | The data folder was readable by other users (0755) | AgentSecurityChecks.swift:261 |
| 7.130 | 2026-12-01 | 7b6bbfaf | mac | Web views of release builds could be inspected from outside | AgentSecurityChecks.swift:73-77 |
| 7.131 | 2026-12-01 | 7b6bbfaf | mac | Camera and microphone choices of private windows were saved to disk | AgentSecurityChecks.swift:86 |
| 2.100 | 2026-12-03 | 42b79a7b | ios | A padlock showed on certificate error pages and mixed-content pages | **feature removed** The iPhone bar has no lock any more, it shows Not Secure for http instead. The iPad address field still shows the lock for every https URL (iOS/Kite/UI/Shared/AddressField.swift:97), so the same defect is present there |
| 2.108 | 2026-12-03 | 01398710 | mac | Clearing all history from the History page, the menu or an agent tool kept what preloading had learned from it | `01398710 clear-history-forgets` |
| 2.69 | 2026-12-03 | 9c00580d | mac | A run with its own data folder used the real profile's cookies and cache | `9c00580d own-data-store` |
| 2.87 | 2026-12-03 | db74d824 | ios | Clear History for all time left the privacy report's sites | `RegressionSettingsTests.testClearingAllHistoryClearsThePrivacyReport` |
| 3.59 | 2026-12-03 | 74a36e93 | both | Synced site names were written to the system log | iOS: **mac-only**:  the logger is in the Mac app (Sources/Kite/Features/LoginSync.swift); iOS logs no synced site names; `74a36e93 log-names` |
| 3.65 | 2026-12-03 | b7248ba4 | mac | Pointer data was keyed by real tab ids and could be written back after Forget | Sources/Kite/Predict/PointerPredictSelfTest.swift:373, :1273 and the forget checks after it |
| 3.8 | 2026-12-03 | 1987ebf7 | mac | With login sync in the build, main-frame navigations lost Global Privacy Control, link-tracking removal and redirect stand-ins | Sources/Kite/Web/BlockerSelfTest.swift:153, :174, :232 |
| 3.80 | 2026-12-03 | 81f1fbac | mac | Search learning could write a file back after Forget | `81f1fbac forget-during-write` |
| 3.135 | 2026-12-04 | b5d84686 | mac | Agents saw full payment card numbers in form fields | `b5d84686 agent-card-numbers` |
| 3.136 | 2026-12-04 | b5d84686 | mac | The agent server accepted requests with duplicate Host, Origin or Authorization headers (last one won) | `b5d84686 duplicate-headers` |
| 3.137 | 2026-12-04 | b5d84686 | mac | The MCP bridge followed redirects, which could carry its token elsewhere | `b5d84686 bridge-redirect` |
| 3.145 | 2026-12-04 | b5d84686 | mac | An agent setting zoom in a private window wrote the site's name to disk | `b5d84686 agent-zoom` |
| 3.146 | 2026-12-04 | b5d84686 | mac | A link from another app opened in the user's private window | `b5d84686 external-link-window` |
| 3.147 | 2026-12-04 | b5d84686 | mac | Another app could make Kite open kite:// or data: addresses | `b5d84686 external-link-schemes` |
| 3.151 | 2026-12-04 | b5d84686 | mac | View Source could send a site's cookies to another site after a redirect | `b5d84686 view-source-redirect` |
| 3.154 | 2026-12-04 | b5d84686 | mac | Other kite:// pages, or a settings page an agent drove, could start imports, change permissions, shields, profiles or the default browser | `b5d84686 settings-commands` |
| 3.155 | 2026-12-04 | b5d84686 | mac | A kite:// page could fetch any address with the profile's cookies through source.fetch | `b5d84686 source-fetch` |
| 3.160 | 2026-12-04 | b5d84686 | mac | Copies of another browser's data were readable by other users of the Mac during an import | `b5d84686 import-copy-mode` |
| 3.162 | 2026-12-04 | b5d84686 | mac | Reader mode kept the article's iframes, forms and scripts | `b5d84686 reader-embeds` |
| 3.165 | 2026-12-04 | b5d84686 | mac | Private windows inherited camera, microphone and location permissions given in normal windows | `b5d84686 private-permissions` |
| 3.166 | 2026-12-04 | b5d84686 | mac | A remembered permission let a page in no window use the camera or location silently | `b5d84686 hidden-page-permission` (webkit only) |
| 3.169 | 2026-12-04 | b5d84686 | mac | Typing in a private window sent every keystroke to the search engine and opened connections to guessed sites | `b5d84686 private-typing` |
| 3.170 | 2026-12-04 | b5d84686 | mac | Addresses with fraction slashes, full-width dots, invisible marks or other mixed scripts were shown as if genuine | `b5d84686 lookalike-hosts` (checks URLDisplay.displayHost; URLDisplay.parts no longer gets punycode on macOS 27.2 (new bug, see report: real IDN names show as m%c3%bcnchen.com)) |
| 3.173 | 2026-12-04 | b5d84686 | mac | After Kite opened a local file or data page itself, a web page could use that permission for another file | `b5d84686 pending-internal-load` |
| 3.176 | 2026-12-04 | b5d84686 | mac | The Vertical address pill showed credentials and raw look-alike names, and judged security by http alone | `b5d84686 vertical-pill` (webkit only) |
| 3.177 | 2026-12-04 | b5d84686 | mac | The command bar's address field showed a page's credentials and its uncommitted address | `b5d84686 command-bar-address` |
| 3.178 | 2026-12-04 | b5d84686 | mac | The Vertical layout's download card and menu listed private downloads in normal windows and the reverse | `b5d84686 vertical-downloads` |
| 3.183 | 2026-12-04 | b5d84686 | mac | The Vertical page menu said a page with a bad certificate or mixed content was secure | `b5d84686 vertical-page-menu` (webkit only) |
| 3.184 | 2026-12-04 | b5d84686 | mac | A certificate exception accepted in a private window stayed after it closed | `b5d84686 private-certificate` |
| 3.185 | 2026-12-04 | b5d84686 | mac | Return or Space pressed by accident launched another app from a web page | `b5d84686 external-app-default` |
| 3.186 | 2026-12-04 | b5d84686 | mac | Allowing a site to open another app in a private window was remembered for normal windows | `b5d84686 external-app-private` |
| 3.189 | 2026-12-04 | b5d84686 | mac | A download could write through a dangling symlink placed in Downloads | `b5d84686 symlinked-download` |
| 3.190 | 2026-12-04 | b5d84686 | mac | Invisible right-to-left marks in download names hid the real file type | Sources/Kite/Web/WebSecurityChecks.swift:466 |
| 3.191 | 2026-12-04 | b5d84686 | mac | Finishing a private download announced its path to every app | `b5d84686 private-download-notice` (webkit only: on Chromium the private download never finishes (new bug, see report)) |
| 3.192 | 2026-12-04 | b5d84686 | mac | Closing the last private window left its downloads in memory and running | `b5d84686 private-downloads-end` |
| 3.193 | 2026-12-04 | b5d84686 | mac | Cmd-click on a crafted link could open file:, data: or javascript: addresses in a new top-level tab | `b5d84686 command-click-schemes` (guard is in the WebKit delegate, seen failing there; also runs on Chromium) |
| 3.194 | 2026-12-04 | b5d84686 | mac | A Peek could be opened for a non-web address | `b5d84686 peek-schemes` (guard is in the WebKit delegate, seen failing there; also runs on Chromium) |
| 3.195 | 2026-12-04 | b5d84686 | both | A synced record for one site could set another site's cookies or storage | iOS: duplicate: 3.195 in gap-privacy.tsv code shared with the Mac, no iOS part of its own; tested there: LoginSyncSmoke foreignPayload; `LoginSyncSmoke foreignPayload` |
| 3.199 | 2026-12-04 | b5d84686 | mac | The data folder could be readable by others for a moment, and a symlink there had its target's mode changed | `b5d84686 symlinked-folder` |
| 3.119 | 2026-12-07 | d12373ff | mac | Any kite:// page could list and act on downloads | Sources/Kite/Web/WebSecurityChecks.swift:297; Sources/Kite/App/SettingsSelfTest.swift:368 |
| 3.21 | 2026-12-07 | 63761a26 | mac | After Kite quit, the MCP bridge could send its access token to another program that took the port | `63761a26 bridge-after-quit` |
| 3.22 | 2026-12-07 | 63761a26 | mac | A launch argument could run the user's real profile hidden and off-screen in shipping builds | **untestable**:  The rule is in the release-only #else of AppDelegate.isTestBackground, never compiled into the debug app the tests run; seam: a function of (asked, test build, own data folder) |
| 3.23 | 2026-12-07 | 63761a26 | mac | KITE_BENCH=1 on a shipping build turned session saving off and could write private windows into the real session | **untestable**:  Bench.enabled is a compile-time constant of release builds; seam: a function of (test build, environment) |
| 3.24 | 2026-12-07 | 63761a26 | mac | Bench runs with KITE_PROFILE_DIR migrated on every launch and deleted the user's real login-sync state, and wrote to ~/Downloads | `63761a26 bench-folder` |
| 3.26 | 2026-12-07 | 63761a26 | mac | History cleared just before Cmd-Q stayed on disk; the last visits could be lost | `63761a26 quit-clears-history` |
| 3.31 | 2026-12-07 | 63761a26 | mac | An upload in flight could store usage data under the old id after Delete shared data | `63761a26 delete-while-sending` |
| 3.33 | 2026-12-07 | 63761a26 | mac | Saved pages (web archives with scripts) had no download quarantine, so Gatekeeper never checked them | `63761a26 saved-page-quarantine` |
| 3.37 | 2026-12-07 | 63761a26 | mac | A preloaded page could receive another site's session storage if the source tab had moved on | `63761a26 storage-of-another-origin` (webkit only) |
| 3.44 | 2026-12-07 | 63761a26 | mac | The link status bubble showed credentials, so https://bank.com@evil.example read as bank.com | `63761a26 status-bubble-sign-in` |
| 3.46 | 2026-12-07 | 63761a26 | mac | A Peek showed no address, so a link could pass another site's page off as the opener's | `63761a26 peek-host` |
| 3.53 | 2026-12-07 | 63761a26 | mac | Agents' page load times fed the preloader's learning | `63761a26 agent-load-times` |
| 3.201 | 2026-12-08 | c2446b9a | mac | After Show password, an agent's snapshot contained the saved password | `c2446b9a revealed-password-snapshot` |
| 3.202 | 2026-12-08 | c2446b9a | mac | An agent could take a screenshot or PDF showing a filled saved password in clear text | `c2446b9a revealed-password-picture` (screenshot and save_pdf) |
| 3.209 | 2026-12-08 | c2446b9a | mac | Video downloads sent a site's captured sign-in headers to other servers, also after redirects | `c2446b9a video-headers-origin` (direct and redirected) |
| 3.210 | 2026-12-08 | c2446b9a | mac | Video downloads sent SameSite=Lax/Strict cookies to other sites | `c2446b9a video-samesite-cookies` |
| 3.214 | 2026-12-08 | c2446b9a | both | localStorage values kept only on this device were uploaded | iOS: duplicate: 3.214 in gap-security.tsv code shared with the Mac, no iOS part of its own; tested there: LoginSyncSmoke "the item kept on A only is not sent with it" Tests/LoginSyncSmoke/main.swift; reached through an item left from a replaced session; `LoginSyncSmoke "the item kept on A only is not sent with it"` (Tests/LoginSyncSmoke/main.swift; reached through an item left from a replaced session) |
| 3.222 | 2026-12-08 | c2446b9a | mac | Clear browsing data dropped the whole download list whatever the time range | `c2446b9a clear-downloads-range` |
| 3.223 | 2026-12-08 | c2446b9a | mac | Clear browsing data reported success before history was deleted; quitting could keep it | Sources/Kite/Model/AppSideSelfTest.swift:300-318 (awaited clear on the store's queue) |
| 3.225 | 2026-12-08 | c2446b9a | mac | A test run naming a profile opened that real profile's cookies | `c2446b9a test-run-store` (starts a second background Kite with -KiteProfile <random id>) |
| 3.226 | 2026-12-08 | c2446b9a | mac | Usage or model sharing turned off during an upload didn't stop the rest | `c2446b9a sharing-off-stops-upload` (uploads caught in the process, none leaves the Mac) |
| 3.231 | 2026-12-08 | c2446b9a | both | A crafted international domain name crashed Kite | iOS: **mac-only**:  iOS does not use the punycode decoder; `c2446b9a punycode-overflow` (without the fix the process crashes) |
| 4.32 | 2026-12-08 | ad2ca3f7 | ios | All tabs, private ones too, could be inspected from a connected Mac | iOS/KiteTests/WebInspectorTests.swift:12 |
| 4.36 | 2026-12-08 | 46ec2b54 | ios | "Remove Synced Data" left the synced passwords in iCloud | `RegressionPasswordSyncTests.testRemoveSyncedDataTakesThePasswordsToo` |
| 4.37 | 2026-12-08 | a1a94fb5 | ios | Private tabs didn't lock when only their scene went to the background | iOS/KiteUITests/TabFeaturesUITests.swift:155 |
| 4.38 | 2026-12-08 | a1a94fb5 | ios | A field stayed in editing behind the private lock | `RegressionPrivateLockTests.testLockingEndsEditing` |
| 4.40 | 2026-12-08 | b5d8aaea | ios | The private lock's cover outlived its closed window | `RegressionPrivateLockTests.testAClosedWindowsCoverGoesWithIt` |
| 4.41 | 2026-12-08 | 15cb9a33 | both | Ad frames without a card number field were offered saved cards | iOS: covered: SecurityReviewTests.testCardsInAnotherSitesFrame iOS side; fails without the fix; `15cb9a33 foreign-frame-cards` (webkit only) |
| 4.42 | 2026-12-08 | 15cb9a33 | mac | Card name and expiry could be filled into another site's frame without Touch ID | **untestable**:  Since 4.41 a name/expiry field alone is never offered in a foreign frame, so the sign-in guard in AutofillManager.fill cannot be reached by itself; seam: call that guard with a frame and fields directly |
| 4.47 | 2026-12-08 | 8d40d8d2 | both | The sync state file held the digest key, so passwords could be guessed from it | Tests/PasswordSyncSmoke/main.swift:547-565; Sources/Kite/Passwords/PasswordSyncSelfTest.swift:203 |
| 4.53 | 2026-12-08 | bad7c79a | mac | Removing synced passwords removed only the current profile's zone | **untestable**:  The branch for another profile always talks to real CloudKit (CloudKitTransport.deleteAll); with the test folder (-KiteLoginSyncFolder) PasswordSync.isAvailable is true in every profile, so it is never taken. Needs a seam: removeRemoteData using a test transport while acting as a named profile. PasswordSyncSelfTest covers the default profile. |
| 4.57 | 2026-12-08 | 50019fe8 | ios | Removing synced passwords left sync on, which uploaded them again | `RegressionPasswordSyncTests.testRemovingTheSyncedPasswordsTurnsTheirSyncOff` |
| 4.67 | 2026-12-08 | 30b887dc | mac | A page's rel=next link to another site was loaded hidden with cookies | `30b887dc rel-next-other-site` |
| 4.69 | 2026-12-08 | 30b887dc | mac | Mouse-down on any cross-site link loaded it before the click | `30b887dc press-other-site` |
| 4.70 | 2026-12-08 | 49b6acdc | ios | Cross-site links were loaded hidden with cookies | iOS/KiteTests/PredictLinkTests.swift:211,234,294 |
| 4.71 | 2026-12-08 | 49b6acdc | ios | A page could pose as a search page to have its links loaded | iOS/KiteTests/PredictLinkTests.swift:200 |
| 4.74 | 2026-12-08 | 49b6acdc | ios | The address pill could show a page-chosen title (spoofing) | iOS/KiteTests/SecurityReviewTests.swift:24,36,56 |
| 4.75 | 2026-12-08 | 49b6acdc | both | Address autofill filled invisible, covered or far-away fields | iOS/KiteTests/AutofillTests.swift:299; Sources/Kite/Autofill/AutofillSelfTest.swift:130 |
| 4.76 | 2026-12-08 | 49b6acdc | ios | Files opened from other apps could run scripts and read other files | iOS/KiteTests/SecurityReviewTests.swift:114,156 |
| 4.77 | 2026-12-08 | 49b6acdc | ios | kite://open and intents accepted non-web schemes | iOS/KiteTests/SecurityReviewTests.swift:70,83 |
| 4.78 | 2026-12-08 | 49b6acdc | ios | Cards were offered in another site's frame | iOS/KiteTests/SecurityReviewTests.swift:268 (function level) |
| 4.79 | 2026-12-08 | 49b6acdc | ios | Leftover password exports stayed on disk | iOS/KiteTests/SecurityReviewTests.swift:180 |
| 4.81 | 2026-12-08 | 49b6acdc | ios | A background tab's dialog appeared over another site | iOS/KiteTests/SecurityReviewTests.swift:229 |
| 4.83 | 2026-12-08 | 49b6acdc | ios | Preloaded sites that were never opened left cookies | iOS/KiteTests/SecurityReviewTests.swift:319 |
| 4.84 | 2026-12-08 | 49b6acdc | ios | Test launch hooks were present in Release builds | `RegressionReleaseTests.testLaunchHooksAreOnlyInTestBuilds` (a check of the sources (#if DEBUG around every hook), not of a Release binary) |
| 4.85 | 2026-12-08 | 49b6acdc | ios | Learned-prediction and autofill folders went into device backups | iOS/KiteTests/SecurityReviewTests.swift:279 |
| 4.86 | 2026-12-08 | 49b6acdc | ios | Clear History kept the downloads list | iOS/KiteTests/SecurityReviewTests.swift:287 |
| 7.164 | 2026-12-08 | c2446b9a | mac | Video headers and cookies captured from one site were sent to another origin, also through redirects | duplicate: c2446b9a video-headers-origin same as 3.209 |
| 7.168 | 2026-12-08 | c2446b9a | mac | SameSite cookies went with cross-site video requests | duplicate: c2446b9a video-samesite-cookies same as 3.210 |
| 7.186 | 2026-12-08 | c2446b9a | mac | Damaged filter rules or punycode hosts could read out of bounds or overflow | `c2446b9a damaged-filter-rules` (the real kite-filter-tool; its punycode half is 3.231) |
| 7.187 | 2026-12-08 | c2446b9a | mac | Models kept uploading after consent was withdrawn | duplicate: c2446b9a sharing-off-stops-upload same as 3.226 |
| 4.109 | 2026-12-09 | bc8e8bc9 | both | Some tracking parameters stayed in addresses | Tests/BlockerKitSmoke/main.swift:2050; iOS/KiteTests/LinkTrackingTests.swift:21 |
| 4.113 | 2026-12-09 | bc8e8bc9,aeeb7fbf | both | A hidden preload followed redirects to another site | iOS: covered: PredictLinkTests.testLinkPageRedirectingToAnotherSiteIsDropped iOS side; fails without the fix; **present**: bc8e8bc9 preload-cross-site-redirect WebKit: tested, seen failing without the fix. Chromium: bug exists today (4 of 4 runs): Preloader.isSafeNavigation is only asked from WebKit's navigation policy (TabWebDelegate). Chromium case kept in docs/known-bugs/preload-redirect.swift.txt, not in cases. |
| 4.87 | 2026-12-09 | 82d1a9b7 | ios | A hardware keyboard still reached private pages under the lock | `RegressionPrivateLockTests.testTheLockTakesTheKeyboard` |
| 4.126 | 2026-12-10 | 908ad193 | mac | A slow HTTPS site fell back to http for the whole session | Sources/Kite/Web/PrivacySelfTest.swift:166-172 |
| 4.127 | 2026-12-10 | 970026c4 | ios | A slow HTTPS site fell back to http for the whole session | `RegressionPageTests.testASlowSiteThatSpeaksTLSStaysOnHTTPS` (needs DNS for localtest.me (127.0.0.1), skipped without it) |
| 7.194 | 2026-12-10 | 908ad193 | both | HTTPS-First sent sites back to plain http too easily | PrivacySelfTest.swift:140-161; NavigationProtectionsTests.swift:75 |
| 4.148 | 2026-12-14 | 6d1d1d77 | mac | "Visit anyway" in a private window applied to normal windows and survived it | Sources/Kite/Agent/AgentSecurityChecks.swift:93,96 |
| 4.149 | 2026-12-14 | 6d1d1d77 | both | HTTPS exceptions of private browsing survived it | Sources/Kite/Agent/AgentSecurityChecks.swift:96; iOS/KiteTests/TabUnloadingTests.swift:47 |
| 4.164 | 2026-12-14 | 6d1d1d77 | mac | Clearing history said it worked when it failed, and rows stayed recoverable on disk | `6d1d1d77 clear-history-failure` |
| 4.167 | 2026-12-14 | 6d1d1d77 | mac | The passkey log named private-window hosts and outlived Clear History | Sources/Kite/Passkeys/PasskeySelfTest.swift:250,309 |
| 4.168 | 2026-12-14 | 6d1d1d77 | mac | The passkey relay used the address being loaded, not the page's own | `6d1d1d77 passkey-committed-page` (webkit only) |
| 4.172 | 2026-12-14 | 6d1d1d77 | mac | Favicon requests could go to unrelated sites or plain http | Sources/Kite/Web/WebSecurityChecks.swift:359 (redirects untested) |
| 4.174 | 2026-12-14 | 6d1d1d77 | mac | The History and Bookmarks pages contacted sites for icons | `6d1d1d77 list-icons-stay-local` |
| 4.182 | 2026-12-14 | 6d1d1d77 | ios | Closing private tabs in one window ended the private session of another | iOS/KiteTests/TabUnloadingTests.swift:47 |
| 4.183 | 2026-12-14 | 6d1d1d77 | ios | Passwords were offered and saved on sites with a bypassed certificate | `RegressionPasswordTests.testNoPasswordsOnASiteWithABypassedCertificate` |
| 4.187 | 2026-12-14 | 6d1d1d77 | ios | A stored download name with a path could delete outside the folder | `RegressionStoreTests.testASavedDownloadNeverPointsOutsideTheFolder` |
| 4.188 | 2026-12-14 | 6d1d1d77 | ios | The picture of a tab closed in another group stayed on disk | `RegressionStoreTests.testClosingATabInAnotherGroupDeletesItsPicture` |
| 4.212 | 2026-12-16 | fbd8c6fd | mac | The outgoing page was visible under another tab's address | Sources/Kite/App/PerfSelfTest.swift:163,197-200 |
| 5.36 | 2026-12-18 | ec948e5c | mac | Console lines of one of Kite's own pages could reach an agent while the tab was leaving that page | `ec948e5c own-page-console` (WebKit only) |
| 5.45 | 2026-12-18 | cd0d362b | mac | A page could collect a saved password with a login form the user cannot see (transparent, clipped, off the page) | Sources/Kite/Passwords/PasswordSelfTest.swift:142; Sources/Kite/Passwords/PasswordSelfTest.swift:136 |
| 5.46 | 2026-12-18 | cd0d362b | mac | A page's focus() or made-up mouse events opened the saved logins list | Sources/Kite/Passwords/PasswordSelfTest.swift:193; Sources/Kite/Passwords/PasswordSelfTest.swift:195 |
| 5.47 | 2026-12-18 | cd0d362b | mac | A click or Enter meant for the page picked a login from a list that had just appeared under the pointer | Sources/Kite/Passwords/PasswordSelfTest.swift:235; Sources/Kite/Passwords/PasswordSelfTest.swift:245 |
| 5.67 | 2026-12-18 | 12f8eacd | mac | A password in an address (user:password@) was kept in history, the session file, the reading list and the journal | Sources/Kite/Model/AppSideSelfTest.swift:154; Sources/Kite/Model/AppSideSelfTest.swift:188; Sources/Kite/Model/AppSideSelfTest.swift:186 |
| 7.208 | 2026-12-18 | 12f8eacd | mac | Passwords inside addresses were stored in history, session, reading list and bookmarks | AppSideSelfTest.swift:139-194 |
| 5.37 | 2026-12-21 | 62adfeb4 | mac | get_html gave the agent a saved password when the page mirrors the field into its value attribute (React does) | Sources/Kite/Agent/AgentSecurityChecks.swift:162 |
| 5.38 | 2026-12-21 | 62adfeb4 | mac | An agent could guess a saved password one character at a time with selectors such as input[value^=a] | Sources/Kite/Agent/AgentSecurityChecks.swift:167 |
| 5.40 | 2026-12-21 | 62adfeb4 | mac | Agent-driven kite:// pages could change telemetry sharing, password sync and the passkey setting | Sources/Kite/Web/PrivacySelfTest.swift:108 |
| 5.60 | 2026-12-21 | 62adfeb4 | mac | The bookmark bubble saved user:password@ of an address in the bookmarks | Sources/Kite/UI/Brave/BraveSelfTest.swift:244 |
| 5.61 | 2026-12-21 | 62adfeb4 | mac | Bookmark All Tabs saved user:password@ of addresses | `62adfeb4 bookmark-all-sign-in` |
| 7.233 | 2026-12-21 | 62adfeb4 | mac | The bookmark bubble and Bookmark All Tabs saved a password inside the address | duplicate: 62adfeb4 bookmark-all-sign-in same bug as row 5.61 |
| 7.239 | 2026-12-21 | 62adfeb4 | mac | A kite:// page driven by an agent could change telemetry consent and password sync | PrivacySelfTest.swift:105-107 |

## Settings

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.121 | 2026-11-29 | cb02254c | mac | In the Safari look the import row's icon and button landed in the label column | **feature removed** The settings page has one look for all layouts now (Sources/Kite/App/SettingsSelfTest.swift:1375); the Safari look was removed |
| 1.30 | 2026-11-29 | e9393900 | mac | An absurd stored setting (sleep minutes, history limit) overflowed and crashed | `e9393900 history-limits` (Without the fix the run crashes. The sleep-minutes half is already checked by SecuritySelfTest ("sleepTabsAfterMinutes is clamped"); by reading, that check was not run without the fix) |
| 1.91 | 2026-11-29 | c8778817 | mac | Section links in the settings tab did nothing | Sources/Kite/App/SettingsSelfTest.swift:347-349 and the navigation click in the per-layout loop (:1511) |
| 1.92 | 2026-11-29 | 24b9ee21 | mac | Test runs changed the user's real settings | `24b9ee21 own-defaults` (Proven with a copy of the app under a made-up bundle id, so the real settings were never at risk) |
| 1.94 | 2026-11-29 | 5c316fb2 | mac | The settings page overflowed and its navigation was unusable in a narrow window | Sources/Kite/App/SettingsSelfTest.swift:1661-1680 |
| 1.142 | 2026-11-30 | af346589 | mac | A leftover vertical-tabs setting could still change the layout after the feature was removed | `af346589 removed-setting` (WebKit run only: it launches another Kite) |
| 2.19 | 2026-12-01 | 865eb57a | mac | Page zoom chosen in a private window was written to the settings with the host name | Sources/Kite/Web/WebSecurityChecks.swift:516-519 |
| 3.156 | 2026-12-04 | b5d84686 | mac | A clear-browsing-data range of a huge or infinite number of hours crashed Kite | `b5d84686 clear-hours` (Without the fix the run crashes) |
| 3.228 | 2026-12-08 | c2446b9a | mac | Enter in a settings dialog pressed Cancel | `c2446b9a dialog-enter` |
| 4.30 | 2026-12-08 | c83b0080 | ios | A tapped suggestion ignored a search keyword | `RegressionPageTests.testATappedSuggestionUsesItsSearchKeyword` |
| 4.34 | 2026-12-08 | 0f5150ba | ios | Clear History never finished on iOS 27.1 | iOS/KiteTests/SettingsTests.swift:142; iOS/KiteTests/SiteDataTests.swift:37 |
| 4.35 | 2026-12-08 | ebef6b69 | ios | The password sync switch in Settings went stale after a change elsewhere | `RegressionPasswordSyncTests.testSettingsHearsWhatPasswordSyncDoes` |
| 4.5 | 2026-12-08 | 4d3b3a67 | ios | Settings footers jumped or came and went | `RegressionSettingsTests.testAFootersNewTextComesWithTheRows` (with the old code UIKit stops the test: a snapshot applied inside another) |
| 4.60 | 2026-12-08 | b15ba114 | mac | Manage bookmarks and Terms threw the user out of Settings into new tabs | Sources/Kite/App/SettingsSelfTest.swift:1592-1602 |
| 6.28 | 2026-12-08 | e1cd4dcd | mac | Imported bookmarks were nowhere to be seen in Horizontal: the bookmarks bar was off by default | Sources/Kite/UI/Brave/BraveSelfTest.swift:894,898,902 |
| 7.176 | 2026-12-08 | c2446b9a | mac | Clear browsing data removed all downloads whatever the time range, and history deletion was not awaited | `61a85a81 clear-downloads-range` |
| 4.147 | 2026-12-14 | 81377f97 | mac | Arrow keys, focus and Escape broken in history and bookmark menus | Sources/Kite/App/SettingsSelfTest.swift:227,273 |
| 7.211 | 2026-12-18 | 12f8eacd | mac | Clearing the last hour deleted a page's older visits too | AppSideSelfTest.swift:300-318 |
| 5.83 | 2026-12-19 | c3f45a2c | mac | Settings showed cookie banner and disguised tracker blocking as on while the ad blocker was off | Sources/Kite/App/SettingsSelfTest.swift:1560 |
| 7.220 | 2026-12-19 | c3f45a2c | mac | Link cleaning, cookie and disguised-tracker switches looked on but did nothing with ad blocking off | `c3f45a2c blocker-switches` (Link cleaning now works without the blocker by design) |
| 7.234 | 2026-12-21 | 62adfeb4 | mac | The bookmark bubble could file a bookmark in the wrong folder | BraveSelfTest.swift:247 |
| 7.38 | 2026-12-21 | 357e59b2 | mac | The Browser engine settings opened a second menu page and showed no download progress | SettingsSelfTest.swift:836-910 |

## Sidebar and toolbar

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.114 | 2026-11-29 | 48ad0b6c | mac | Short names in Safari's favorites bar were cut off | **feature removed** The Safari layout was removed; Horizontal and Vertical remain |
| 1.37 | 2026-11-29 | 3e99f4f2 | mac | The tab hover card came after 1 s instead of 0.5 s | `3e99f4f2 hover-card-delay` |
| 1.39 | 2026-11-29 | 3e99f4f2 | mac | The Shields "Global Settings" pill had square corners | **feature removed** ShieldsPanel deleted in 36e749ad |
| 1.46 | 2026-11-29 | f5e3fc4c | mac | Crash (use after free) when the space editor, split view or commands outlived a layout switch | `f5e3fc4c editor-outlives` (Without the fix the run crashes. Proven for the space editor; a split is open during the switch, but its and the commands' weak references were not taken out) |
| 1.55 | 2026-11-29 | f5e3fc4c | mac | Pinned folders jumped when tabs above them were pinned, unpinned or moved | Sources/Kite/UI/Arc/ArcSelfTest.swift:196-198 and :573-575 |
| 1.57 | 2026-11-29 | f5e3fc4c | mac | The space editor rewrote the space and saved at each colour change | Sources/Kite/Model/SpacesSelfTest.swift:155-160 |
| 1.86 | 2026-11-29 | 15a251a5 | mac | A bubble shown again after closing misbehaved: its observers were not set up again | `15a251a5 bubble-again` |
| 7.98 | 2026-12-01 | a9b1b212 | mac | Sidebar and vertical tabs still offered in layouts that should not have them | BraveSelfTest.swift:504-510; ParitySelfTest.swift:481,539 |
| 2.110 | 2026-12-03 | 54e66bb0 | mac | Bright content in the middle of a dark page lit up the sidebar | Sources/Kite/UI/Arc/ArcSelfTest.swift:1192-1200 (brightCenter) |
| 6.17 | 2026-12-03 | 54e66bb0 | mac | A bright thing in the middle of a dark page turned the whole colorful sidebar bright | `54e66bb0 bright-middle` (Two layers guard this (page script and edge pixels); it fails when both read the middle, passes with only one taken out) |
| 3.181 | 2026-12-04 | b5d84686 | mac | Choosing an item from a Vertical menu after its window had closed crashed Kite | `b5d84686 menu-after-chrome` (Without the fix the run crashes) |
| 3.182 | 2026-12-04 | b5d84686 | mac | VoiceOver couldn't press the Vertical layout's icon buttons | `b5d84686 icon-button-press` |
| 3.93 | 2026-12-06 | f5f7308d | mac | Horizontal tabs that hadn't loaded yet showed no icon | `f5f7308d sleeping-icon` |
| 3.127 | 2026-12-08 | e1cd4dcd | mac | With Show bookmarks bar on and no bookmarks an empty bar was shown | Sources/Kite/UI/Brave/BraveSelfTest.swift:894 |
| 3.130 | 2026-12-08 | 8f0bf5d2 | mac | The click that brought a window forward hit the wrong sidebar row, because rows moved during the click | `8f0bf5d2 activating-click` |
| 4.130 | 2026-12-11 | c599258e | mac | Some tabs had an invisible icon | `c599258e blank-icon` |
| 4.135 | 2026-12-14 | fefa830a | mac | Rows jumped back and forth while dragging a tab | Sources/Kite/UI/Arc/ArcSelfTest.swift:84,957-963 |
| 4.139 | 2026-12-14 | 82ab147d | mac | Pages using modern CSS colours gave the wrong sidebar text colour | **feature removed** sampling rebuilt; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:637-642 covers the new code |
| 4.140 | 2026-12-14 | 82ab147d | mac | Sidebar didn't follow turning website dark mode on or off | `82ab147d dark-switch` |
| 4.141 | 2026-12-14 | 02e617a3 | mac | Sidebar labels washed out over mid-tone or video pages | **feature removed** replaced by the new glass; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:364,482 |
| 4.179 | 2026-12-14 | 6d1d1d77 | mac | A darkened site with a white theme colour got a light sidebar | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:671-674 |
| 4.195 | 2026-12-14 | 0b53a96a | mac | Sidebar darkened over a subtle gradient | **feature removed** sampling rebuilt; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:652 |
| 4.196 | 2026-12-14 | 0b53a96a | mac | A narrow sidebar hid reload and search | Sources/Kite/UI/Arc/ArcSelfTest.swift:1200-1213 |
| 4.197 | 2026-12-14 | 93cad989 | mac | The previous tab's dark-page text colour stayed over a white loading page | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:567,610-623 |
| 4.198 | 2026-12-14 | 93cad989 | mac | A dark theme colour on a white page gave unreadable labels | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:584 |
| 7.54 | 2026-12-14 | 82ab147d | mac | Colorful sidebar showed light text on a wrong ground for pages using color(srgb ...) | ArcGlassSelfTest.swift:637-642 |
| 4.202 | 2026-12-15 | b6d531ad | mac | Sidebar stayed graphite on dark pages | **feature removed** rebuilt; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:671-677 |
| 4.206 | 2026-12-15 | 1ae47d45 | mac | A light page with a dark banner turned the sidebar dark | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:659 |
| 4.207 | 2026-12-15 | 7d44b4cc,95704b75 | mac | Labels were unreadable where a dark hero met a white article | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:380,408,434 |
| 4.208 | 2026-12-15 | 7d44b4cc,95704b75 | mac | Label colours were wrong after scrolling stopped | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:423-443 |
| 7.61 | 2026-12-15 | b6d531ad | mac | Page colors in the sidebar were crushed to graphite | ArcGlassSelfTest.swift:259,328 |
| 7.62 | 2026-12-15 | 1ae47d45 | mac | Sidebar flipped to dark on a light page with a dark banner | ArcGlassSelfTest.swift:659-661 |
| 4.216 | 2026-12-16 | 7fd434f1,3758f3cf | mac | Lines, bands and stale shades in the colourful sidebar | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:260,423-424 |
| 6.46 | 2026-12-16 | 3758f3cf | mac | The colorful sidebar showed hard lines and bands | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:260,424,481 |
| 6.47 | 2026-12-16 | 3758f3cf | mac | The sidebar flipped between white and black on its own | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:391,399,545 |
| 6.48 | 2026-12-16 | 3758f3cf | mac | Tab titles in the colorful sidebar were hard to read on some pages | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:261,364,434,482 |
| 6.49 | 2026-12-16 | 3758f3cf | mac | The sidebar color followed scrolling and tab switches late | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:423,443,567,568 |
| 7.45 | 2026-12-19 | 022e89f2 | mac | Toolbar icons in Horizontal were unevenly spaced | `022e89f2 toolbar-gaps` |
| 5.109 | 2026-12-21 | b7c258e5 | mac | With a split view the sidebar took the color of the focused pane instead of the pane beside it, and changed with each focus | Sources/Kite/UI/Shared/SplitSelfTest.swift:318; Sources/Kite/UI/Shared/SplitSelfTest.swift:332 |
| 5.129 | 2026-12-21 | 53bcf130 | mac | Page-colored sidebar: unreadable labels where the page's edge is a picture its styles do not show | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:511 |
| 5.130 | 2026-12-21 | 53bcf130 | mac | Page-colored sidebar: bands and lines, and all rows changing at once, while a page scrolled | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:391; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:424 |
| 5.87 | 2026-12-21 | e1e3c86b | mac | Sidebar text, New Tab and light group names were too pale to read in some color modes | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:320; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:324; Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:329 |
| 7.15 | 2026-12-21 | 53bcf130 | mac | Tabs and groups scrolled visibly behind the address pill | ArcSelfTest.swift:1494-1500 |
| 7.16 | 2026-12-21 | 53bcf130 | mac | A frosted line showed between the sidebar and the page | ArcGlassSelfTest.swift:260,424 |
| 7.235 | 2026-12-21 | 62adfeb4 | mac | The colorful sidebar stopped following a page after switching away and back quickly | ArcGlassSelfTest.swift:581 |
| 7.236 | 2026-12-21 | 62adfeb4 | mac | The colorful sidebar lagged a frame behind while scrolling | ArcGlassSelfTest.swift:423,443 |
| 7.246 | 2026-12-21 | 62adfeb4 | mac | Sidebar color did not change after a click, key or fade on the page | ArcGlassSelfTest.swift:687-702 |
| 7.43 | 2026-12-21 | 539640ee | mac | With no tab open the window showed an off-centre bar on a bare page | `539640ee empty-window` |
| 5.139 | 2026-12-22 | d3175e7a | mac | With forced dark mode the page-colored sidebar still took the site's light colors | `d3175e7a dark-ground` |
| 5.140 | 2026-12-24 | caca31d9 | mac | Black text on a black sidebar while a sleeping tab loaded | Sources/Kite/UI/Arc/ArcGlassSelfTest.swift:620 |
| 7.8 | 2026-12-24 | caca31d9 | mac | Colorful sidebar text unreadable while a not-loaded tab was loading | ArcGlassSelfTest.swift:620-623 |
| 5.151 | 2026-12-25 | e9af5dd7 | mac | 'Memory usage:' was cut off in the tab hover card | Sources/Kite/Predict/PointerPredictSelfTest.swift:1752 |
| 7.12 | 2026-12-25 | e9af5dd7 | mac | Tab hover card showed a wrong memory number for Chromium tabs and cut "Memory usage:" off | ChromiumParitySelfTest.swift:736-740; PointerPredictSelfTest.swift:1752 |

## Speed and memory

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.125 | 2026-11-29 | b82d8e2b | both | Each window.open check against popup rules took 2.6 ms | iOS: duplicate: 1.125 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: b82d8e2b popup-rules-by-site; `b82d8e2b popup-rules-by-site` |
| 1.134 | 2026-11-29 | 66428ea8 | mac | Typing in the Safari layout's address field was slow: suggestion rows rebuilt 2-3 times a key | **feature removed** The Safari layout was removed |
| 1.135 | 2026-11-29 | 116a2ed4 | both | The ad blocker slowed each page load (about 44 ms) because every document parsed all generic hiding rules | iOS: duplicate: 1.135 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: 116a2ed4 generic-rules-apart generic rules are left out of the lists WebKit applies to every page; the load time itself is not measured; `116a2ed4 generic-rules-apart` (generic rules are left out of the lists WebKit applies to every page; the load time itself is not measured) |
| 1.136 | 2026-11-29 | 0b2def98 | mac | An idle New Tab page used about 35 MB extra for a spare web process | Sources/Kite/App/PerfSelfTest.swift:680-683 |
| 1.29 | 2026-11-29 | e9393900 | mac | Tab sleep unloaded visible split panes and tabs an agent was using | `e9393900 agents-tab-stays` |
| 1.33 | 2026-11-29 | e9393900 | mac | Typing in the address bar or opening bookmark menus hit the disk again for every site without an icon | `e9393900 missing-icon-remembered` |
| 1.34 | 2026-11-29 | e9393900 | mac | Closed windows and panels left dead observers in the stores | `e9393900 dead-observers` (the drop of dead owners; the check that windows leave no handler was not taken out separately) |
| 1.58 | 2026-11-29 | f5e3fc4c | mac | Importing, saving and Finder-like discovery read files on the main thread and froze the window | `f5e3fc4c import-off-main` (the import; saving and other file reads are not covered) |
| 1.59 | 2026-11-29 | f5e3fc4c | mac | The password bubble's event monitor and window, Task Manager rows and hidden space rows leaked | `f5e3fc4c password-bubble-freed; f5e3fc4c task-manager-rows; f5e3fc4c hidden-space-rows` |
| 1.62 | 2026-11-29 | f5e3fc4c | mac | A large history import blocked other history work in one long transaction | `f5e3fc4c import-in-steps` |
| 1.70 | 2026-11-29 | 15a251a5 | mac | Each blocked request relaid out the toolbar, slowing pages with many ads | **feature removed** The toolbar no longer shows a blocked count |
| 1.84 | 2026-11-29 | 15a251a5 | mac | Tab icons were redrawn at each strip update | `15a251a5 favicon-drawn-once` |
| 1.87 | 2026-11-29 | 15a251a5 | mac | Opening the bookmarks menu built all submenus and icons at once | `15a251a5 lazy-bookmark-menus` |
| 1.88 | 2026-11-29 | 15a251a5 | mac | New Tab pages of closed windows stayed in memory | `15a251a5 new-tab-page-freed` |
| 1.152 | 2026-11-30 | 287e3ca3 | both | The ad blocker kept about 22 MB of decoded tables in the app process | iOS: duplicate: 1.152 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: 287e3ca3 tables-mapped memory of the generic hiding tables opened 20 times; fix taken out for those, not for the popup tables; `287e3ca3 tables-mapped` (memory of the generic hiding tables opened 20 times; fix taken out for those, not for the popup tables) |
| 1.153 | 2026-11-30 | 287e3ca3 | both | The generic hiding script gave every element a permanent token list, growing page memory | iOS: duplicate: 1.153 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: 287e3ca3 no-token-lists; `287e3ca3 no-token-lists` |
| 1.154 | 2026-11-30 | 287e3ca3 | mac | Pages of earlier sites stayed in memory (suspended processes) long after a tab was left | Sources/Kite/App/MemorySelfTest.swift:446-464 |
| 1.155 | 2026-11-30 | 287e3ca3 | mac | About 100 MB stayed in use after the ad-block lists were compiled | `287e3ca3 freed-blocks-returned` (the setting in the app bundle; its effect on macOS is not measured) |
| 2.1 | 2026-11-30 | 7bf7a772 | mac | Safari-style tab overview kept up to 24 uncompressed thumbnails (~0.7 MB each) in the app process | **feature removed** The Safari layout was removed in 7bd8d152; no tab overview with stored snapshots on the Mac since |
| 2.2 | 2026-11-30 | bb507e97 | both | App froze 250-300 ms per filter list at first launch and at list updates | iOS: duplicate: 2.2 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: bb507e97 list-parsed-off-main; `bb507e97 list-parsed-off-main` |
| 2.4 | 2026-11-30 | f2f4b076 | both | After a first-launch list compile the app kept ~37 MB more memory | iOS: duplicate: 2.4 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: f2f4b076 merge-leaves-nothing; `f2f4b076 merge-leaves-nothing` |
| 7.102 | 2026-11-30 | 287e3ca3 | mac | Each web page process used over 300 MB | duplicate: 287e3ca3 tables-mapped row 1.152: same fix as 1.152; the footprint of a web page process is not measured |
| 2.36 | 2026-12-01 | d2d1d7a5 | mac | Background tabs reloaded when returned to: heavy ones slept after 5 min, anything over 8 live tabs too, ignoring the user's setting | Sources/Kite/App/MemorySelfTest.swift:402, 403, 405, 414 |
| 2.39 | 2026-12-01 | f1d9493e | mac | A plain key the page ignored cost tens of ms on the main thread (whole menu bar populated), delaying F | `f1d9493e plain-key-skips-menus` |
| 2.42 | 2026-12-01 | 862ee058 | mac | Address suggestions slow with a large history (~35 ms full scan of 100,000 rows per keystroke, stale searches queued) | `862ee058 host-search-indexed` (counts rows scanned without the index; that a newer search supersedes older ones is not tested) |
| 6.5 | 2026-12-01 | d2d1d7a5 | mac | Background tabs reloaded about every 10 minutes: they were unloaded far too early | Sources/Kite/App/MemorySelfTest.swift:402,403,405,408,409,414 |
| 6.73 | 2026-12-01 | ac02cc62 | mac | The empty Safari start page was rebuilt again and again, and any tab change refreshed every tab's title and icon | **feature removed** Safari layout deleted in 7bd8d152; Horizontal and Vertical replaced it |
| 2.59 | 2026-12-02 | 002e1ec9 ffc180e0 | mac | Pages were fetched again more than in Safari: HTTP disk cache limited to ~75 MB | Sources/Kite/App/PerfSelfTest.swift:684 |
| 2.64 | 2026-12-02 | 1bb536c5 | mac | 25-35 ms main-thread stall at launch and for every new or first-shown tab | `1bb536c5 system-fonts` |
| 2.66 | 2026-12-02 | 3d017b70 | both | Large pages (CNN) restyled the whole document again and again, ~70-80 ms each time | Tests/BlockerKitSmoke/main.swift:1308, 1316 |
| 2.67 | 2026-12-02 | 01afc397 | mac | Compiling filter lists left 120-240 MB in the app's memory | `01afc397 lists-compiled-elsewhere` (no compile in the app process when the helper is there) |
| 7.144 | 2026-12-02 | 836047ec | mac | Pages rendered near 60 fps on a 120 Hz display | EngineSelfTest.swift adaptive rate checks (411-578); iOS PerformanceTests.swift:63 |
| 2.117 | 2026-12-03 | ba504c7c | both | Page loads with many frames lost ~100 ms (CNN) to forced layouts | iOS: duplicate: 2.117 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: ba504c7c frame-size-not-forced; `ba504c7c frame-size-not-forced` |
| 2.68 | 2026-12-03 | cffa04a1 | mac | Pages left by a quiet agent kept rendering at full rate and playing muted video unseen | Sources/Kite/Agent/AgentTabsSelfTest.swift:305, 309, 311 |
| 2.71 | 2026-12-03 | eadc90a7 | mac | Each Cmd-L, Cmd-T or Cmd-K built a hidden one-time-code window (3-5 ms) on the main thread | `eadc90a7 address-fields-typed` (fix taken out for the address bar only) |
| 2.74 | 2026-12-03 | 30a10331 | mac | Switching to a tab blocked the app up to 250 ms until its page painted | Sources/Kite/App/PerfSelfTest.swift:708 |
| 2.75 | 2026-12-03 | 30a10331 | mac | ~30 ms main-thread stall for each tab's first page | Sources/Kite/App/PerfSelfTest.swift:706; Sources/Kite/App/EngineSelfTest.swift:107 |
| 2.77 | 2026-12-03 | 82d9a497 | mac | Under memory pressure hidden tabs kept memory WebKit could give back | Sources/Kite/App/MemorySelfTest.swift:166 (and 156-161 for size and no reload) |
| 2.79 | 2026-12-03 | 6fcfc81c ade29ea4 | ios | Filter update timers woke the app in the background (while audio played) | `RegressionStoreTests.testFilterUpdateTimersStopInTheBackground` |
| 2.91 | 2026-12-03 | ade29ea4 | ios | Full-size tab overview pictures filled memory | iOS/KiteTests/PerformanceTests.swift:207-214 |
| 2.93 | 2026-12-03 | 8c57d214 | ios | At a memory warning iOS Kite freed nothing at first, risking being ended by the system | iOS/KiteTests/PerformanceTests.swift:140, 147 (today one tab per warning) |
| 3.232 | 2026-12-03 | 6e7f6ead | both | The list of cloaked (CNAME) trackers cost about 50 MB in every page process and about 4 s at first launch | iOS: duplicate: 3.232 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: 6e7f6ead cname-list-optional turning it on is not tested (compiles for seconds); `6e7f6ead cname-list-optional` (turning it on is not tested (compiles for seconds)) |
| 3.235 | 2026-12-03 | 81f1fbac | mac | The main thread could wait for the search predictor's file reads while typing | `81f1fbac predictor-files` |
| 3.7 | 2026-12-03 | 9f1dc6ee | both | Every hourly list update reconverted all rules and recompiled every WebKit list (about 20 s CPU, 950 MB) | tests/BlockerKitSmoke/main.swift:2588-2595 |
| 7.140 | 2026-12-03 | 30a10331 | mac | Each new tab froze Kite for 30-50 ms | PerfSelfTest.swift:706; EngineSelfTest.swift:113 |
| 7.141 | 2026-12-03 | 30a10331 | mac | Switching to a tab waited up to 250 ms for its page to paint | PerfSelfTest.swift:708 |
| 3.200 | 2026-12-04 | b5d84686 | mac | Private windows' changes scheduled session writes | Sources/Kite/Model/AppSideSelfTest.swift:810 |
| 3.103 | 2026-12-06 | 6a528679 | mac | Clear Tabs could keep an unlimited list of closed tabs in memory | `6a528679 clear-tabs-cap` |
| 3.109 | 2026-12-06 | 1122ebdb | mac | A page's huge or endless icon was read into Kite's memory whole | `1122ebdb endless-icon` |
| 3.113 | 2026-12-06 | b1f3f0db | mac | Many bookmarks slowed the launch (35 ms for 5,000) | `b1f3f0db bookmarks-prefetched` (the file is read while the main thread stands still; BookmarkStore.init is private, so that it takes that result is not checked) |
| 3.114 | 2026-12-06 | fb804158 | mac | Restored tabs' icon lookups started ImageIO and a URL session at launch | `fb804158 icons-without-network` (the network session; the ImageIO part is not tested) |
| 3.115 | 2026-12-06 | 90184ce9,e7c684b9 | mac | Launch waited on the main thread for OpenGL's renderer list and the Writing Tools library | `90184ce9 launch-warm-up` (both libraries are loaded while the main thread stands still) |
| 7.156 | 2026-12-06 | 1122ebdb | mac | Favicon downloads were read without limit | WebSecurityChecks.swift:365 |
| 3.25 | 2026-12-07 | 63761a26 | mac | Opening the History or app menu decoded the whole last session on the main thread each time | `63761a26 last-session-once` |
| 3.28 | 2026-12-07 | 63761a26 | mac | View Source or Save As HTML of a tab showing a video held the whole file in memory | `63761a26 endless-source` |
| 3.35 | 2026-12-07 | 63761a26 | mac | A page streaming an endless playlist filled Kite's memory while a video merely played | `63761a26 endless-playlist` |
| 3.51 | 2026-12-07 | 63761a26 | mac | Loading a few thousand saved logins stalled the main thread | `63761a26 logins-sorted-once` (main-thread CPU, 460 ms without the fix, limit about 165 ms) |
| 3.211 | 2026-12-08 | c2446b9a | mac | A DASH manifest with hundreds of representations could exhaust memory | `c2446b9a dash-segments-capped` (takes about 6 s: the limit is 400,000 segments) |
| 3.212 | 2026-12-08 | c2446b9a | mac | Reading video data through the page's frame could buffer without limit or hang | `c2446b9a endless-frame-fetch; c2446b9a playlist-copy-stops` (without the fix the first never ends (time limit)) |
| 4.51 | 2026-12-08 | 8d40d8d2 | both | Deletion markers were never pruned | Tests/PasswordSyncSmoke/main.swift:596 |
| 4.55 | 2026-12-08 | bad7c79a | mac | Every push fetched all sync zones | `bad7c79a push-one-zone` |
| 4.61 | 2026-12-08 | c1dda1a5 | mac | Periodic session saves stalled the main thread with many live tabs | `c1dda1a5 unchanged-state-reused` |
| 4.66 | 2026-12-08 | c1dda1a5 | mac | Pages with thousands of links stuttered on pointer moves | `c1dda1a5 many-links-capped` |
| 7.179 | 2026-12-08 | c2446b9a | mac | Kite could crash on damaged history dates of an import | `c2446b9a import-dates-bounded` |
| 4.101 | 2026-12-09 | 10f23f82 | both | Every Enter or click read the whole form, slowing form-heavy pages by a third | iOS/KiteTests/AutofillTests.swift:230 (shared script) |
| 4.103 | 2026-12-09 | 15dd125e | mac | Element hiding slowed pages that change a lot | `15dd125e hiding-scan-batched` |
| 4.90 | 2026-12-09 | cc6b50c7 | ios | Spotlight was reindexed at every launch | iOS/KiteTests/SpotlightTests.swift:34 |
| 4.91 | 2026-12-09 | e322dbf7 | ios | A cancelled back swipe left a second 30 s timer running | `RegressionSettingsTests.testACancelledBackSwipeLeavesOneTimer` |
| 4.92 | 2026-12-09 | 161706a8 | ios | Tab overview zoom dropped frames | `RegressionOverviewTests.testTheZoomNeverHidesAViewCompletely` (asserts the cause (views hidden completely in the zoom), not frame times) |
| 6.32 | 2026-12-09 | bc8e8bc9 | mac | Tabs were unloaded right after the Mac woke from sleep: sleep counted as idle time | `bc8e8bc9 sleep-is-not-idle` |
| 6.40 | 2026-12-09 | 0ab4e299 | ios | The iPhone app felt like 60 Hz, not 120 Hz | `RegressionSettingsTests.testOwnAnimationsAskForTheFullFrameRate` (the requested rate; the real one needs a ProMotion phone) |
| 7.74 | 2026-12-09 | 10f23f82 | mac | Speedometer a third lower than other browsers | `10f23f82 autofill-reads-once` (counts classified fields) |
| 7.75 | 2026-12-09 | 15dd125e | mac | Ad blocker slowed DOM-heavy pages | `15dd125e exceptions-shared` |
| 4.131 | 2026-12-11 | c599258e | mac | The freeze detector reported freezes after the Mac slept | Sources/Kite/App/PerfSelfTest.swift:72-75,96 |
| 7.111 | 2026-12-11 | c599258e | mac | Freeze counters reported hours: Mac sleep counted as a main-thread freeze | `c599258e watchdog-clock` |
| 4.173 | 2026-12-14 | 6d1d1d77 | mac | Oversized favicons were decoded in memory | Sources/Kite/Web/WebSecurityChecks.swift:354-373 |
| 4.217 | 2026-12-16 | 05fdb57f | mac | Each finished page loaded a 110 MB search model that was never freed | Sources/Kite/Predict/PreloadSelfTest.swift:676,721 |
| 4.219 | 2026-12-16 | ace653f6 | mac | Idle Kite woke the CPU several times a second | `ace653f6 idle-watchdog; ace653f6 preload-sweep` |
| 4.220 | 2026-12-16 | 1bab91da | mac | Every click ran script in hidden tabs, waking suspended processes | Sources/Kite/Predict/LinkNetSelfTest.swift:219,268 |
| 5.1 | 2026-12-16 | 834fd1bc | both | Every page with a <div> got three AMP :has() rules; a style pass over a 6,000-element page took about 60 ms longer | Tests/BlockerKitSmoke/main.swift:1252 |
| 5.10 | 2026-12-16 | 9b7948d7 | mac | With hundreds of tabs, Vertical moved, laid out and drew every sidebar row | Sources/Kite/App/PerfSelfTest.swift:596; Sources/Kite/App/PerfSelfTest.swift:602 |
| 5.11 | 2026-12-16 | ac8393f3 | mac | One non-Latin-1 character in a page script doubled that script's memory in Kite and in every web process | Sources/Kite/Predict/LinkNetSelfTest.swift:179; Tests/BlockerParity/Caches.swift:32 |
| 5.2 | 2026-12-16 | fa0db589 | both | Ad blocker memory kept growing with every new address visited (caches keyed by URL had no useful bound) | Tests/BlockerParity/Caches.swift:69; Tests/BlockerParity/Caches.swift:53 |
| 5.3 | 2026-12-16 | cf2fab75 | both | Each page load made WebKit weigh about 28,000 hiding rules of all sites instead of its own few dozen | Tests/BlockerKitSmoke/main.swift:2150 |
| 5.4 | 2026-12-16 | 25a3cf00 | mac | Quitting during a busy launch left the ad blocker's helper process running for good (about 18 MB) | `25a3cf00 orphan-helper-exits` |
| 5.9 | 2026-12-16 | 9b7948d7 | mac | With hundreds of tabs, showing a Horizontal space built, measured and drew every tab, also those far out of view | Sources/Kite/App/PerfSelfTest.swift:645; Sources/Kite/App/PerfSelfTest.swift:648 |
| 6.50 | 2026-12-16 | 05fdb57f | mac | Every finished page loaded the tab search model: Kite's own process went from 39 to 138 MB and never gave it back | Sources/Kite/Predict/PreloadSelfTest.swift:675,676,721 |
| 6.51 | 2026-12-16 | ace653f6 | mac | Kite kept waking the CPU while idle (watchdog 4 times a second, preload sweep twice a second) | duplicate: ace653f6 idle-watchdog; ace653f6 preload-sweep row 4.219: same bug as 4.219 |
| 6.53 | 2026-12-16 | cf2fab75 | both | Pages with many DOM changes were slowed by the ad blocker (news pages in Speedometer about 82 % slower) | iOS: duplicate: 6.53 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: cf2fab75 hiding-rules-indexed; `cf2fab75 hiding-rules-indexed` |
| 7.198 | 2026-12-16 | ac8393f3 | mac | Page scripts took twice the memory because of one character | LinkNetSelfTest.swift:176-179 |
| 7.199 | 2026-12-16 | 25a3cf00 | mac | The ad blocker's update helper kept running after Kite quit | duplicate: 25a3cf00 orphan-helper-exits row 5.4: same bug as 5.4 |
| 7.200 | 2026-12-16 | cf95aeed | mac | A jump in a long Horizontal strip built every tab on the way | PerfSelfTest.swift:645-649 |
| 5.13 | 2026-12-17 | 1d5c7e57 | mac | Edge-to-edge full screen kept global mouse monitors on another Space, waking Kite with every pointer move | **untestable**:  updateLevel and cover return before the monitors in a background run (AppDelegate.isTestBackground, a constant), and otherwise put a real window over the screen. Seam needed: the install/remove step of EdgeFullScreen.updateLevel as a method of its own taking "on the active Space" (e.g. watchPointer(onActiveSpace:in:)) |
| 7.50 | 2026-12-17 | 1c36cfdf | mac | Speedometer fell to about 18 with website dark mode on | **feature removed** the script was replaced by engine recoloring (fa731290, 92ce373d); see the paced-looks row for the present cost risk |
| 7.51 | 2026-12-17 | 1d5c7e57 | mac | Pages opened at 60 fps on a 120 Hz screen after the 16 December performance day | `1d5c7e57 new-page-full-rate` |
| 5.72 | 2026-12-18 | 58d6e46e | both | Login sync rewrote 1.5 MB of state many times a minute, also when nothing had changed | Sources/LoginSyncKit/StateFileChecks.swift:53; Sources/LoginSyncKit/StateFileChecks.swift:60 |
| 5.74 | 2026-12-18 | 58d6e46e | both | Every look at the cookies converted and hashed all of them on the main thread | iOS: duplicate: 5.74 in gap-performance.tsv code shared with the Mac, no iOS part of its own; tested there: 58d6e46e cookies-hashed-elsewhere; `58d6e46e cookies-hashed-elsewhere` |
| 7.222 | 2026-12-18 | 58d6e46e | mac | Login sync rewrote whole files all the time and converted cookies on the main thread | duplicate: 58d6e46e cookies-hashed-elsewhere row 5.74: same as 5.74 for the main thread; the rewriting of whole state files is not covered by this case |
| 5.43 | 2026-12-19 | 7183f12f | mac | The health file was rewritten all the time only for active minutes | Sources/Kite/App/PerfSelfTest.swift:80 |
| 5.71 | 2026-12-19 | cf97c4c6 | mac | The session file was rewritten at every save although nothing but decaying visit counts had changed | Sources/Kite/Model/AppSideSelfTest.swift:605 |
| 7.221 | 2026-12-19 | 7183f12f | mac | Kite froze for seconds while covered by other windows | AgentTabsSelfTest.swift:200-213; PerfSelfTest.swift:96-116 |
| 7.223 | 2026-12-19 | cf97c4c6 | mac | The session file was rewritten only because visit counts decay | AppSideSelfTest.swift:855-856,614 |
| 5.107 | 2026-12-21 | 657dac24 | mac | Switching between Chromium tabs took a median 24 to 28 ms instead of 6 | `657dac24 engine-window-stays` |
| 5.108 | 2026-12-21 | 6b325f41 | mac | A hidden developer tools page and its process ran all the time to sync cookies between the engines | Sources/Kite/Engine/ChromiumLoginSelfTest.swift:363 |
| 5.142 | 2026-12-21 | d10cc418 | mac | Efficiency: hidden tabs gave memory back only after up to four minutes instead of one | Sources/Kite/App/MemorySelfTest.swift:220 |
| 5.58 | 2026-12-21 | 62adfeb4 | mac | Going Back could reload a page because the memory cleanup dropped the back/forward cache while that navigation was under way | Sources/Kite/App/MemorySelfTest.swift:443 |
| 5.65 | 2026-12-21 | 62adfeb4 | mac | With the side panel or an infobar open every tab switch laid the page out twice | Sources/Kite/App/PerfSelfTest.swift:185 |
| 5.66 | 2026-12-21 | 62adfeb4 | mac | Pages with many fetch calls cost 15 to 18 % more because Kite copied each response to look for a video manifest | `62adfeb4 responses-not-copied` |
| 7.227 | 2026-12-21 | 62adfeb4 | mac | Kite woke every second while one agent was quiet and another worked | AgentSecurityChecks.swift:117 and the delay check after it |
| 7.36 | 2026-12-21 | 657dac24 | mac | Chromium tab switches took 24-28 ms instead of 6 ms | duplicate: 657dac24 engine-window-stays row 5.107: same bug as 5.107 |
| 7.37 | 2026-12-21 | 6b325f41 | mac | Kite at rest kept a hidden Chromium renderer busy with a cookie sync every 20 s | ChromiumLoginSelfTest.swift:363 |
| 5.143 | 2026-12-22 | 0e4ca2de | mac | Closed and slept tabs kept their memory for minutes on a busy Mac (first fixed for Efficiency only in d8255330 and fcc5810e) | `0e4ca2de closed-page-exits` (stopped web process: closed only once it has answered) |
| 7.13 | 2026-12-22 | 0e4ca2de | mac | Memory of closed and slept tabs was not given back while the Mac was busy | duplicate: 0e4ca2de closed-page-exits row 5.143: same bug as 5.143 |
| 7.14 | 2026-12-22 | e25a867a | mac | Hidden tabs' back/forward cache stayed in memory when the release timer did not run | MemorySelfTest.swift:220-222,462 |
| 7.22 | 2026-12-22 | cdf4da75 | mac | Speedometer fell from 35 to 30 (WebKit) and 40 to 35 (Chromium) | `cdf4da75 dark-looks-paced` (the pace; that only real clicks count is checked but was not taken out) |
| 7.52 | 2026-12-22 | 92ce373d | mac | Pages slower than Chrome with website dark mode on, styles computed twice | `92ce373d dark-styled-once` |
| 5.141 | 2026-12-24 | caca31d9 | mac | Reading a Chromium page's edge colors held up the main thread | `caca31d9 pictures-scaled-elsewhere` |
| 5.144 | 2026-12-24 | 43b276d2 | mac | Comparing the two engines' cookies blocked the main thread over 100 ms with 1,200 cookies, after every cookie change | `43b276d2 jars-compared-elsewhere` (counts cookies read on the main thread) |
| 7.10 | 2026-12-24 | 43b276d2 | mac | Kite slow in Chromium mode while cookies of both engines were compared | duplicate: 43b276d2 jars-compared-elsewhere row 5.144: same bug as 5.144 |
| 7.9 | 2026-12-24 | caca31d9 | mac | Page pictures for the sidebar colors were read on the main thread in Chromium tabs, making Kite feel slow | duplicate: caca31d9 pictures-scaled-elsewhere row 5.141: same bug as 5.141 |

## Split view and tab groups

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.120 | 2026-11-29 | d9a92eb3 | mac | A stray tab separator showed before a collapsed group's chip | `d9a92eb3 group-separator` |
| 1.41 | 2026-11-29 | f5e3fc4c | mac | A split could leave one pane blank | Sources/Kite/UI/Arc/ArcSelfTest.swift:472 via splitEntryPoints (:480-515); Sources/Kite/UI/Shared/SplitSelfTest.swift:89 |
| 1.42 | 2026-11-29 | f5e3fc4c | mac | A split ended when one of its tabs went to sleep | Sources/Kite/UI/Arc/ArcSelfTest.swift:529 and :539 |
| 1.43 | 2026-11-29 | f5e3fc4c | mac | The live-tab limit unloaded a pane that was on screen | Sources/Kite/UI/Arc/ArcSelfTest.swift:532-538 |
| 1.44 | 2026-11-29 | f5e3fc4c | mac | A crashed split pane or Peek stayed blank | `f5e3fc4c crashed-pane` (WebKit only; the split pane, Peek itself is not driven) |
| 1.45 | 2026-11-29 | f5e3fc4c | mac | Task Manager "End process" unloaded a visible split pane | `f5e3fc4c end-process-pane` (WebKit only) |
| 1.81 | 2026-11-29 | 15a251a5 | mac | Putting a pinned tab into a new group made the group vanish | Sources/Kite/UI/Brave/BraveSelfTest.swift:449-456 |
| 1.85 | 2026-11-29 | 15a251a5 | mac | Typing a group name rebuilt the tab strip at each key | Sources/Kite/UI/Brave/BraveSelfTest.swift:463-465 |
| 7.135 | 2026-12-02 | 894994f0 | mac | Move Group to New Window reversed the order of the tabs | `894994f0 group-order` |
| 4.136 | 2026-12-14 | fefa830a | mac | Dropping at the bottom of a group's last tab fell outside the group | Sources/Kite/UI/Arc/ArcSelfTest.swift:960,972 |
| 4.137 | 2026-12-14 | fefa830a | mac | Dragging a group's only tab made the header vanish | `fefa830a drag-only-tab` |
| 4.194 | 2026-12-14 | 0b53a96a | mac | The end of a group was hard to hit when dropping a tab | Sources/Kite/UI/Brave/BraveSelfTest.swift:692 |
| 5.50 | 2026-12-18 | a7d32937 | mac | Reopening a tab could land it inside a tab group and split the group, or outside its own | Sources/Kite/Model/UndoSelfTest.swift:367; Sources/Kite/Model/UndoSelfTest.swift:361 |
| 5.51 | 2026-12-18 | dcb57f57 | mac | Split view with another space's pinned tab unpinned it there | Sources/Kite/Model/UndoSelfTest.swift:386 |
| 7.213 | 2026-12-18 | dcb57f57 | mac | A split with another space's pinned tab unpinned and moved it | UndoSelfTest.swift:393 |
| 5.110 | 2026-12-21 | b7c258e5 | mac | A split in Pinned, a folder or a group showed as separate rows, unlike the page | Sources/Kite/UI/Shared/SplitSelfTest.swift:366; Sources/Kite/UI/Shared/SplitSelfTest.swift:621 |
| 5.111 | 2026-12-21 | b7c258e5 | mac | Hovering a sleeping split woke only one pane, so a click showed the other one loading | Sources/Kite/UI/Shared/SplitSelfTest.swift:817 |
| 5.112 | 2026-12-21 | ade2c95c | mac | A tab dragged out of a split row lost the front to the rest of the split | Sources/Kite/UI/Shared/SplitSelfTest.swift:776 |
| 5.56 | 2026-12-21 | 62adfeb4 | mac | A tab idle over 20 minutes stayed frozen when shown as a pane of a split view | Sources/Kite/App/MemorySelfTest.swift:765 |
| 7.17 | 2026-12-21 | ac3156fa | mac | Two different tab-group menus, an old editor bubble and a new menu, depending on where you clicked | `ac3156fa one-group-menu` |
| 7.228 | 2026-12-21 | 62adfeb4 | mac | A compacted tab shown in a split or sharing its process with a popup stayed frozen | MemorySelfTest.swift:759-794 |
| 7.39 | 2026-12-21 | b7c258e5 | mac | In split view the sidebar took the color of the focused pane, not of the pane beside it | SplitSelfTest.swift:318-335 |
| 7.40 | 2026-12-21 | b7c258e5 | mac | Dragging a split's row moved it only in part, sidebar and page disagreed | SplitSelfTest.swift:384,586-618 |
| 7.41 | 2026-12-21 | b7c258e5 | mac | The left and right pages of a split could not be swapped from the sidebar | SplitSelfTest.swift:698-736 |
| 5.113 | 2026-12-25 | cc067e51 | mac | Splitting a tab of a group could throw the group's other tabs out of it | Sources/Kite/UI/Shared/SplitSelfTest.swift:496; Sources/Kite/UI/Shared/SplitSelfTest.swift:498 |
| 5.114 | 2026-12-25 | cc067e51 | mac | A split's panes could stand in two tab groups | Sources/Kite/UI/Shared/SplitSelfTest.swift:515 |
| 5.115 | 2026-12-25 | cc067e51 | mac | Dragging a tab from the sidebar to a side of the page did not split it with the page that was in front | Sources/Kite/UI/Shared/SplitSelfTest.swift:555; Sources/Kite/UI/Shared/SplitSelfTest.swift:560 |
| 7.5 | 2026-12-25 | cc067e51 | mac | Dragging a tab into another inside a tab group threw the group's other tabs out of the group | SplitSelfTest.swift:498,515 |

## Tabs

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.115 | 2026-11-29 | 48ad0b6c | mac | In the Safari layout tabs changed width under the pointer while closing several | **feature removed** The Safari layout was removed |
| 1.130 | 2026-11-29 | 3a4a2eb9 | mac | Middle-click on a link did not open a background tab | Sources/Kite/App/ShortcutSelfTest.swift:1670 |
| 1.40 | 2026-11-29 | 3e99f4f2 | mac | Closed New Tab pages were listed without a title in tab search and the History menu | `3e99f4f2 closed-new-tab` |
| 1.54 | 2026-11-29 | f5e3fc4c | mac | Deleting a space left of the current one switched to another space | Sources/Kite/UI/Arc/ArcSelfTest.swift:552 |
| 1.78 | 2026-11-29 | 15a251a5 | mac | Text typed in one tab's address bar appeared in another tab | Sources/Kite/UI/Brave/BraveSelfTest.swift:349 |
| 1.82 | 2026-11-29 | 15a251a5 | mac | Menu, drag or tab-search actions on a tab closed meanwhile brought it back or acted on another | Sources/Kite/UI/Brave/BraveSelfTest.swift:522-530 |
| 1.83 | 2026-11-29 | 15a251a5 | mac | Loading spinners never stopped after switching back from vertical tabs | **feature removed** Vertical tabs in the Horizontal layout were removed (af346589); the strip's own spinner is checked at Sources/Kite/UI/Brave/BraveSelfTest.swift:479-481 |
| 2.53 | 2026-12-02 | a379426c | mac | Switching to the Vertical layout or restoring a session closed every tab last viewed over 12 h ago | `a379426c old-tabs-stay` |
| 2.62 | 2026-12-02 | 0803293c | mac | A Cmd-clicked tab started loading only when it was selected | Sources/Kite/App/PerfSelfTest.swift:153-155 (live and loaded unselected); Sources/Kite/Predict/ModifierClickSelfTest.swift:259 (after a real Cmd-click) |
| 7.136 | 2026-12-02 | 894994f0 | mac | Closing a tab selected one hidden in a collapsed group | ArcSelfTest.swift:805-812; BraveSelfTest.swift:664 |
| 7.143 | 2026-12-02 | 0803293c | mac | Links opened in the background only loaded when selected | PerfSelfTest.swift:154-158 |
| 7.145 | 2026-12-02 | a379426c | mac | Auto-archive closed every tab at once after a layout switch or restart | **feature removed** archiving replaced by unloading (79a275e3); ArcSelfTest.swift:537 covers unloading |
| 2.72 | 2026-12-03 | ba947315 | mac | Clicking a tab that was not loaded showed no reaction for ~30 ms | `ba947315 selection-first` |
| 2.76 | 2026-12-03 | 82d9a497 | mac | A tab read for hours slept and reloaded right after the user left it | Sources/Kite/App/MemorySelfTest.swift:250, 258 |
| 2.86 | 2026-12-03 | 51ad53aa | ios | Tab overview cards were blank for pages just left or still loading | `RegressionSnapshotTests.testAPageJustLeftHasItsPicture, testAPageThatHasNotPaintedHasNoPicture` |
| 2.92 | 2026-12-03 | ade29ea4 | ios | Back on a new tab's first page led to an empty page | `RegressionPageTests.testNoBlankPageBehindTheFirstPageOfANewTab` |
| 7.142 | 2026-12-03 | 82d9a497 | mac | Tabs slept and reloaded right after a switch of space or tab though just used | MemorySelfTest.swift:250-258 |
| 3.100 | 2026-12-06 | c749c300 | mac | Close Other Tabs or Close Group selected and loaded each neighbour in turn | Sources/Kite/Model/UndoSelfTest.swift:254, :262 |
| 3.108 | 2026-12-06 | bed59547 | mac | Switching to the Horizontal layout with no tab selected showed a tab strip over an empty page | Sources/Kite/Model/UndoSelfTest.swift:274 |
| 3.97 | 2026-12-06 | 804be6de | mac | A tab muted while asleep, or muted, slept and woken, played sound while showing as muted | Sources/Kite/Model/UndoSelfTest.swift:230 (skipped when the run mutes every page) |
| 3.98 | 2026-12-06 | 804be6de | mac | A tab put to sleep while playing kept its speaker icon | Sources/Kite/Model/UndoSelfTest.swift:237 |
| 7.105 | 2026-12-06 | f5f7308d | mac | Unloaded tabs had no icon in Horizontal | duplicate: f5f7308d sleeping-icon of 3.93 |
| 7.162 | 2026-12-06 | bed59547 | mac | Switching to Horizontal with nothing selected showed an empty page area | UndoSelfTest.swift:270 and the switch check after it |
| 3.41 | 2026-12-07 | 63761a26 | mac | A tab closed by its page while its context menu was open came back or was recorded twice when a menu item was chosen | `63761a26 closed-tab-menu` |
| 3.42 | 2026-12-07 | 63761a26 | mac | Choosing a page from the Vertical layout's Back menu skipped the kept back page and didn't update the address | `63761a26 back-menu` (WebKit only) |
| 3.48 | 2026-12-07 | 63761a26 | mac | A mailto: or zoommtg: link with target=_blank left an empty tab behind | `63761a26 mailto-new-tab` (WebKit only (the fix is in the WebKit delegate). The window.open way fails without the fix; the plain link is caught earlier by the navigation policy. In Chromium a debugger-sent click on a mailto: link, same tab or _blank, never reached onAppURL, so Chromium is not tested; whether a real click does is unknown) |
| 3.128 | 2026-12-08 | 8f0bf5d2 | mac | Auto-archive silently closed tabs the user had filed in a group | **feature removed** Auto-archive was replaced by auto-unload (79a275e3); Sources/Kite/UI/Arc/ArcSelfTest.swift:129 guards the replacement |
| 3.129 | 2026-12-08 | 8f0bf5d2 | mac | Clear closed tabs in named groups | `8f0bf5d2 clear-groups` |
| 4.23 | 2026-12-08 | e4fb87b3 | ios | After an interrupted tab swipe the page stayed offset with the neighbour's picture beside it | iOS/KiteTests/PhoneChromeTests.swift:130 |
| 4.26 | 2026-12-08 | 0a83d22e | ios | Pinning a tab in the overview left a broken cell | `RegressionOverviewTests.testPinningSwapsTheCardForATile` |
| 4.39 | 2026-12-08 | b5d8aaea | ios | Crash on closing a window with the sidebar open | iOS/KiteTests/TabGroupsTests.swift:391 |
| 7.189 | 2026-12-08 | 8f0bf5d2 | mac | Clear and auto-archive closed tabs inside named groups | duplicate: 8f0bf5d2 clear-groups of 3.129 |
| 4.108 | 2026-12-09 | bc8e8bc9 | mac | After the Mac slept, all tabs reloaded in the morning | `bc8e8bc9 mac-slept` |
| 4.119 | 2026-12-09 | 3b8cd1ea | mac | Text typed before sleep was no longer protected after the tab woke | Sources/Kite/App/MemorySelfTest.swift:687 |
| 4.120 | 2026-12-09 | b91ccc8e | mac | Critical memory pressure put every background tab to sleep at once | Sources/Kite/App/MemorySelfTest.swift:534-562 |
| 4.121 | 2026-12-09 | 0ab4e299 | ios | A tab's overview preview was lost when read before it was written | iOS/KiteTests/PerformanceTests.swift:222 |
| 4.122 | 2026-12-09 | 0ab4e299 | ios | Previews disappeared when iOS purged caches | iOS/KiteTests/PerformanceTests.swift:222 |
| 4.123 | 2026-12-09 | 0ab4e299 | ios | Slow pages had no preview at all | `RegressionSnapshotTests.testAPaintedPageStillLoadingHasItsPicture` |
| 4.125 | 2026-12-09 | 0ab4e299 | ios | Preview of the page on screen was stale after a new load | `RegressionSnapshotTests.testThePageOnScreenIsPicturedAfterEachLoad` |
| 4.88 | 2026-12-09 | 82d1a9b7 | ios | "Close All" counted pinned tabs that stay open | `RegressionPhoneChromeTests.testCloseAllCountsOnlyTheTabsItCloses` |
| 4.89 | 2026-12-09 | 45b7ed9e | ios | An empty tab list was called "0 Tabs" | `RegressionOverviewTests.testAnEmptyListIsCalledStartPage` |
| 7.191 | 2026-12-09 | b91ccc8e | mac | Under memory pressure all tabs slept at once; typed text, PDF position and picture in picture were lost | MemorySelfTest.swift:525-697 |
| 7.70 | 2026-12-09 | bc8e8bc9 | mac | All tabs were unloaded in the morning | duplicate: bc8e8bc9 mac-slept of 4.108 |
| 7.68 | 2026-12-11 | c599258e | mac | The favicon of a site disappeared from its tab | duplicate: c599258e blank-icon of 4.130 |
| 4.165 | 2026-12-14 | 6d1d1d77 | mac | Waking a slept tab lost its Forward history | Sources/Kite/Predict/PreloadSelfTest.swift:436 |
| 4.178 | 2026-12-14 | 6d1d1d77 | mac | Pages that are the result of a form went to sleep and were submitted again on waking | **present**: 6d1d1d77 form-result-stays WebKit: tested, seen failing without the fix. PRESENT in Chromium: a page that answers a form still goes to sleep, and on waking shows "Confirm Form Resubmission" instead of the answer (not sent twice, 1 POST). Tab.pendingLoadIsPOST is only set in TabWebDelegate from the WebKit request. Test code: the same case with engine: .chromium |
| 4.203 | 2026-12-15 | b6d531ad | mac | Switching tabs flashed black | Sources/Kite/App/PerfSelfTest.swift:167 |
| 7.63 | 2026-12-15 | b6d531ad | mac | Switching tabs showed a black flash | PerfSelfTest.swift:200-219,708 |
| 4.218 | 2026-12-16 | 05fdb57f | mac | A title change dropped the tab's text from tab search | `05fdb57f search-text` |
| 5.49 | 2026-12-18 | a7d32937 | mac | Reopening a closed pinned tab or favorite put it back as an ordinary tab or in another place | Sources/Kite/Model/UndoSelfTest.swift:314; Sources/Kite/Model/UndoSelfTest.swift:317 |
| 7.212 | 2026-12-18 | a7d32937 | mac | Reopen Closed Tab skipped pinned tabs, and could pull a tab into a group | UndoSelfTest.swift:314-367 |
| 5.52 | 2026-12-21 | 62adfeb4 | mac | Choosing a tab of another space (Switch to Tab, recent tabs, Tab Search) left the old space's tabs, or even the old page, on screen | Sources/Kite/UI/Shared/ParitySelfTest.swift:455 |
| 5.53 | 2026-12-21 | 62adfeb4 | mac | Releasing the recent-tabs switcher after the highlighted tab had closed left the window without a page | Sources/Kite/UI/Shared/ParitySelfTest.swift:414 |
| 5.54 | 2026-12-21 | 62adfeb4 | mac | Sleep Tab did nothing on a tab playing sound | Sources/Kite/App/MemorySelfTest.swift:494 |
| 5.55 | 2026-12-21 | 62adfeb4 | mac | Vertical: closing a pinned tab or favorite that played sound left it playing | Sources/Kite/App/MemorySelfTest.swift:502 |
| 5.85 | 2026-12-21 | 6b798f6a | mac | A tab woken ahead of time and put back to sleep before its page came returned as about:blank | Sources/Kite/Predict/PointerPredictSelfTest.swift:1731 |
| 7.229 | 2026-12-21 | 62adfeb4 | mac | Sleep Tab, and closing a pinned tab in Vertical, did nothing while it played sound | MemorySelfTest.swift:494,502 |
| 7.231 | 2026-12-21 | 62adfeb4 | mac | The recent-tabs switcher could select a tab that had just closed, leaving a blank window | ParitySelfTest.swift:422 |
| 7.232 | 2026-12-21 | 62adfeb4 | mac | Selecting a tab of another space left the old space's strip on screen | ParitySelfTest.swift:455-460; SpacesSelfTest.swift:325 |
| 7.240 | 2026-12-21 | 62adfeb4 | mac | Icons imported right after launch stayed hidden | AppSideSelfTest.swift:558 |
| 7.247 | 2026-12-21 | 62adfeb4 | mac | A page was resized twice at each switch when a side panel was open | PerfSelfTest.swift:178-185 |
| 7.248 | 2026-12-21 | 62adfeb4 | mac | Pressing Back could fail while the cache of earlier pages was being trimmed | MemorySelfTest.swift:443 |

## Windows

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 1.116 | 2026-11-29 | 078a4729 | mac | Dragging the only tab of a full-screen window tried to move that window | `078a4729 lone-tab-full-screen` (lone tab and whole-window group) |
| 1.66 | 2026-11-29 | 15a251a5 | mac | A window closed although a hidden space still had tabs | Sources/Kite/UI/Brave/BraveSelfTest.swift:1002-1006 |
| 1.93 | 2026-11-29 | e5db82a3 | mac | On macOS 26+ Kite was drawn in the old compatibility look (small traffic lights, old controls and corners) | `e5db82a3 macos-look` (reads the SDK version in the running binary (debug build; release uses the same build-app.sh step)) |
| 1.96 | 2026-11-29 | bb74cf63 | mac | Dragging a tab (or the top of the page or sidebar buttons) moved the whole window | Sources/Kite/UI/Shared/TabDragSelfTest.swift:399, :413 and :645 |
| 1.97 | 2026-11-29 | a8600ebd | mac | Traffic lights sat in the wrong place in a window made from an existing tab | Sources/Kite/UI/Brave/BraveSelfTest.swift:941 |
| 1.137 | 2026-11-30 | 9b649424 | mac | The first window was missing from the Window menu | Sources/Kite/App/RealLaunchProbe.swift:121 (normal launch; scripts/real-launch-test.sh) |
| 1.149 | 2026-11-30 | ea8e14de | mac | A link from another app opened in the newest window, not the front one | Sources/Kite/App/RealLaunchProbe.swift:484 |
| 1.150 | 2026-11-30 | ea8e14de | mac | Restored windows had no title and were missing from the Window menu; titles did not follow the page | Sources/Kite/App/RealLaunchProbe.swift:187 and :460 |
| 1.151 | 2026-11-30 | ea8e14de | mac | The Dock icon had no New Window / New Private Window menu | Sources/Kite/App/RealLaunchProbe.swift:388-394 |
| 2.34 | 2026-12-01 | 57aa2ba9 | mac | Hidden agent windows left a visible 1 pt edge on the screen | Sources/Kite/App/PerfSelfTest.swift:434, 438 |
| 6.1 | 2026-12-01 | 57aa2ba9 | mac | Edges of the hidden agent/test windows were visible at the right side of the screen | Sources/Kite/App/PerfSelfTest.swift:434,438 |
| 2.105 | 2026-12-03 | 7c7b98da de0bdf24 | mac | A link clicked in another app opened behind that app, or in a minimized window | `7c7b98da link-brings-window-forward` (kiteBringForward: out of the Dock, in front, activation asked for. Not covered: that openExternal calls it with the right window (skipped in background runs; needs a hook there)) |
| 2.109 | 2026-12-03 | 343e8a6b | mac | A link from another app (such as a sign-in button) vanished: macOS gave it to an invisible test Kite | `343e8a6b link-to-user-kite` (starts two more invisible Kites; the link is handed to the app delegate, not sent by macOS) |
| 2.115 | 2026-12-03 | d6ab12a6 | mac | The first click on an inactive Kite window only activated it | Sources/Kite/UI/Shared/FocusSelfTest.swift:699, 703, 711, 717 |
| 6.19 | 2026-12-03 | de0bdf24 | mac | A link opened from another app opened a tab but Kite did not come to the front (or stayed minimized) | duplicate: 7c7b98da link-brings-window-forward same bug as 2.105 |
| 3.179 | 2026-12-04 | b5d84686 | mac | The window buttons jumped to the corner on a title change or when hovering the green button (Vertical) | Sources/Kite/UI/Arc/ArcSelfTest.swift:407 |
| 3.180 | 2026-12-04 | b5d84686 | mac | Hidden window buttons reappeared after a title change | `b5d84686 hidden-buttons-title-change` (the case unhides the buttons itself: AppKit does not do it in a background run) |
| 6.20 | 2026-12-04 | b5d84686 | mac | Moving to the green button in a window made the traffic lights jump into the top left corner | `b5d84686 buttons-stay-in-place` (both layouts; title change and re-tiling, no real hover) |
| 3.95 | 2026-12-06 | f5f7308d | mac | A click outside the command bar didn't close it where the dim backdrop is hidden | Sources/Kite/UI/Shared/ParitySelfTest.swift:385, :392 |
| 3.117 | 2026-12-07 | d12373ff | mac | A prompt from an agent, or a background run's alert, brought Kite to the front, switched the Space and took the keyboard | `d12373ff agent-prompt-stays-back` (the prompt counts as an agent presentation, is held and answers. Not covered: the refusal in a non-background Kite (KiteApplication.allowsActivation reads AppDelegate.isBackground; needs a parameter)) |
| 3.45 | 2026-12-07 | 63761a26 | mac | Switching layout just after closing a window rebuilt its interface and made web views for closed tabs | `63761a26 layout-switch-closed-window` |
| 4.146 | 2026-12-14 | 81377f97 | mac | Tab switcher and command bar overflowed small windows | Sources/Kite/UI/Arc/ArcSelfTest.swift:291,1319,1322 |
| 4.180 | 2026-12-14 | 6d1d1d77 | mac | A restored Horizontal window could open without any tab | `6d1d1d77 restored-window-without-tab` |
| 4.222 | 2026-12-16 | 729ece82,dd000ddf,e9eb4c32,2a24572e,43f463b3 | mac | Kite's hidden windows slid into view when switching Spaces | duplicate: 2a24572e hidden-window-distance same bug as 6.2 |
| 6.2 | 2026-12-16 | 2a24572e | mac | While the user switched Spaces, hidden windows parked 400 pt beside the display slid through the picture | `2a24572e hidden-window-distance` |

## Reported on 28 December 2026

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 8.1 | 2026-12-28 | dec28 | mac | Kite quit when a full-screen Chromium page opened a tab unrelated to it (`noopener`) | `dec28 full-screen-opens-tab` |
| 8.2 | 2026-12-28 | dec28 | mac | A screenshot dropped on a Chromium page had a name but could not be read | `dec28 screenshot-drop` |
| 8.3 | 2026-12-28 | dec28 | mac | Choosing a space's color changed nothing with Page colors or Black and white; an only space had no icon | `dec28 space-colors` |

## Found on 30 December 2026

| # | Fixed | Commit | On | Bug | Test |
|---|---|---|---|---|---|
| 9.1 | 2026-12-30 | dec30 | mac | The whole sample files were sent every day, and a full pointer file was never sent (over the size limit) | `dec30 only-new-samples-sent` |
| 9.2 | 2026-12-30 | dec30 | mac | The pointer net was worse than the rule it is given, and useless movements pushed out the useful ones | `dec30 pointer-net-learns`; PointerPredictSelfTest (one of eight stored) |
| 9.4 | 2026-12-30 | dec30 | mac | A new space couldn't be named with a page open: the first letter gave the keyboard back to the page (every text field in a popover) | `dec30 name-a-space` |
| 9.5 | 2026-12-30 | dec30 | mac | Allow in a Chromium tab's permission prompt never allowed anything (camera, location, notifications …) | `dec30 chromium-allow` |
| 9.6 | 2026-12-30 | dec30 | mac | The next Ardia engine calls Kite with a method it didn't have, which would have quit Kite when a page opened a window | `dec30 unknown-engine-call` |
| 9.7 | 2026-12-30 | dec30 | mac | Deleting browsing data left the history, cookies, storage and cache of Chromium tabs | `dec30 chromium-data-deleted`, `dec30 chromium-data-deleted-later` |
| 9.8 | 2026-12-30 | dec30 | mac | Chromium tabs didn't send Global Privacy Control although the setting was on | `dec30 chromium-gpc` |
| 9.9 | 2026-12-30 | dec30 | mac | A Chromium tab with a silent call, a live connection or the camera on was put to sleep | `dec30 chromium-call-stays-awake` |
| 9.10 | 2026-12-30 | dec30 | mac | What Chromium tabs were allowed or refused was stored for good, unseen | `dec30 chromium-permissions-listed`, `dec30 permission-prompt-withdrawn` |
| 9.11 | 2026-12-30 | dec30 | mac | Every closed or sleeping tab left its scripts and last address in memory, private windows too | `dec30 closed-tab-scripts-freed` |
| 9.12 | 2026-12-30 | dec30 | mac | Agents saw a page inside a focusable box (every GitHub repository) as one cut-off line | `dec30 snapshot-focusable-wrapper` |
