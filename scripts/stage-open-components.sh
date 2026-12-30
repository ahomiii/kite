#!/bin/bash
# Assembles the third-party sources of one Kite version: the GPL / LGPL programs and code Kite ships, with the
# upstream source archives that are not in the repository (FFmpeg, LAME, yt-dlp, Python…). publish-release.sh
# attaches it to the release; Kite's own source is published by publish-source.sh. It never pushes anything.
#
#   scripts/stage-open-components.sh <kite version> <outdir>
#
# Contents of <outdir>:
#   README.md                     what each part is and how to build the helper
#   Package.swift, Tools/         kite-filter-tool (GPL-3.0-only), buildable standalone
#   ThirdParty/SafariConverterLib AdGuard's library as Kite builds it, MODIFICATIONS.md +
#                                 kite-modifications.patch against upstream 4.3.0
#   ThirdParty/PunycodeSwift, ThirdParty/swift-psl   the tool's MIT dependencies (+ PSL data)
#   ThirdParty/upstream-sources   unminified AdGuard ExtendedCss + Scriptlets, uBO scriptlets
#   ThirdParty/AdGuard*, uBlockScriptlets             the builds Kite ships from them
#   ThirdParty/filters            the pinned filter-list snapshots and Kite's local rules
#   injection-templates/          Kite's JavaScript wrappers around those libraries (GPL-3.0)
#   scripts/                      how Kite builds its blocker data and its media tools
#   video-tools/                  FFmpeg 9.1, LAME 3.100 and yt-dlp 2026.11.23 source archives, and those of
#                                 Python and the libraries linked into Kite's yt-dlp program
#   licenses/                     every license text
#
# Network: downloads the upstream SafariConverterLib archive (for the modification diff),
# the media tools' source archives once into ${KITE_OPEN_CACHE:-.build/open-components-cache}
# (checksums verified). Builds BlockerParity (test target, debug) to export the templates.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <kite version> <outdir>" >&2; exit 64; }
VERSION="$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$2"
OUT="$(cd "$2" && pwd)"
[ -z "$(ls -A "$OUT")" ] || { echo "error: $OUT is not empty" >&2; exit 1; }
case "$OUT/" in "$ROOT/Sources/"*|"$ROOT/.git/"*) echo "error: refusing to stage inside the source tree" >&2; exit 1;; esac
CACHE="${KITE_OPEN_CACHE:-$ROOT/.build/open-components-cache}"
mkdir -p "$CACHE"
TP="$ROOT/ThirdParty"
TODAY="$(date -u +%Y-%m-%d)"

PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")"
PLIST_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Resources/Info.plist")"
if [ "$PLIST_VERSION" != "$VERSION" ]; then
  echo "warning: this checkout is Kite $PLIST_VERSION, not $VERSION; staging from this checkout anyway" >&2
fi
COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"

fetch() { # url file sha256
  local target="$CACHE/$2"
  if [ ! -f "$target" ] || ! (cd "$CACHE" && echo "$3  $2" | shasum -a 256 -c - >/dev/null 2>&1); then
    curl --fail --location --silent --show-error --retry 3 "$1" -o "$target.part"
    mv "$target.part" "$target"
  fi
  if [ -n "$3" ]; then (cd "$CACHE" && echo "$3  $2" | shasum -a 256 -c - >/dev/null) || { echo "error: checksum of $2" >&2; exit 1; }; fi
}

echo "== kite-filter-tool and its libraries"
mkdir -p "$OUT/Tools" "$OUT/ThirdParty" "$OUT/licenses" "$OUT/scripts" "$OUT/video-tools"
ditto "$ROOT/Tools/kite-filter-tool" "$OUT/Tools/kite-filter-tool"
for dir in SafariConverterLib PunycodeSwift swift-psl; do ditto "$TP/$dir" "$OUT/ThirdParty/$dir"; done
cp "$TP/PINNED_VERSIONS.json" "$TP/NOTICE.md" "$OUT/ThirdParty/"
cat > "$OUT/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
// kite-filter-tool: the filter-list converter Kite.app runs as a separate program
// (Contents/Helpers/kite-filter-tool). GPL-3.0-only. Build: swift build -c release
import PackageDescription

