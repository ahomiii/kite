# Page fullscreen on macOS

Kite leaves the Fullscreen API with WebKit. A site gets its native promise, trusted
events, iframe permissions and `:fullscreen` styles. The browser F shortcut uses
the same API. A user stylesheet centers the picture when the video itself is the
fullscreen element.

The WebKit UI-process client gives Kite the viewport change before WebCore lays
out the fullscreen element. Kite prepares a borderless window on the browser’s
display, or inside its tile in a macOS split-screen Space. The browser window
keeps its original frame. WebKit draws the destination viewport in the same web
view. After the site’s fullscreenchange handlers and the corresponding WebKit
drawing update, Kite exchanges the visible surfaces. When a video is present,
the bridge checks its rectangle on two consecutive rendering frames. For a
return to the same viewport, it also compares the picture with its inline
rectangle from the initiating gesture. WebKit's completed exit layout starts
the move back into the pane. Kite lays out the video layer with implicit
animations disabled before the swap and on presentation updates for the next
half-second. The notch inset positions
the exit hint. The web view fills the window’s bounds. On exit its original pane
owns its geometry again. If WebKit omits an exit callback, the fullscreen
delegate and bounded timers restore the page. A rapid reversal keeps the
visible surface until WebKit paints the new destination.

A page that is slow to lay out for the screen (a busy Mac, a heavy site) keeps the
screen: Kite shows its window after 0.45 s either way and brings the page back only
when nothing answers for 4 more seconds.

## The F key

- **Entering.** The site has the first turn. If it neither uses the key nor asks for
  fullscreen, Kite takes the largest playing video, its player, or its frame.
- **Leaving.** `FullscreenWindow` leaves by itself, without asking the page, when a
  live video is on the screen and no text is being typed. That covers a player in an
  embedded frame, a page that is busy, and lost keyboard focus. The key's repeats and
  its release are kept from the page, so a site that toggles on those can't go back in.
- **The page's script decides the rest**: a text field in the fullscreen element is
  typed into (one hidden behind it is not), and a canvas over most of the screen
  without a video is a game or a drawing board that keeps its F.

`-KiteFullscreenKeyProbe <url>` (`PageFullscreenKeyProbe.swift`) presses F on a real
site in each of these states, in either engine. Dec 21: X, Vimeo and YouTube leave
every time. Signed out, X uses the first F for its sign-in prompt.

