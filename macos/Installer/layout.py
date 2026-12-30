"""Write and check this image's Finder settings without controlling Finder."""
import argparse
import os
from pathlib import Path
from unicodedata import normalize

from ds_store import DSStore
from mac_alias import Alias


APP = "TinyASR Dictation.app"
BACKGROUND = f"{APP}/Contents/Resources/InstallerBackground.tiff"
WIDTH, HEIGHT = 680, 500
CENTER = WIDTH // 2
GUIDE_Y = 288
# Match the decomposed spelling of й on the HFS+ volume.
GUIDE = normalize("NFD", "Первый запуск.pdf")
ICONS = {
    APP: (162, 148),
    "Applications": (518, 148),
    GUIDE: (CENTER, GUIDE_Y),
}
WINDOW = {
    "WindowBounds": f"{{{{140, 90}}, {{{WIDTH}, {HEIGHT}}}}}",
    "PreviewPaneVisibility": False,
    "SidebarWidth": 180,
    "ShowStatusBar": False,
    "ShowTabView": False,
    "ShowToolbar": False,
    "ShowPathbar": False,
    "ShowSidebar": False,
    "ContainerShowSidebar": False,
}
VIEW = {
    "viewOptionsVersion": 1,
    "backgroundType": 2,
    "backgroundColorRed": 0.93,
    "backgroundColorGreen": 0.96,
    "backgroundColorBlue": 1.0,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 100.0,
    "arrangeBy": "none",
    "showIconPreview": False,
    "showItemInfo": False,
    "labelOnBottom": True,
    "textSize": 13.0,
    "iconSize": 96.0,
    "scrollPositionX": 0.0,
    "scrollPositionY": 0.0,
}


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def write_layout(root, volume_name):
    alias = Alias.for_file(str(root / BACKGROUND))
    # Keep the build machine's temporary mount path out of the distributed DMG.
    alias.volume.posix_path = "/Volumes/" + volume_name
    with DSStore.open(str(root / ".DS_Store"), "w+") as store:
        folder = store["."]
        folder["vSrn"] = ("long", 1)
        folder["bwsp"] = WINDOW
        folder["icvp"] = dict(VIEW, backgroundImageAlias=alias.to_bytes())
        folder["icvl"] = ("type", b"icnv")
        for filename, position in ICONS.items():
            store[filename]["Iloc"] = position


def verify_layout(root, volume_name):
    with DSStore.open(str(root / ".DS_Store"), "r") as store:
        folder = store["."]
        require(folder["icvl"][1] == b"icnv", "Not in icon view")
        require(folder["bwsp"] == WINDOW, "Unexpected window geometry")
        view = folder["icvp"]
        alias = Alias.from_bytes(view.pop("backgroundImageAlias"))
        require(view == VIEW, "Unexpected icon view options")
        require(alias.volume.name == volume_name, "Incorrect background volume")
        require(alias.volume.posix_path == "/Volumes/" + volume_name, "Incorrect mount point")
        require(alias.target.posix_path == "/" + BACKGROUND, "Incorrect background path")
        resource = root / BACKGROUND
        require(alias.target.cnid == resource.stat().st_ino, "Stale background alias")
        require(alias.target.folder_name == resource.parent.name, "Incorrect resource directory")
        require(alias.target.folder_cnid == resource.parent.stat().st_ino, "Stale resource directory")
        positions = {normalize("NFD", r.filename): r.value for r in store if r.code == b"Iloc"}
        require(positions == ICONS, "Unexpected layout or extra icon positions")
        require(positions[GUIDE][0] == WIDTH // 2, "Guide must be centered")
        # Allow for the title, status and path bars, the label and Finder's
        # extra row padding.
        available_height = HEIGHT - 80
        row_bottom = int(view["iconSize"] / 2) + 72
        for name, (x, y) in positions.items():
            require(92 <= x <= WIDTH - 92, f"Horizontal overflow: {name}")
            require(52 <= y <= available_height - row_bottom, f"Vertical overflow: {name}")
    print("OK • embedded background, three Finder icons and centered PDF")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["write", "verify"])
    parser.add_argument("mount", type=Path)
    parser.add_argument("volume_name")
    args = parser.parse_args()
    root = args.mount.resolve(strict=True)
    require(root.is_mount() and root != Path("/"), "Expected a mounted disk image")
    require(os.readlink(root / "Applications") == "/Applications", "Invalid Applications link")
    names = {normalize("NFD", p.name) for p in root.iterdir()}
    require(not names.intersection({".background", ".background.tiff", ".VolumeIcon.icns"}),
            "Unexpected artwork in the volume root")
    require({name for name in names if not name.startswith(".")} == set(ICONS), "Unexpected files")
    require((root / BACKGROUND).is_file(), "Missing background inside the app")
    if args.mode == "write":
        write_layout(root, args.volume_name)
    verify_layout(root, args.volume_name)