let vendored: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "kite-filter-tool",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "kite-filter-tool", targets: ["kite-filter-tool"])],
    targets: [
        .target(name: "Punycode", path: "ThirdParty/PunycodeSwift/Sources", exclude: ["Punycode.h"], swiftSettings: vendored),
        .target(name: "PublicSuffixList", path: "ThirdParty/swift-psl/Sources/PublicSuffixList", swiftSettings: vendored),
        .target(name: "ContentBlockerConverter", dependencies: ["Punycode", "PublicSuffixList"],
                path: "ThirdParty/SafariConverterLib/Sources/ContentBlockerConverter", swiftSettings: vendored),
        .target(name: "FilterEngine", dependencies: ["ContentBlockerConverter", "PublicSuffixList"],
                path: "ThirdParty/SafariConverterLib/Sources/FilterEngine", swiftSettings: vendored),
        .executableTarget(name: "kite-filter-tool", dependencies: ["ContentBlockerConverter", "FilterEngine", "PublicSuffixList"],
                          path: "Tools/kite-filter-tool", exclude: ["LICENSE"], swiftSettings: vendored,
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]),
    ]
)
SWIFT
cp "$ROOT/Tools/kite-filter-tool/LICENSE" "$OUT/LICENSE"

echo "== SafariConverterLib: modifications against upstream"
SCL_REV="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["SafariConverterLib"]["revision"])' "$TP/PINNED_VERSIONS.json")"
fetch "https://github.com/AdguardTeam/SafariConverterLib/archive/$SCL_REV.tar.gz" "SafariConverterLib-$SCL_REV.tar.gz" ""
UPSTREAM="$(mktemp -d)"
trap 'rm -rf "$UPSTREAM"' EXIT
tar -xzf "$CACHE/SafariConverterLib-$SCL_REV.tar.gz" -C "$UPSTREAM"
UP="$(find "$UPSTREAM" -maxdepth 1 -mindepth 1 -type d | head -1)"
PATCH="$OUT/ThirdParty/SafariConverterLib/kite-modifications.patch"
(cd "$UPSTREAM" && mkdir -p a b && cp -R "$UP/Sources" a/ && cp -R "$TP/SafariConverterLib/Sources" b/ \
   && { diff -ruN a/Sources/ContentBlockerConverter b/Sources/ContentBlockerConverter; diff -ruN a/Sources/FilterEngine b/Sources/FilterEngine; } > "$PATCH" || true)
CHANGED="$(grep -E '^\+\+\+ b/' "$PATCH" | sed -E 's#^\+\+\+ b/([^	]*).*#\1#' | sort -u)"
{
  echo "# Modifications to AdGuard SafariConverterLib"
  echo
  echo "This tree is AdGuard SafariConverterLib 4.3.0 (upstream revision \`$SCL_REV\`,"
  echo "https://github.com/AdguardTeam/SafariConverterLib), reduced to the \`ContentBlockerConverter\`"
  echo "and \`FilterEngine\` targets (the CLI, tests and the JavaScript \`Extension/\` folder are not"
  echo "used by Kite and were left out) and modified for Kite. Licensed under the GPL-3.0-only"
  echo "(\`LICENSE\`). Kite uses it only inside the separate program \`kite-filter-tool\`."
  echo
  echo "The complete changes are in \`kite-modifications.patch\` (unified diff of \`Sources/\`"
  echo "against the upstream revision). Staged for Kite $VERSION on $TODAY."
  echo
  echo "## Changes"
  echo
  echo "- \`native-popup-resource-type-with-document-fallback\` (from ClamBlock): \`\$popup\` rules get a"
  echo "  resource type WebKit accepts, with a document fallback."
  echo "- \`max-rules-override\`: \`convertArray(..., maxRules:)\` lets the caller take more than 150,000"
  echo "  WebKit rules and shard them itself."
  echo "- \`generic-cosmetics-export\`: \`convertArray(..., exportGenericCosmetics:)\` returns generic"
  echo "  element-hiding selectors and their exceptions instead of WebKit's global stylesheet."
  echo "- \`mapped-engine-index\`: the FilterEngine index can be read memory-mapped."
  echo "- \`badfilter-exact-options\`: a \`\$badfilter\` rule cancels only the rule with the same options"
  echo "  (\`\$third-party\`, \`\$match-case\`, \`\$important\`, \`\$method\` are compared)."
  echo "- \`rules-for-domain\`: \`FilterEngine.rules(forPermittedDomain:)\` returns the rules indexed under"
  echo "  one exact domain."
  echo
  echo "## Modified files (date of last change)"
  echo
  for file in $CHANGED; do
    date="$(git -C "$ROOT" log -1 --format=%ad --date=short -- "ThirdParty/SafariConverterLib/$file" 2>/dev/null || true)"
    echo "- \`$file\`: ${date:-$TODAY}"
  done
} > "$OUT/ThirdParty/SafariConverterLib/MODIFICATIONS.md"

