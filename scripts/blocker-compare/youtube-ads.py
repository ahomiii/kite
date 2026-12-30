#!/usr/bin/env python3
"""YouTube ad regression check (NETWORK: plays real YouTube videos, logged out).

Starts the debug Kite headless with its own data dir, opens each video, starts playback
with a real click, watches the player for a while (and seeks into the video once, which is
where mid-rolls fire), and reports per video whether the player showed an ad, whether the
content played, and whether YouTube showed its ad-blocker wall or a player error. Then the
search results, a Shorts feed and the home page are checked for promoted items.

  python3 -I scripts/blocker-compare/youtube-ads.py [options] [VIDEO_ID | URL ...]
    --off            ad blocking off (the baseline: shows that these videos carry ads right now)
    --runs N         rounds over the video list (default 1); each round uses a new tab state
    --watch S        seconds watched from the start of each video (default 30)
    --seek S         seconds watched after seeking to 55 % of the video (default 15; 0: no seek)
    --chain N        after the direct loads, N more videos reached by clicking a related video
                     (in-page navigations, default 6)
    --no-feeds       skip search / Shorts / home
    --data DIR       reuse a data dir (compiled lists and website data, i.e. a sign-in, stay)
    --sign-in        with --data: opens Kite ON SCREEN (muted) with that data dir at Google's sign-in page,
                     for the owner to sign in to YouTube by hand; quits Kite as soon as YouTube sees the
                     account (or after 15 minutes). Nothing is checked. Run it once per profile.
    --signed-in      the check must run signed in (the --data profile of a --sign-in): exits 1 if YouTube
                     does not see an account; every watch line says whether it was signed in
    --no-control     skip the control below
    --arg "…"        extra launch arguments for Kite
    --json FILE      write every result as JSON lines

The control: YouTube serves some visitors no ads at all (seen December 2026: one profile got none
on any video with blocking off, the next one an ad on every video), and then a clean check proves
nothing. So two videos are first played with blocking OFF in the same profile and must show an ad;
without --data up to 5 fresh profiles are tried. Exit status 2 if none is served ads.

Exit status 0: no ad, no wall, no player error, and every video played. 1 otherwise
(with --off the status is always 0: ads are expected there).

Signed in (the owner's own account; no credentials are ever stored or typed by the script):
  python3 -I scripts/blocker-compare/youtube-ads.py --sign-in --data ~/kite-youtube-profile
  python3 -I scripts/blocker-compare/youtube-ads.py --signed-in --data ~/kite-youtube-profile
  python3 -I scripts/blocker-compare/youtube-ads.py --signed-in --data ~/kite-youtube-profile --off   # baseline
"""
import atexit, json, os, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from kitedriver import Kite, HERE, remove_profile, strip_comments

SAMPLER = strip_comments(HERE + '/youtube-sampler.js')
# Music videos (the most monetised), long videos (mid-rolls), mainstream channels.
DEFAULT_VIDEOS = [
    'kJQP7kiw5Fk',  # Luis Fonsi – Despacito (music, 4:41)
    'JGwWNGJdvx8',  # Ed Sheeran – Shape of You (music, 4:23)
    '9bZkp7q19f0',  # PSY – Gangnam Style (music, 4:12)
    'OPf0YbXqDm0',  # Mark Ronson – Uptown Funk (music, 4:30)
    '0e3GPea1Tyg',  # MrBeast – $456,000 Squid Game (25 min: mid-rolls)
    'aircAruvnKk',  # 3Blue1Brown – neural networks (19 min)
    'dQw4w9WgXcQ',  # Rick Astley – Never Gonna Give You Up (music)
    'hY7m5jjJ9mM',  # CATS will make you LAUGH (compilation, 10+ min)
]
SEARCHES = ['car insurance', 'best vpn', 'online casino bonus', 'buy laptop']


def watch_url(v):
    return v if v.startswith('http') else 'https://www.youtube.com/watch?v=' + v


CONSENT_JS = """(() => {
  if (location.host.startsWith('consent.')) {
    const b = [...document.querySelectorAll('button, input[type=submit]')].find(b => /reject|elutas|ablehnen/i.test(b.innerText || b.value || b.getAttribute('aria-label') || ''));
    if (b) { b.click(); return 'rejected'; }
    return 'consent page';
  }
  const box = document.querySelector('ytd-consent-bump-v2-lightbox tp-yt-paper-dialog, ytd-consent-bump-v2-lightbox');
  if (!box || !box.querySelector('button')) return document.cookie.includes('SOCS=') ? 'answered' : 'none';
  const b = [...box.querySelectorAll('button')].find(b => /^reject|elutas|ablehnen/i.test(((b.getAttribute('aria-label') || '') + ' ' + (b.innerText || '')).trim()));
  if (b) { b.click(); return 'rejected'; }
  return 'dialog without a reject button';
})()"""


