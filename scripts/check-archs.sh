#!/bin/bash
# Fails when any Mach-O file in an app bundle carries an architecture it should not: the Apple Silicon
# build contains only arm64 code and the Intel build only x86_64 code, in every Mach-O under Contents/
# (main binary, Sparkle, helpers, the video tools, anything else).
#
# Usage: scripts/check-archs.sh [--list] <App.app> [arch…]
#   arch    the architecture every Mach-O must have, and no other (arm64 or x86_64). Default: the
#           architectures of Contents/MacOS/Kite (a deliberate universal build checks for both).
#   --list  also print every Mach-O with its architectures (relative path, tab, archs).
# Exit status: 0 when every Mach-O matches, 1 otherwise (each offender is listed on stderr).
set -euo pipefail
LIST=0
[ "${1:-}" = --list ] && { LIST=1; shift; }
APP="${1:?usage: scripts/check-archs.sh [--list] <App.app> [arch…]}"
APP="${APP%/}"
shift
[ -x "$APP/Contents/MacOS/Kite" ] || { echo "error: $APP has no Contents/MacOS/Kite" >&2; exit 1; }
# shellcheck disable=SC2207
[ $# -gt 0 ] && EXPECTED=("$@") || EXPECTED=($(lipo -archs "$APP/Contents/MacOS/Kite"))
python3 -I - "$APP" "$LIST" "${EXPECTED[@]}" <<'PY'
import os, struct, subprocess, sys
app, show = sys.argv[1], sys.argv[2] == "1"
expected = sorted(sys.argv[3:])
THIN = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce"}
FAT = {b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}
def macho(path):
    try:
        with open(path, "rb") as f:
            head = f.read(8)
    except OSError:
        return False
    if head[:4] in THIN:
        return True
    # CAFEBABE is also a Java class file; there the next word is a version (>= 45), not a count.
    return head[:4] in FAT and len(head) == 8 and 0 < struct.unpack(">I", head[4:])[0] < 20
bad, count = [], 0
for root, dirs, files in os.walk(os.path.join(app, "Contents")):
    dirs.sort()
    for name in sorted(files):
        path = os.path.join(root, name)
        if os.path.islink(path) or not os.path.isfile(path) or not macho(path):
            continue
        count += 1
        out = subprocess.run(["lipo", "-archs", path], capture_output=True, text=True)
        archs = sorted(out.stdout.split()) if out.returncode == 0 else ["unreadable"]
        rel = os.path.relpath(path, app)
        if show:
            print(f"{rel}\t{' '.join(archs)}")
        if archs != expected:
            bad.append(f"  {rel}: {' '.join(archs)}")
if count == 0:
    sys.exit(f"error: no Mach-O files found in {app}")
if bad:
    print(f"error: {len(bad)} of {count} Mach-O files in {app} are not exactly {' '.join(expected)}:", file=sys.stderr)
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
print(f"Architectures OK: all {count} Mach-O files in {os.path.basename(app)} are {' '.join(expected)} only", file=sys.stderr)
PY
