#!/bin/bash
# Package the already signed local build without replacing any previous release.
set -euo pipefail
cd "$(dirname "$0")/.."
name="TinyASR Dictation.app"
source_app="$PWD/macos/build/$name"
version=$(plutil -extract CFBundleShortVersionString raw macos/Info.plist)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
target="$PWD/dist/v$version"
if [[ -e "$target" ]]; then
    echo "Каталог уже существует: $target" >&2
    exit 1
fi
codesign --verify --strict --deep -R='identifier "local.tinyasr.dictation"' "$source_app"
cmp macos/Info.plist "$source_app/Contents/Info.plist"
mkdir -p dist
tmp=$(mktemp -d "$PWD/dist/.dictation.XXXXXXXX")
mounted=""
cleanup() {
    if [[ -n "$mounted" ]]; then
        hdiutil detach "$mounted" || return 1
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
archive="TinyASR-Dictation-v$version-arm64.zip"
ditto -c -k --sequesterRsrc --keepParent "$source_app" "$tmp/$archive"
ditto -x -k "$tmp/$archive" "$tmp"
app="$tmp/$name"
codesign --verify --strict --deep "$app"
lipo "$app/Contents/MacOS/TinyASRDictation" -verify_arch arm64
"$app/Contents/MacOS/TinyASRDictation" --check-engine

# Both formats contain the same locally signed app verified above.
image="TinyASR-Dictation-v$version-arm64.dmg"
volume="$tmp/volume"
# Allow additional space for the filesystem, volume icon and future model sizes.
size_kib=$(du -sk "$app" | cut -f1)
hdiutil create -volname "TinyASR Dictation $version" -fs HFS+ \
    -size "$((size_kib * 2 + 32768))k" "$tmp/writable.dmg"
mkdir "$volume"
hdiutil attach -nobrowse -noautoopen -mountpoint "$volume" "$tmp/writable.dmg"
mounted="$volume"
ditto "$app" "$volume/$name"
ln -s /Applications "$volume/Applications"
cp macos/Resources/Install.ru.txt "$volume/Установка.txt"
cp "$app/Contents/Resources/AppIcon.icns" "$volume/.VolumeIcon.icns"
SetFile -a C "$volume"
hdiutil detach "$volume"
mounted=""
rmdir "$volume"
hdiutil convert "$tmp/writable.dmg" -format UDZO -o "$tmp/$image"
hdiutil verify "$tmp/$image"
rm "$tmp/writable.dmg"
(cd "$tmp" && shasum -a 256 "$archive" "$image" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
mv "$tmp" "$target"
trap - EXIT
echo "$target/$archive"
echo "$target/$image"
