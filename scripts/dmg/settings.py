# dmgbuild settings for Kite.dmg (used by scripts/make-dmg.sh; values come in via -D).
# Writes the Finder layout (.DS_Store, background alias, volume icon) directly; no Finder scripting.
import os.path

app = defines["app"]  # noqa: F821 (provided by dmgbuild)
app_name = os.path.basename(app)

files = [app]
symlinks = {"Applications": "/Applications"}
# No hide_extensions: it sets com.apple.FinderInfo on Kite.app, which strict code-signature checks
# reject ("resource fork, Finder information, or similar detritus"). Finder hides ".app" anyway.

icon = defines["volume_icon"]  # noqa: F821
background = defines["background"]  # noqa: F821  (multi-resolution TIFF: 600×440 @1x + @2x)

format = defines.get("format", "ULMO")  # noqa: F821  (LZMA; macOS 10.15+)
filesystem = "HFS+"

# Window: 600×400 content, no toolbar / sidebar / path bar / status bar / tabs. The bounds include
# the title bar (32 pt on macOS 26+), hence 432; the art is 440 tall so shorter title bars never
# reveal an empty strip.
window_rect = ((200, 160), (600, 432))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
show_item_info = False
include_list_view_settings = False

arrange_by = None
icon_size = 128
text_size = 13
label_pos = "bottom"
# Icon centres, matching the arrow in the background art (scripts/logo/icon.swift, dmgBackground).
icon_locations = {
    app_name: (150, 196),
    "Applications": (450, 196),
    # support files: invisible, and parked far outside the window in case Finder shows hidden files
    ".background.tiff": (150, 900),
    ".VolumeIcon.icns": (450, 900),
    ".DS_Store": (300, 900),
}
hide = [".background.tiff", ".VolumeIcon.icns"]
