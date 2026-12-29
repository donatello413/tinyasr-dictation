"""Write and check this image's Finder settings without controlling Finder."""
import argparse
import os
from pathlib import Path

from ds_store import DSStore
from mac_alias import Alias


BACKGROUND = ".background/artwork.tiff"
ICONS = {
    "TinyASR Dictation.app": (162, 190),
    "Applications": (518, 190),
    "Инструкция.pdf": (518, 363),
}
WINDOW = {
    "WindowBounds": "{{140, 90}, {680, 464}}",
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
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 105.0,
    "arrangeBy": "none",
    "showIconPreview": False,
    "showItemInfo": False,
    "labelOnBottom": True,
    "textSize": 13.0,
    "iconSize": 92.0,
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
        # Keep support files outside the window even with "show hidden files".
        for offset, name in enumerate([".background", ".VolumeIcon.icns", ".DS_Store", ".fseventsd"]):
            store[name]["Iloc"] = (920 + 140 * offset, 620)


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
        require(alias.target.cnid == (root / BACKGROUND).stat().st_ino, "Stale background alias")
        for filename, position in ICONS.items():
            require(store[filename]["Iloc"] == position, f"Wrong position for {filename}")
    print("OK • Finder window, background alias and three icon positions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["write", "verify"])
    parser.add_argument("mount", type=Path)
    parser.add_argument("volume_name")
    args = parser.parse_args()
    root = args.mount.resolve(strict=True)
    require(root.is_mount() and root != Path("/"), "Expected a mounted disk image")
    require(os.readlink(root / "Applications") == "/Applications", "Invalid Applications link")
    require({p.name for p in root.iterdir() if not p.name.startswith(".")} == set(ICONS), "Unexpected files")
    if args.mode == "write":
        write_layout(root, args.volume_name)
    verify_layout(root, args.volume_name)