echo "== JavaScript libraries and their sources"
for dir in AdGuardScriptlets AdGuardExtendedCss uBlockScriptlets upstream-sources; do ditto "$TP/$dir" "$OUT/ThirdParty/$dir"; done
ditto "$TP/filters" "$OUT/ThirdParty/filters"

echo "== Injection templates (GPL-3.0 JavaScript wrappers)"
LOG="$(mktemp)"
if ! (cd "$ROOT" && swift build --product BlockerParity > "$LOG" 2>&1); then cat "$LOG" >&2; rm -f "$LOG"; exit 1; fi
rm -f "$LOG"
KITE_VERSION="$VERSION" "$(cd "$ROOT" && swift build --show-bin-path)/BlockerParity" --dump-injection-templates "$OUT/injection-templates"
ls "$OUT/injection-templates"/*.js >/dev/null

echo "== Build scripts"
cp "$ROOT/scripts/blocker-ubo-scriptlets.mjs" "$ROOT/scripts/blocker-build-data.sh" "$ROOT/scripts/blocker-recompress.sh" \
   "$ROOT/scripts/build-video-tools.sh" "$ROOT/scripts/video-ffmpeg.c" "$ROOT/scripts/thin-archs.py" "$OUT/scripts/"
ditto "$ROOT/scripts/video-python" "$OUT/scripts/video-python"

echo "== Media tools' sources (FFmpeg, LAME, yt-dlp)"
FFMPEG_SHA="$(grep -o 'ffmpeg-9.1.tar.xz ffmpeg.tar.xz [0-9a-f]*' "$ROOT/scripts/build-video-tools.sh" | awk '{print $3}')"
LAME_SHA="$(grep -o 'lame_3.100.orig.tar.gz lame.tar.gz [0-9a-f]*' "$ROOT/scripts/build-video-tools.sh" | awk '{print $3}')"
fetch https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz ffmpeg-9.1.tar.xz "$FFMPEG_SHA"
fetch https://deb.debian.org/debian/pool/main/l/lame/lame_3.100.orig.tar.gz lame_3.100.orig.tar.gz "$LAME_SHA"
fetch https://github.com/yt-dlp/yt-dlp/releases/download/2026.11.23/yt-dlp.tar.gz yt-dlp-2026.11.23.tar.gz ""
cp "$CACHE/ffmpeg-9.1.tar.xz" "$CACHE/lame_3.100.orig.tar.gz" "$CACHE/yt-dlp-2026.11.23.tar.gz" "$OUT/video-tools/"
# Python, OpenSSL, zstd, brotli, cffi and PyCryptodome: the archives build-video-tools.sh names.
while read -r _ url _ sha; do
  case "$url" in *ffmpeg.org*|*debian.org*|*yt-dlp_macos.zip) continue;; esac
  fetch "$url" "${url##*/}" "$sha"
  cp "$CACHE/${url##*/}" "$OUT/video-tools/"
