#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/cache
mode="${1:-}"
flags=(-D DICTATION_TESTS -swift-version 5 -target arm64-apple-macosx14.0 -module-cache-path "$PWD/build/cache")
case "$mode" in
    --local)
        ./Engine/build.sh
        flags+=(-import-objc-header Engine/DictationEngine.h -Xlinker -dead_strip)
        extra=(build/engine/libdictation_engine.a)
        ;;
    ""|--api)
        flags+=(-D SERVER_TESTS)
        extra=(Tests/ServerAPI.swift)
        ;;
    *) echo 'Usage: ./test.sh [--local|--api]' >&2; exit 2 ;;
esac
xcrun swiftc "${flags[@]}" \
    Sources/{Audio,Recording,LocalEngine,Transcription,Gestures,Hotkeys,Insertion}.swift \
    Tests/{Checks,Continuous,Live}.swift "${extra[@]}" -o build/Checks
if [[ -n "$mode" ]]; then
    samples=$(mktemp -d)
    trap 'rm -f "$samples/ru.aiff" "$samples/en.aiff" "$samples/short.aiff" "$samples/two.aiff" "$samples/three.aiff"; rmdir "$samples"' EXIT
    say -v Milena -r 150 -o "$samples/ru.aiff" 'Добрый вечер. Проверяем распознавание русской речи на компьютере.'
    say -v Samantha -r 150 -o "$samples/en.aiff" 'Hello. This is a test of local speech recognition on the computer.'
    say -v Milena -r 170 -o "$samples/short.aiff" 'Привет.'
    say -v Milena -r 160 -o "$samples/two.aiff" 'Два.'
    say -v Milena -r 160 -o "$samples/three.aiff" 'Три.'
    build/Checks "$samples/ru.aiff" "$samples/en.aiff" "$samples/short.aiff" "$samples/two.aiff" "$samples/three.aiff"
else
    build/Checks
fi
