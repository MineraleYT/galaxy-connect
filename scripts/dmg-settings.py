# dmgbuild settings for the release DMG (used by scripts/make-dmg.sh).
# The window size and icon positions must match scripts/make-dmg-background.swift.
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
app_name = os.path.basename(app)
resources = defines["resources"]  # noqa: F821

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(resources, "AppIcon.icns")  # volume icon
background = os.path.join(resources, "DMGBackground.tiff")

# Taller than the 660 x 400 background by the title bar, so the picture fills the window.
window_rect = ((200, 120), (660, 432))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
include_icon_view_settings = True
include_list_view_settings = False

icon_size = 112
text_size = 13
arrange_by = None
# No hide_extensions: it writes com.apple.FinderInfo on the app, and
# `codesign --verify --strict` (used by the in-app updater) rejects that.
icon_locations = {
    app_name: (170, 170),
    "Applications": (490, 170),
}