done < <(grep -E '^ *fetch https://' "$ROOT/scripts/build-video-tools.sh")
(cd "$OUT/video-tools" && shasum -a 256 *.tar.* > SHA256SUMS)
tar -xJf "$CACHE/ffmpeg-9.1.tar.xz" -C "$UPSTREAM" ffmpeg-9.1/COPYING.LGPLv2.1
tar -xzf "$CACHE/lame_3.100.orig.tar.gz" -C "$UPSTREAM" lame-3.100/COPYING
YTDLP_LICENSE="$(tar -tzf "$CACHE/yt-dlp-2026.11.23.tar.gz" | grep -E '^[^/]+/LICENSE$' | head -1)"
[ -n "$YTDLP_LICENSE" ] && tar -xzf "$CACHE/yt-dlp-2026.11.23.tar.gz" -C "$UPSTREAM" "$YTDLP_LICENSE"

echo "== Licenses"
cp "$ROOT/Tools/kite-filter-tool/LICENSE" "$OUT/licenses/GPL-3.0.txt"
cp "$TP/PunycodeSwift/LICENSE" "$OUT/licenses/PunycodeSwift-MIT.txt"
cp "$TP/swift-psl/LICENSE" "$OUT/licenses/swift-psl-MIT.txt"
cp "$TP/swift-psl/LICENSE-PublicSuffixList-data-MPL-2.0.txt" "$OUT/licenses/Public-Suffix-List-MPL-2.0.txt"
for f in "$TP"/filters/LICENSE-*; do cp "$f" "$OUT/licenses/filters-$(basename "$f")"; done
cp "$UPSTREAM/ffmpeg-9.1/COPYING.LGPLv2.1" "$OUT/licenses/FFmpeg-LGPL-2.1.txt"
cp "$UPSTREAM/lame-3.100/COPYING" "$OUT/licenses/LAME-LGPL.txt"
[ -n "$YTDLP_LICENSE" ] && cp "$UPSTREAM/$YTDLP_LICENSE" "$OUT/licenses/yt-dlp-Unlicense.txt"

echo "== README"
cat > "$OUT/README.md" <<README
# Kite $VERSION: third-party sources

The complete corresponding source of the third-party components Kite $VERSION (build $PLIST_BUILD) ships
under the GPL or the LGPL, with the scripts Kite uses to build them. Kite's own source is at
https://github.com/ahomiii/kite and is not needed to build, change or replace any of these components.

