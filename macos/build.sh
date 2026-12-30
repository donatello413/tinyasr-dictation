#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
name="TinyASR Dictation"
app="build/$name.app"

# A self-signed identity can sign a local build without global trust. Do not
# fall back to ad hoc signing, which ties privacy grants to one binary.
identity=$(/usr/bin/security find-identity -p codesigning |
    awk -F'"' '$2 == "TinyASR Dictation Local" { split($1, parts, " "); print parts[2] }' |
    sort -u)
if [[ ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo 'Нужен один сертификат «TinyASR Dictation Local» с закрытым ключом. См. README.md.' >&2
    exit 1
fi
requirement="identifier \"local.tinyasr.dictation\" and certificate leaf = H\"$identity\""
if [[ -e "$app" ]]; then
    # Allow the initial migration. Later builds must keep the same identity.
    /usr/bin/codesign --verify --strict -R='identifier "local.tinyasr.dictation"' "$app"
    current=$(/usr/bin/codesign -dvv "$app" 2>&1)
    if [[ "$current" != *"Signature=adhoc"* ]]; then
        /usr/bin/codesign --verify --strict -R="$requirement" "$app"
    fi
fi

./Engine/build.sh
mkdir -p build/cache
tmp=$(mktemp -d "$PWD/build/.dictation.XXXXXXXX")
candidate="$tmp/$name.app"
trap 'if [[ ! -e "$tmp/previous.app" ]]; then rm -rf "$tmp"; fi' EXIT
mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources"
flags=(-swift-version 5 -target arm64-apple-macosx14.0 -module-cache-path "$PWD/build/cache")
xcrun swiftc "${flags[@]}" -O -import-objc-header Engine/DictationEngine.h \
    Sources/*.swift build/engine/libdictation_engine.a -Xlinker -dead_strip \
    -o "$candidate/Contents/MacOS/TinyASRDictation"
resources="$candidate/Contents/Resources"
mkdir -p "$resources/Models"
cp build/engine/Models/{en-ru-uk.tzf,silero_vad.onnx,tinylid.bin} "$resources/Models/"
cp Resources/{AppIcon.icns,ThirdParty.txt,Silero-VAD-LICENSE.txt} "$resources/"
# The Finder background is a signed resource, so it never appears beside the app.
xcrun swift Installer/Background.swift "$resources/InstallerBackground.tiff"
cp ../LICENSE "$resources/TinyASR-Dictation-LICENSE.txt"
cp ../tinyasr/LICENSE "$resources/TinyASR-LICENSE.txt"
plutil -lint Info.plist
cp Info.plist "$candidate/Contents/Info.plist"
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$candidate"
/usr/bin/codesign --verify --strict --verbose=2 -R="$requirement" "$candidate"

"$candidate/Contents/MacOS/TinyASRDictation" --check-engine

# A failed build or signature check must leave the installed app intact.
if [[ -e "$app" ]]; then mv "$app" "$tmp/previous.app"; fi
if ! mv "$candidate" "$app"; then
    if [[ -e "$tmp/previous.app" ]]; then mv "$tmp/previous.app" "$app"; fi
    exit 1
fi
if [[ -e "$tmp/previous.app" ]]; then rm -rf "$tmp/previous.app"; fi
echo "$PWD/$app"
