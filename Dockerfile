ARG RUST_VERSION=1.92.0

FROM docker.io/library/rust:${RUST_VERSION}-bookworm AS builder
WORKDIR /src

COPY Cargo.toml Cargo.lock ./
COPY src ./src
RUN cargo build --locked --release

FROM gcr.io/distroless/cc-debian12:nonroot AS runtime
COPY --from=builder /src/target/release/volga-bench /usr/local/bin/volga-bench

EXPOSE 7878
ENTRYPOINT ["/usr/local/bin/volga-bench"]