The client uses the dynamically resolved `WKPageSetFullScreenClientForTesting`
SPI. Kite checks the available client and completion-listener ABI. WebKit's
system fullscreen controller handles versions without a supported interface.
That fallback uses the system transition. Apple’s fullscreen delegate provides
lifecycle notifications. Its default macOS controller takes a placeholder image
and animates a separate window. Chromium also coordinates window resizing with
a compositor frame of the requested size. [WebKit controller](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/mac/WKFullScreenWindowController.mm) · [WebKit client](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/API/C/WKPageFullScreenClient.h) · [Chromium compositor design](https://chromium.googlesource.com/playground/chromium-org-site/+/b397a6a505b620f11f9b7f62243a9b89cca3fc5a/developers/design-documents/chromium-graphics/mac-delegated-rendering/index.md)

## Evidence from the previous implementation

- In the Netflix phone recording, a representative 320-pixel-wide frame has
  approximately 70 camera pixels of black above the picture and 10 below. In an
  isolated debug build of `001b66f`, the transformed-player fixture reported a
  1512×982 viewport and a 384×216 player at (0, 0). Its final captured appearance
  arrived 690 ms after F. The popover implementation published fullscreen state
  while CSS still saw an ordinary element. The replica confirms that mechanism.
  The protected Netflix page’s DOM was unavailable.
- The YouTube recording contains four grey intervals measuring 0.48–0.58 s.
  In the baseline YouTube-shaped fixture, the restored player was 560×315 while
  Kite pinned the video at 640×360. The browser switched back at 86 ms, and the
  pin remained through 446 ms. The previous renderer combined a captured page,
  a cutout and a separately transformed live surface. The phone recording shows
  a smaller moving picture inside the grey player. It contains no compositor
  trace that would identify the exact mask or layer producing those pixels.

## Off-screen verification

Run the `fullscreen` self-test from the repository with the debug app, a fresh
`-KiteDataDir`, `-KiteBackground YES` and `-KiteMuteVerificationPages YES`.
The README has the invocation. `-KiteFullscreenTrace YES` prints WebKit callbacks
and native rectangles. `-KiteFullscreenFrameOutput` accepts an existing directory
for first-failure images.

The test captures the two app-owned windows together. It checks the picture's
edges, interior and letterbox against independently computed inline and
display-sized rectangles. Hardware video planes may be absent from an off-screen
WindowServer capture. A silent H.264 file supplies known colors, a moving marker,
decoder timestamps and per-video-frame geometry. Protected physical scanout
requires the display check below.

Three runs on the development Mac captured 2,323 samples across 72 transitions in
the transformed, normal and theater fixtures, using both browser layouts. All
samples matched their expected picture within one point. From input to the first
observed destination sample, entry took 34–56 ms (median 42 ms) and exit took
26–90 ms (median 34.5 ms). These are off-screen sampling times. A camera is
needed to measure the first physical display refresh.

The debug hosted-video probe samples the GPU surface’s presentation-layer
rectangle every 1/120 s. It compares with the independent, aspect-fitted player
rectangle after the swap and counts missing surfaces separately. Before the
two-frame gate, normal YouTube exit had 20 misplaced samples in three exits.
With the gate, three consecutive local fullscreen suite runs passed all 169
checks, including 2,203 poster samples and 774 hosted H.264 samples. The
following signed-out results cover three entries and three exits per player
on the development Mac.

| Player | Hosted samples after swap | Misplaced | Native exit hold, ms | F to visible exit, ms |
| --- | ---: | ---: | --- | --- |
| YouTube normal, 16:9 | 970 | 0 | 382, 346, 341 | 393, 356, 345 |
| YouTube normal, 4:3 | 960 | 0 | 400, 381, 364 | 403, 388, 370 |
| YouTube theater | 1,042 | 0 | 304, 201, 214 | 311, 204, 218 |
| Vimeo | 1,175 | 0 | 20, 20, 22 | 26, 31, 28 |
| Twitch clip | 1,128 | 0 | 93, 82, 91 | 104, 86, 111 |

YouTube's decoded picture remained available while its off-screen player paused.
Vimeo’s 1280×720 video and the public Twitch clip both played continuously.
Two Twitch live channels supplied no hosted video or decoded stream. Their live
playback could not be verified. For another signed-out run, add `-KiteFullscreenSiteProbe <url>`
to the background fullscreen test. Add `-KiteFullscreenTheater YES` for YouTube
theater. The test exits unsuccessfully if the layer is missing or playback stops.

The presentation window participates in Mission Control using AppKit's managed
behavior. Its frame follows the owner in native fullscreen, including when the
Space reserves the camera housing or the window occupies one tile. Physical
Space animations require the owner check below. [AppKit managed window behavior](https://developer.apple.com/documentation/appkit/nswindow/collectionbehavior-swift.struct/managed)

## Physical-display verification

1. From this branch, run `scripts/verify-fullscreen-on-screen.sh brave`. It builds
   an isolated debug app and opens a muted, moving local player. The script prints
   the fixture URL. Command-Q in this app or Control-C in its terminal ends the
   run and removes its temporary files.
2. On the built-in display, film the player at the highest available frame rate.
   Enter with F, press Space twice, and exit with F. Enter with the site's
   **Fullscreen** button and exit with Escape. Check every transition frame for
   the moving bar, equal letterboxes and a clean return to the original player.
   The first Space should pause without a click.
   Also press F twice quickly and press F again as the exit begins. Check that the
   player responds to the next Space and that one window remains after exiting.
3. At the printed URL, repeat with `?layout=youtube&play=1`,
   `?layout=theater&play=1` and `?layout=plain&play=1`. Try the native video
   controls in the plain fixture. Repeat on the external display at its usual
   scaling, including with the browser window on the non-primary display.
4. Put the browser in a macOS fullscreen Space using the green button or
   Control-Command-F. Repeat page entry and exit. Switch Spaces while playing,
   open Mission Control, swipe between Spaces, come back and press Space immediately.
   Watch for a fullscreen window remaining on the desktop or extending above its
   tile. Repeat with a Kite split pane, then with the browser tiled beside another app. Check that the other tile keeps
   its area and the original pane regains focus.
5. Open a second test browser window. Switch windows and tabs while a player is
   fullscreen. Verify that only the owning session exits and each window keeps its
   previous position. Repeat the run using `scripts/verify-fullscreen-on-screen.sh arc`.
6. Use public signed-out YouTube, Twitch and Vimeo players in the isolated app.
   For Netflix, use an accessible public preview. Verification of a protected
   title requires an owner-observed playback session with access to that title.
