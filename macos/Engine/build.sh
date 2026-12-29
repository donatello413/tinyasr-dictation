#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/macos/build/engine"
mkdir -p "$out"
if command -v cargo >/dev/null && command -v rustc >/dev/null; then
    MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --manifest-path macos/Engine/Cargo.toml \
        --target-dir "$out/target" --target aarch64-apple-darwin --release --frozen
    cp "$out/target/aarch64-apple-darwin/release/libdictation_engine.a" "$out/"
else
    # Only the compiler runs in Docker. The archive contains Mach-O objects for macOS.
    docker build --platform linux/arm64 --output "type=local,dest=$out" \
        -f macos/Engine/Dockerfile .
fi
test -s "$out/libdictation_engine.a"
shasum -a 256 -c models.sha256
mkdir -p "$out/Models"
gzip -dc tinyasr/models/en-ru-uk.tzf.gz > "$out/Models/en-ru-uk.tzf"
gzip -dc tinyasr/models/silero_vad.onnx.gz > "$out/Models/silero_vad.onnx"
gzip -dc tinylid.bin.gz > "$out/Models/tinylid.bin"
