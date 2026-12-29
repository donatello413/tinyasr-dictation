FROM rust:1.100.1-slim-bookworm@sha256:47145dcd375f5f2a29b245a79009b5a341c6001cf42e9bff5f5e5ab9f4abf16a AS build
WORKDIR /build
COPY Cargo.toml Cargo.lock ./
COPY tinyasr/Cargo.toml tinyasr/LICENSE tinyasr/README.md ./tinyasr/
COPY tinyasr/src/ ./tinyasr/src/
COPY src/ ./src/
RUN cargo fetch --locked --target "$(rustc -vV | sed -n 's/^host: //p')"
RUN cargo test --frozen --release && cargo build --frozen --release

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN test -x /usr/bin/gzip
WORKDIR /app
COPY --from=build /build/target/release/tinyasr-api /app/tinyasr-api
COPY LICENSE /app/TinyASR-Dictation-LICENSE.txt
COPY tinyasr/LICENSE tinylid.bin.gz /app/
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/app/tinyasr-api"]