def consent(kite, wait=6):
    """A logged-out EU visit gets "Before you continue to YouTube", which keeps the player
    paused until it is answered: reject, as a careful user would. The answer is stored in the
    data dir's cookies (SOCS), so it is asked once per profile."""
    end = time.time() + wait
    state = None
    while time.time() < end:
        state = kite.js(CONSENT_JS)
        if state == 'rejected':
            time.sleep(2.5)
            return True
        if state == 'answered': return False
        time.sleep(0.7)
    return False


PLAY_STATE = """(() => { const p = document.getElementById('movie_player'); const v = p && p.querySelector('video');
  return JSON.stringify({ player: !!p, t: v ? v.currentTime : -1, paused: v ? v.paused : true, ad: !!p && p.classList.contains('ad-showing') }); })()"""


def advancing(kite, wait=1.6):
    a = kite.js(PLAY_STATE); time.sleep(wait); b = kite.js(PLAY_STATE)
    return isinstance(a, dict) and isinstance(b, dict) and b['t'] > a['t'] + 0.2


def start_playback(kite):
    """Makes the player play, as a user pressing play would; returns how it started."""
    if advancing(kite): return 'autoplay'
    for selector in ('.ytp-large-play-button', '.ytp-play-button'):
        kite.call('click', {'selector': selector})
        if advancing(kite): return 'click ' + selector
    kite.js("(() => { const p = document.getElementById('movie_player'); try { p.playVideo(); } catch (e) { return String(e); } return 'ok'; })()")
    if advancing(kite): return 'playVideo()'
    kite.js("(() => { const p = document.getElementById('movie_player'); try { p.mute(); p.playVideo(); } catch (e) { return String(e); } return 'ok'; })()")
    return 'muted playVideo()' if advancing(kite) else 'did not start'


def finish_watch(kite, seconds, seek_seconds):
    how = start_playback(kite)
    time.sleep(seconds)
    seeked = None
    if seek_seconds > 0:
        # Seeking past a mid-roll cue point makes the player run that ad break.
        seeked = kite.js("(() => { const p = document.getElementById('movie_player'); try { const d = p.getDuration(); if (!(d > 60)) return null; p.seekTo(Math.floor(d * 0.55), true); return Math.floor(d * 0.55); } catch (e) { return String(e); } })()")
        if seeked is not None: time.sleep(seek_seconds)
    report = kite.js('JSON.stringify(window.__kiteYT ? window.__kiteYT.report() : {missing: true})')
    if not isinstance(report, dict): report = {'raw': str(report)[:300]}
    report.update(start=how, seekedTo=seeked)
    return report


def watch(kite, video, seconds, seek_seconds):
    """A direct load of the watch page (a pasted link, a bookmark, a reload)."""
    url = watch_url(video)
    t0 = time.time()
    kite.navigate(url)
    if consent(kite):
        # Rejecting leaves the page half-started: load the video again, as a visit with the answer stored.
        kite.navigate(url)
    kite.call('wait_for', {'selector': '#movie_player', 'state': 'attached', 'timeout': 15000}, timeout=30)
    kite.js(SAMPLER)
    report = finish_watch(kite, seconds, seek_seconds)
    report.update(kind='watch', via='load', requested=url, wall_s=round(time.time() - t0, 1))
    return report


NEXT_JS = """(() => {
  const here = new URLSearchParams(location.search).get('v');
  const seen = window.__kiteSeen = window.__kiteSeen || new Set();
  if (here) seen.add(here);
  const links = [...document.querySelectorAll('#secondary a[href^="/watch?v="], ytd-watch-next-secondary-results-renderer a[href^="/watch?v="], #related a[href^="/watch?v="], ytd-search a#video-title[href^="/watch?v="], ytd-search a[href^="/watch?v="]')];
  for (const a of links) {
    const id = new URL(a.href, location.href).searchParams.get('v');
    if (!id || seen.has(id) || a.href.includes('&list=')) continue;
    const r = a.getBoundingClientRect();
    if (r.width < 10 || r.height < 10) continue;
    seen.add(id);
    if (window.__kiteYT) window.__kiteYT.reset();
    a.click();
    return id;
  }
  return null;
})()"""


