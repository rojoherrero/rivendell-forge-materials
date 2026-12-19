# syntax=docker/dockerfile:1

FROM docker.io/library/swift:6.3-noble AS builder

WORKDIR /src

# Cache SwiftPM dependency resolution & build separately from source changes.
COPY Package.swift Package.resolved ./
RUN swift package resolve

COPY Sources ./Sources
COPY Tests ./Tests
RUN swift build -c release --product materials && \
    cp "$(swift build -c release --show-bin-path)/materials" /out-materials

FROM docker.io/library/swift:6.3-noble-slim

RUN useradd --uid 65532 --create-home --shell /usr/sbin/nologin nonroot
WORKDIR /app

COPY --from=builder /out-materials /app/materials
COPY config/default.yaml /etc/forge/default.yaml
RUN chown nonroot:nonroot /app/materials /etc/forge/default.yaml && \
    chmod 0644 /etc/forge/default.yaml

EXPOSE 8083 9093
USER 65532:65532

ENTRYPOINT ["/app/materials"]
