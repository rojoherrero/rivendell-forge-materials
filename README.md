# The Forge of Rivendell — Materials Service (`rivendell-forge-materials`)

![Swift 6.3](https://img.shields.io/badge/Swift-6.3-F05138?logo=swift&logoColor=white) ![Coverage](https://img.shields.io/badge/coverage-84.8%25-brightgreen) ![Interface](https://img.shields.io/badge/interface-REST%20%C2%B7%20gRPC%20%C2%B7%20NATS%20%C2%B7%20OTel-6E56CF) ![License](https://img.shields.io/badge/license-MIT-blue)

Scarce raw-material inventory ledger and atomic reservation microservice for **The Forge of Rivendell**, built with **Swift 6**, **Hummingbird 2** (REST `:8083`), **`grpc-swift-2`** (internal gRPC `:9093`), **`postgres-nio`**, a zero-C-dependency **SwiftNIO NATS 2.x** JetStream producer (via Transactional Outbox), and **`swift-crypto`** (stateless Ed25519 JWKS verification).

## Architecture

```mermaid
flowchart LR
    Gateway["Caddy Gateway (:8080)"] -->|"/v1/materials/*"| HTTP["Hummingbird 2 REST (:8083)"]
    Caller["Internal Services (e.g. Commissions)"] -->|"gRPC (forge.materials.v1)"| GRPC["grpc-swift-2 (:9093)"]
    HTTP --> App["MaterialsService (Hexagonal App)"]
    GRPC --> App
    App --> UoW["Postgres UnitOfWork (materials schema)"]
    UoW --> PG[("Postgres: materials, reservations, stock_movements, outbox_events")]
    Relay["OutboxRelay (FOR UPDATE SKIP LOCKED)"] --> NATS["NATS JetStream (FORGE_MATERIALS)"]
    Sweeper["Reservation TTL Sweeper"] --> UoW
```

## Quickstart

Configuration defaults load from `config/default.yaml` (baked into `/etc/forge/default.yaml` in the container) with optional `CONFIG_FILE` overlay, env vars, and `DATABASE_PASSWORD_FILE` per [ADR 0011](https://github.com/rojoherrero/rivendell-forge-docs/blob/main/docs/adr/0011-config-and-secrets-vault.md).

```bash
DATABASE_PASSWORD=<materials_db_password> swift run materials  # Local run against Compose Postgres + NATS
make gen-proto        # Regenerate Swift Protobuf + grpc-swift-2 stubs via Buf
make test             # Fast unit tests with in-memory fakes
make coverage         # Containerized Swift 6 llvm-cov HTML (coverage/index.html) & LCOV report
make test-integration # Integration tests against Compose Postgres + NATS
make build-image      # Build multi-stage Swift 6 OCI container
```