| Part | What it is in Kite.app | License |
|---|---|---|
| \`Tools/kite-filter-tool/\`, \`Package.swift\` | \`Contents/Helpers/kite-filter-tool\`: a separate program that converts ad-blocking filter lists. Kite runs it and exchanges plain data with it (stdin/stdout; formats documented at the top of \`main.swift\`). Kite links none of its code. | GPL-3.0-only |
| \`ThirdParty/SafariConverterLib/\` | AdGuard SafariConverterLib 4.3.0 with Kite's changes (\`MODIFICATIONS.md\`, \`kite-modifications.patch\`), compiled into kite-filter-tool | GPL-3.0-only |
| \`ThirdParty/PunycodeSwift/\`, \`ThirdParty/swift-psl/\` | libraries kite-filter-tool uses (swift-psl patched to read its data from a folder; data in \`swift-psl/data/\`) | MIT; PSL data MPL-2.0 |
| \`ThirdParty/AdGuardScriptlets/\`, \`ThirdParty/AdGuardExtendedCss/\`, \`ThirdParty/uBlockScriptlets/\` | the builds of AdGuard Scriptlets 2.4.2, AdGuard ExtendedCss 2.1.1 and uBlock Origin 1.77.4's scriptlets that Kite injects into web pages (\`Contents/Resources/Blocker/*.lzma\`) | GPL-3.0 |
| \`ThirdParty/upstream-sources/\` | their unminified upstream sources (\`ExtendedCss-2.1.1.tar.gz\`, \`Scriptlets-2.4.2.tar.gz\`, \`uBlock-1.77.4-scriptlets.tar.gz\`) and the Public Suffix List source; see its README and \`SOURCE_MANIFEST.json\` | GPL-3.0 / MPL-2.0 |
| \`injection-templates/\` | the JavaScript Kite wraps around those libraries in the scripts it injects (exported from Kite $VERSION; the libraries' code is replaced by \`<marker>\` comments) | GPL-3.0-only |
| \`ThirdParty/filters/\` | the filter-list snapshots Kite $VERSION's bundled blocker data is built from, \`local-rules.txt\` (Kite's own rules) and \`conversion-report.json\` | per list: GPL-3.0, MPL-2.0, CC BY 4.0 (\`filters/NOTICE.md\`) |
| \`scripts/blocker-ubo-scriptlets.mjs\` | packs uBlock Origin's scriptlets into \`scriptlets.ubo.json\` from a uBlock checkout | GPL-3.0-only |
| \`scripts/blocker-build-data.sh\`, \`scripts/blocker-recompress.sh\` | how Kite builds \`Contents/Resources/Blocker\` from \`ThirdParty/\`; the conversion runs in kite-filter-tool | GPL-3.0-only |
| \`scripts/build-video-tools.sh\`, \`scripts/video-ffmpeg.c\`, \`scripts/video-python/\`, \`scripts/thin-archs.py\`, \`video-tools/\` | how Kite builds \`Contents/Resources/VideoTools\` (ffmpeg and ffprobe as one program with static LAME; yt-dlp as one program with Python), and the exact source archives: \`ffmpeg-9.1.tar.xz\`, \`lame_3.100.orig.tar.gz\`, \`yt-dlp-2026.11.23.tar.gz\`, and Python 3.14.7, OpenSSL 3.5.7, zstd 1.5.7, brotli 1.2.1, cffi 2.1.1 and PyCryptodome 3.24.2 (\`SHA256SUMS\`) | FFmpeg LGPL-2.1-or-later, LAME LGPL, yt-dlp Unlicense, Python PSF-2.0, OpenSSL Apache-2.0, zstd BSD-3-Clause, brotli MIT, cffi MIT-0, PyCryptodome public domain and BSD-2-Clause |
| \`licenses/\` | every license text | |

Staged from Kite source revision \`$COMMIT\` on $TODAY.

## Building kite-filter-tool

Requirements: macOS 13 or later, Swift 6 (Xcode 16 or later).

    swift build -c release
    .build/release/kite-filter-tool version

To use your build in Kite, replace \`Kite.app/Contents/Helpers/kite-filter-tool\` with it and
sign the app again (\`codesign --force --deep --sign - Kite.app\` for local use), or run Kite with
the environment variable \`KITE_FILTER_TOOL=/path/to/kite-filter-tool\`. Kite starts the tool when
it builds its blocker data: on the first launch, after a filter-list update, and when you change
your own rules.

The tool reads the Public Suffix List tries from \`--psl <dir>\` (Kite passes
\`Contents/Resources/Blocker/psl\`; the same files are in \`ThirdParty/swift-psl/data/\`). Try it:

    printf '{"bytes":14,"advanced":true,"genericCosmetics":false,"maxRules":null}\n||ads.example^' \\
      | .build/release/kite-filter-tool convert --psl ThirdParty/swift-psl/data

## The media tools

\`scripts/build-video-tools.sh\` downloads and verifies the archives in \`video-tools/\`, builds LAME as a
static library and FFmpeg's \`ffmpeg\` / \`ffprobe\` against it with the configuration shown in the script
(linked as one program that looks at the name it is started with; \`ffprobe\` is a symbolic link), and places
them, yt-dlp and the license texts in \`Contents/Resources/VideoTools\`. \`scripts/video-python/build.sh\`
builds the yt-dlp program: Python and the C libraries above, linked statically, with the compiled Python
modules of yt-dlp's official macOS build packed inside (\`pack.py\` changes nothing in them but column numbers for tracebacks; the modules
left out are listed there). curl_cffi's library comes from the official build; \`scripts/thin-archs.py\` keeps
only the app's architecture (arm64 or x86_64) with \`lipo\`.
Replacing \`ffmpeg\`, \`ffprobe\` or \`yt-dlp\` in that
folder with your own builds works the same way as for kite-filter-tool.
README

echo "Staged Kite $VERSION third-party sources in $OUT ($(du -sh "$OUT" | cut -f1))"