def watch_next(kite, seconds, seek_seconds):
    """An in-page navigation: clicks the next related video (or search result), as a user does.
    The document stays, so the player gets the next video from YouTube's API, not from the page."""
    t0 = time.time()
    if kite.js('!!window.__kiteYT') is not True: kite.js(SAMPLER)
    target = kite.js(NEXT_JS)
    if not isinstance(target, str) or len(target) < 6:
        return {'kind': 'watch', 'via': 'click', 'requested': 'next video', 'raw': 'no related video to click: %s' % str(target)[:80]}
    end = time.time() + 12
    while time.time() < end and target not in str(kite.js('location.href')): time.sleep(0.4)
    report = finish_watch(kite, seconds, seek_seconds)
    report.update(kind='watch', via='click', requested=watch_url(target), wall_s=round(time.time() - t0, 1))
    return report


FEED_JS = """(() => {
  const visible = el => { if (!el || !el.isConnected) return false; const r = el.getBoundingClientRect(); if (r.width < 20 || r.height < 20) return false; const s = getComputedStyle(el); return s.display !== 'none' && s.visibility !== 'hidden'; };
  const sels = ['ytd-ad-slot-renderer', 'ytd-in-feed-ad-layout-renderer', 'ytd-promoted-sparkles-web-renderer', 'ytd-promoted-video-renderer', 'ytd-display-ad-renderer',
    'ytd-banner-promo-renderer', '#masthead-ad', 'ytd-search-pyv-renderer', 'ytd-statement-banner-renderer', 'ytd-video-masthead-ad-v3-renderer', 'ytd-primetime-promo-renderer',
    'ytd-brand-video-singleton-renderer', 'ytd-brand-video-shelf-renderer', 'ytd-ad-inline-playback-renderer', 'feed-ad-metadata-view-model', 'ad-badge-view-model',
    'ytd-reel-video-renderer[is-active] ytd-ad-slot-renderer', '.ytwReelsPlayerOverlayLayoutViewModelHostSponsored', 'ytd-carousel-ad-renderer', 'ytd-text-image-no-button-layout-renderer',
    'ytd-shopping-companion-ad-renderer', 'ytd-movie-offer-module-renderer'];
  const hits = {};
  for (const s of sels) { let n = 0; try { n = [...document.querySelectorAll(s)].filter(visible).length; } catch (e) {} if (n) hits[s] = n; }
  // Text badges: "Sponsored" / "Ad" labels on results, as a second opinion on the tag names.
  const badges = [...document.querySelectorAll('ytd-badge-supported-renderer, .badge-shape-wiz__text, badge-shape, .ytd-ad-slot-renderer, span.ytd-badge-supported-renderer')].filter(visible)
    .filter(b => /^(sponsored|ad|szponzor(ált|alt)|hirdet[ée]s)$/i.test((b.innerText || '').trim())).length;
  const items = [...document.querySelectorAll('ytd-video-renderer, ytd-rich-item-renderer, yt-lockup-view-model, ytd-reel-video-renderer, ytd-compact-video-renderer')].filter(visible).length;
  const p = document.getElementById('shorts-player') || document.getElementById('movie_player');
  let isAdShort = null;
  try { const d = p && p.getVideoData && p.getVideoData(); isAdShort = d ? !!d.isAd : null; } catch (e) {}
  return JSON.stringify({ url: location.href, title: document.title.slice(0, 60), ads: hits, adCount: Object.values(hits).reduce((a, b) => a + b, 0), sponsoredBadges: badges, items, isAdShort,
    adRequests: performance.getEntriesByType('resource').filter(e => /\\/pagead\\/(?!id\\b)|doubleclick\\.net|\\/api\\/stats\\/ads/.test(e.name)).length });
})()"""


def feed(kite, kind, url, scrolls=4):
    kite.navigate(url)
    consent(kite)
    kite.idle(idle_ms=1200, timeout=12000)
    worst = None
    for i in range(scrolls + 1):
        r = kite.js(FEED_JS)
        if isinstance(r, dict) and (worst is None or r['adCount'] + r['sponsoredBadges'] > worst['adCount'] + worst['sponsoredBadges'] or (r['items'] > worst['items'] and r['adCount'] == worst['adCount'])):
            worst = r
        if i < scrolls:
            kite.call('scroll', {'direction': 'down', 'amount': 1400})
            time.sleep(2)
    worst = worst or {'raw': 'no result'}
    worst.update(kind=kind, requested=url)
    return worst


