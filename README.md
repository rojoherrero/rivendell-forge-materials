# The Forge of Rivendell — Materials Service (`rivendell-forge-materials`)

![Rust](https://img.shields.io/badge/Rust-Axum%20%2B%20Tonic%20%2B%20SQLx-CE422B?logo=rust&logoColor=white) ![Coverage](https://img.shields.io/badge/coverage-92.2%25-brightgreen) ![Mutation](https://img.shields.io/badge/mutation-91.7%25-brightgreen) ![Interface](https://img.shields.io/badge/interface-REST%20%C2%B7%20gRPC%20%C2%B7%20NATS%20%C2%B7%20OTel-6E56CF) ![License](https://img.shields.io/badge/license-MIT-blue)

Scarce raw-material inventory ledger and atomic reservation microservice for **The Forge of Rivendell**, built with **Rust** (`axum` REST `:8083`, `tonic` internal gRPC `:9093`, `sqlx` runtime Postgres + embedded migrations, `async-nats` JetStream via Transactional Outbox, `prost` Protobuf, pure-Rust OpenTelemetry OTLP/HTTP, and stateless Ed25519 JWKS verification).

## Architecture

```mermaid
flowchart LR
    Gateway["Edge Gateway (:8080)"] -->|"/v1/materials/*"| HTTP["Axum REST (:8083)"]
    Caller["Internal Services (e.g. Commissions)"] -->|"gRPC (forge.materials.v1)"| GRPC["Tonic gRPC (:9093)"]
    Identity["rivendell-forge-identity (:8081)"] -. "GET /.well-known/jwks.json (cached)" .-> JWKS["Ed25519 JWKS Verifier"]
    HTTP --> JWKS
    GRPC --> JWKS
    HTTP --> App["MaterialsService (Hexagonal App)"]
    GRPC --> App
    App --> UoW["Postgres Reader & UnitOfWork (materials schema)"]
    UoW --> PG[("PostgreSQL: materials, reservations, stock_movements, outbox_events")]
    Relay["OutboxRelay (FOR UPDATE SKIP LOCKED)"] --> NATS["NATS JetStream (FORGE_MATERIALS)"]
    Sweeper["Reservation TTL Sweeper"] --> App
```

## Quickstart

Configuration defaults load from `config/default.yaml` (baked into `/etc/forge/default.yaml` in the distroless container) with optional `CONFIG_FILE` overlay, env vars, and `DATABASE_PASSWORD_FILE` per [ADR 0011](https://github.com/rojoherrero/rivendell-forge-docs/blob/main/adr/0011-config-and-secrets-vault.md).

### Run Natively Against Shared Dependencies

Start shared dependencies (`--deps-only`) and run `materials` natively on `:8083` (REST) and `:9093` (gRPC):

```bash
../rivendell-forge-docs/infra/up.sh --deps-only
make run-local
```

`make run-local` uses local defaults from `config/default.yaml` and passes `DATABASE_PASSWORD` via `LOCAL_DATABASE_PASSWORD` (default `materials_dev_pass`, overridable per ADR 0011).

## Quality Gates & Commands

```bash
make gen-proto         # Regenerate Rust Prost/Tonic stubs via Buf container
make fmt               # cargo fmt --check
make lint              # cargo clippy --all-targets -- -D warnings
make test              # Fast unit tests with in-memory fakes
make coverage          # Unit coverage report (cargo-llvm-cov -> coverage/index.html & lcov.info)
make mutants           # Mutation testing via cargo-mutants (>= 85% gate + README badge)
make mutants-diff      # Fast diff-scoped mutation testing against DIFF_BASE (default: HEAD)
make test-integration  # Live Postgres + NATS integration suite via infra/compose.test.yml
make build-image       # Build slim static musl + distroless OCI container
make run-local         # Run natively on :8083 / :9093 against --deps-only infra
```
