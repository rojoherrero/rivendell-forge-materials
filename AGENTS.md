# AGENTS.md — `rivendell-forge-materials`

Service-level instructions for AI agents and contributors working in **The Forge of Rivendell — Materials Service** (Rust: `tokio` + `axum` + `tonic` + `sqlx` + `async-nats` + `prost` + pure-Rust OTel).

## Authoritative Context

Always consult sibling `../rivendell-forge-docs/` before changing contracts or behavior:
- `../rivendell-forge-docs/AGENTS.md`
- `../rivendell-forge-docs/adr/0005-service-internal-architecture.md`
- `../rivendell-forge-docs/adr/0007-rust-service-stack-and-testing.md`
- `../rivendell-forge-docs/adr/0008-internal-grpc-boundary.md`
- `../rivendell-forge-docs/adr/0011-config-and-secrets-vault.md`
- `../rivendell-forge-docs/adr/0012-opentelemetry-and-distributed-observability.md`
- `../rivendell-forge-docs/adr/0015-consolidate-backend-to-go-and-rust.md`
- `../rivendell-forge-docs/specs/004-materials-service.md`
- `../rivendell-forge-docs/proto/forge/materials/v1/{service,events}.proto`
- `../rivendell-forge-docs/openapi/materials-v1.yaml`

## Module Layout (`src/`)

Keep non-test, non-generated source files cohesive (one responsibility per file, hard ceiling **≤ 350 LOC**):

- **`src/domain/`:** Pure domain models (`model/{auth,material,reservation,query}.rs`), `ports.rs` (`MaterialsReader`, `MaterialsTx`, `UnitOfWork`, `TokenVerifier`, `ReadinessChecker`, `Clock`), `errors.rs`, `events.rs` (zero infrastructure imports).
- **`src/app/`:** `MaterialsService` use cases (`mod.rs`, `catalog.rs`, `stock.rs`, `reservation.rs`, `reservation_queries.rs`, `reservation_resolution.rs`, `seed.rs`) + `test_fakes/` and unit `tests/`.
- **`src/config/`:** Layered ADR 0011 config (`mod.rs`, `schema.rs`, `overlay.rs`, `env.rs`, `duration.rs`, `validate.rs`).
- **`src/observability/` & `src/logging.rs`:** OTLP/HTTP traces & logs (`tracer.rs`, `otlp_logs.rs`, `log_format.rs`, `propagation.rs`) + daily JSONL file sink (`logging.rs`).
- **`src/adapter/postgres/`:** `mod.rs` (`connect_and_migrate` via embedded `sqlx::migrate!("./migrations")`), `mapping.rs`, `materials_repo.rs`, `reservations_repo.rs`, `movements_repo.rs`, `outbox_repo.rs`, `unit_of_work.rs` (`PostgresMaterialsReader`, `PostgresUnitOfWork`, `PostgresMaterialsTx`).
- **`src/adapter/nats/`:** `codec.rs` (Prost encoders for all 6 events) & `publisher.rs` (`RawEventPublisher`, `NatsEventPublisher`, `ensure_materials_stream`).
- **`src/adapter/jwks/`:** `mod.rs` & `cache.rs` (Ed25519 JWKS verifier with TTL cache, single-flight refresh, rate-limited rotation refresh, and W3C trace injection).
- **`src/adapter/http/`:** Axum REST `:8083` (`router.rs`, `handlers.rs`, `dto.rs`, `auth.rs`, `error.rs`, `tracing_middleware.rs`).
- **`src/adapter/grpc/`:** Tonic gRPC `:9093` (`ports.rs`, `mappers.rs`, `service.rs`).
- **`src/adapter/background/`:** `outbox_relay.rs` (`OutboxRelay`) & `reservation_sweeper.rs` (`ReservationSweeper`).
- **`src/adapter/readiness.rs`:** `CompositeReadinessChecker` (`PostgresReadinessProbe` + `NatsReadinessProbe`).
- **`src/gen/`:** Buf-generated Prost/Tonic stubs (never edit by hand; regenerate via `make gen-proto`).
- **`src/main.rs`:** `--healthcheck` loopback self-probe + coordinated graceful shutdown of HTTP, gRPC, `OutboxRelay`, and `ReservationSweeper`.
- **`tests/integration.rs`:** `#[ignore]` live Postgres + NATS end-to-end suite.

## Conventions & Quality Gates

- **Hexagonal Architecture:** Keep `src/domain/` and `src/app/` free of `axum`, `tonic`, `sqlx`, `async-nats`, `prost`, `jsonwebtoken`, and `reqwest` imports.
- **Transactional Outbox:** All outbound `FORGE_MATERIALS` events are enqueued atomically inside `UnitOfWork` and relayed by `OutboxRelay` (`FOR UPDATE SKIP LOCKED`, short-circuit on failure, `PRODUCER` OTel spans).
- **Atomic Reservations:** Lock materials in ascending UUID order (`SELECT ... FOR UPDATE`) to prevent deadlocks, and enforce `reservation_key` idempotency (`SQLSTATE 23505` -> `DomainError::Conflict`).
- **Quality gates:**
  - `make fmt` — `cargo fmt --check`
  - `make lint` — `cargo clippy --all-targets -- -D warnings`
  - `make test` — fast unit tests with in-memory fakes
  - `make coverage` — `cargo-llvm-cov` (`>= 85%`, `coverage/index.html`, `coverage/lcov.info`)
  - `make mutants` / `make mutants-diff` — `cargo-mutants` (`>= 85%`, `0` timeouts)
  - `make test-integration` — live Postgres + NATS integration suite (`infra/compose.test.yml`)
  - `make build-image` — static `musl` → `gcr.io/distroless/static-debian12:nonroot` OCI image