def shorts(kite, count=14):
    kite.navigate('https://www.youtube.com/shorts/')
    consent(kite)
    time.sleep(4)
    seen, ad_shorts, ads = 0, 0, {}
    for i in range(count):
        r = kite.js(FEED_JS)
        if isinstance(r, dict):
            seen += 1
            if r.get('isAdShort') or r['adCount'] or r['sponsoredBadges']:
                ad_shorts += 1
                for k, v in r['ads'].items(): ads[k] = ads.get(k, 0) + v
                if r.get('isAdShort'): ads['isAd'] = ads.get('isAd', 0) + 1
        kite.call('press_key', {'key': 'ArrowDown'})
        time.sleep(2.5)
    return {'kind': 'shorts', 'requested': 'https://www.youtube.com/shorts/', 'url': kite.js('location.href'), 'shortsSeen': seen, 'adShorts': ad_shorts, 'ads': ads,
            'adCount': ad_shorts, 'sponsoredBadges': 0, 'items': seen}


def verdict(r, off):
    """Problems of one result ([] = clean)."""
    problems = []
    if r['kind'] == 'watch':
        if r.get('missing') or 'raw' in r: return ['no report']
        if r.get('ad'): problems.append('AD in player (%s, %d ms)' % (','.join(sorted(r['signals'])), r['adMs']))
        if r.get('wall'): problems.append('ad-blocker wall')
        if r.get('error'): problems.append('player error: ' + r['error'])
        if r.get('playability'): problems.append('unplayable: ' + r['playability'])
        if r.get('pageAds'): problems.append('page ads: ' + ','.join(r['pageAds']))
        if not r.get('ad') and r.get('contentPlayed', 0) < 3: problems.append('content did not play (%.1f s, %s)' % (r.get('contentPlayed', 0), r.get('start')))
    else:
        if r.get('adCount'): problems.append('promoted items: ' + json.dumps(r.get('ads')))
        elif r.get('sponsoredBadges'): problems.append('%d "Sponsored" badges' % r['sponsoredBadges'])
    return problems


def line(r, problems):
    if r['kind'] == 'watch':
        resp = r.get('response') or {}
        req = r.get('requests') or {}
        return '%-11s %-5s %-4s start %5s ms  played %5.1f s  buffering %4d ms  placements %s/%s/%s  ad pings %d  %s  %s' % (
            (r.get('videoId') or r['requested'][-11:]), r.get('via', ''), 'AD' if r.get('ad') else 'ok', r.get('firstContentMs'), r.get('contentPlayed', 0), r.get('bufferingMs', 0),
            resp.get('adPlacements', '-'), resp.get('adSlots', '-'), resp.get('playerAds', '-'),
            req.get('statsAds', 0) + req.get('pagead', 0) + req.get('doubleclick', 0) + req.get('activeview', 0), (r.get('title') or '')[:34], '; '.join(problems))
    return '%-11s %-4s items %3s  %s  %s' % (r['kind'], 'AD' if problems else 'ok', r.get('items'), r.get('requested', '')[24:70], '; '.join(problems))


SIGN_IN_URL = 'https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2F'
# YouTube's own flag in every page's config: true when it sees a signed-in account.
LOGGED_IN_JS = "(() => { try { return JSON.stringify({ loggedIn: !!(window.ytcfg && ytcfg.get('LOGGED_IN')) }); } catch (e) { return JSON.stringify({ loggedIn: null }); } })()"


def signed_in(kite):
    kite.navigate('https://www.youtube.com/')
    kite.idle(1000, 15000)
    state = kite.js(LOGGED_IN_JS)
    return isinstance(state, dict) and state.get('loggedIn') is True


def sign_in(data, extra):
    """Kite on screen, muted, with the profile at `data`, open at Google's sign-in for YouTube. The
    owner signs in by hand; Kite quits as soon as YouTube sees the account."""
    print('Opening Kite (muted) with the profile %s. Sign in to YouTube in its window; it quits by itself once '
          'YouTube sees your account (or after 15 minutes).' % data, flush=True)
    with Kite(data, blocking=True, extra=extra, mode='screen') as kite:
        kite.call('new_tab', {'url': SIGN_IN_URL, 'for_user': True})
        end = time.time() + 15 * 60
        while time.time() < end:
            time.sleep(10)
            cookies = kite.call('get_cookies', {'url': 'https://www.youtube.com/'}, all_text=True)
            if 'LOGIN_INFO' in cookies or 'SAPISID' in cookies:
                time.sleep(3)
                if signed_in(kite):
                    print('Signed in: YouTube sees the account. Kite is quitting; run the check with --signed-in --data %s' % data, flush=True)
                    return 0
        print('Not signed in after 15 minutes; Kite is quitting.', flush=True)
        return 1


