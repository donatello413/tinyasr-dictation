FROM rust:1.100.1-slim-bookworm@sha256:47145dcd375f5f2a29b245a79009b5a341c6001cf42e9bff5f5e5ab9f4abf16a AS builder
RUN rustup target add aarch64-apple-darwin
WORKDIR /project
COPY tinyasr/Cargo.toml tinyasr/README.md tinyasr/LICENSE ./tinyasr/
COPY tinyasr/src/ ./tinyasr/src/
COPY src/audio.rs src/segment.rs ./src/
COPY macos/Engine/Cargo.toml macos/Engine/Cargo.lock macos/Engine/lib.rs ./macos/Engine/
ENV MACOSX_DEPLOYMENT_TARGET=14.0
RUN cargo build --frozen --release --manifest-path macos/Engine/Cargo.toml --target aarch64-apple-darwin

FROM scratch
COPY --from=builder /project/macos/Engine/target/aarch64-apple-darwin/release/libdictation_engine.a /