def serves_ads(data, extra):
    """Whether YouTube shows this profile ads with blocking off (two heavily monetised videos)."""
    with Kite(data, blocking=False, extra=extra) as kite:
        reports = [watch(kite, v, 8, 0) for v in DEFAULT_VIDEOS[:2]]
    ads = sum(1 for r in reports if r.get('ad'))
    print('== control, blocking OFF in the same profile: an ad on %d of %d videos' % (ads, len(reports)), flush=True)
    return ads > 0


def main():
    args = sys.argv[1:]
    off, runs, seconds, seek, feeds, data, extra, out, videos, chain = False, 1, 30, 15, True, None, [], None, [], 6
    want_sign_in, need_signed_in, control = False, False, True
    i = 0
    while i < len(args):
        a = args[i]
        if a == '--off': off = True
        elif a == '--runs': runs = int(args[i + 1]); i += 1
        elif a == '--watch': seconds = float(args[i + 1]); i += 1
        elif a == '--seek': seek = float(args[i + 1]); i += 1
        elif a == '--chain': chain = int(args[i + 1]); i += 1
        elif a == '--no-feeds': feeds = False
        elif a == '--data': data = args[i + 1]; i += 1
        elif a == '--arg': extra += args[i + 1].split(); i += 1
        elif a == '--json': out = args[i + 1]; i += 1
        elif a == '--no-control': control = False
        elif a == '--sign-in': want_sign_in = True
        elif a == '--signed-in': need_signed_in = True
        else: videos.append(a)
        i += 1
    videos = videos or DEFAULT_VIDEOS
    # The website data store is named after the folder's path: the same spelling every time.
    data = os.path.abspath(os.path.expanduser(data)) if data else None
    if (want_sign_in or need_signed_in) and not data:
        raise SystemExit('--sign-in / --signed-in need --data DIR: the profile that keeps the sign-in')
    if want_sign_in:
        sys.exit(sign_in(data, extra))
    results, bad = [], 0
    sink = open(out, 'a') if out else None
    if control and not off:
        served = False
        for _ in range(1 if data else 5):
            profile = data
            if not data:
                profile = tempfile.mkdtemp(prefix='kite-youtube.')
                atexit.register(remove_profile, profile)
            served = serves_ads(profile, extra)
            if served: break
        if not served:
            print('== INCONCLUSIVE: YouTube serves this profile no ads, so a clean check would prove nothing', flush=True)
            sys.exit(2)
        data = profile
    with Kite(data, blocking=not off, extra=extra) as kite:
        account = signed_in(kite) if need_signed_in else None
        if need_signed_in:
            print('== signed in: %s' % ('yes' if account else 'NO (run --sign-in with this --data first)'), flush=True)
            if not account:
                sys.exit(1)
        def record(r, run):
            nonlocal bad
            problems = verdict(r, off)
            r.update(run=run, blocking=not off, problems=problems, at=round(time.time(), 1), signedIn=account)
            results.append(r)
            if problems: bad += 1
            print(line(r, problems), flush=True)
            if sink: sink.write(json.dumps(r) + '\n'); sink.flush()
        for run in range(1, runs + 1):
            print('== round %d/%d, ad blocking %s' % (run, runs, 'OFF' if off else 'on'), flush=True)
            for v in videos:
                record(watch(kite, v, seconds, seek), run)
            for _ in range(chain):
                record(watch_next(kite, seconds, seek), run)
            if feeds:
                for q in SEARCHES[:2] if run > 1 else SEARCHES:
                    record(feed(kite, 'search', 'https://www.youtube.com/results?search_query=' + q.replace(' ', '+')), run)
                record(shorts(kite), run)
                record(feed(kite, 'home', 'https://www.youtube.com/', scrolls=2), run)
    watches = [r for r in results if r['kind'] == 'watch']
    ads = sum(1 for r in watches if r.get('ad'))
    played = sum(1 for r in watches if r.get('contentPlayed', 0) >= 3)
    print('== %d watches: %d with an ad, %d played, %d walls, %d errors; %d feed checks with promoted items' % (
        len(watches), ads, played, sum(1 for r in watches if r.get('wall')), sum(1 for r in watches if r.get('error') or r.get('playability')),
        sum(1 for r in results if r['kind'] != 'watch' and r['problems'])), flush=True)
    sys.exit(0 if off or bad == 0 else 1)


if __name__ == '__main__':
    main()
