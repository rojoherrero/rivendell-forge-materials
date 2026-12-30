# Changelog — `rivendell-forge-materials`

Reverse-chronological record of completed slices, refactors, verification results, and metrics for the Materials Service (Rust; Swift 6 retired in Slice 12 per ADR 0015).

---

## 2026-12-30 — Slice 12: Rust Rewrite, Swift Retirement, Distroless `musl` OCI Image & QA Gates (#24–#28)

### Summary of Changes
- **Rust Hexagonal Core & Layered Config (`src/domain/`, `src/app/`, `src/config/`, `src/observability/`, `src/logging.rs`, `src/gen/`):**
  - Rewrote `rivendell-forge-materials` in Rust (`tokio` + `axum` + `tonic` + `sqlx` + `async-nats` + `prost` + pure-Rust OTel 0.33, per ADR 0007 & ADR 0015) preserving 100% REST (`:8083`), internal gRPC (`:9093`), Postgres (`materials` schema), NATS JetStream (`FORGE_MATERIALS`), config (`config/default.yaml` + `DATABASE_PASSWORD_FILE`), and OTLP/HTTP observability parity.
- **Persistence, Messaging & Background Workers (`migrations/`, `src/adapter/{postgres,nats,background,readiness}`):**
  - Added idempotent embedded `sqlx::migrate!("./migrations")` SQL migrations (`0001_init_materials.sql`, `0002_outbox_trace_context.sql`) compatible with fresh and Swift-migrated databases.
  - Implemented pool-backed `PostgresMaterialsReader`, transactional `PostgresUnitOfWork` (ascending-ID `SELECT ... FOR UPDATE`, `23505` -> `DomainError::Conflict`, post-commit `Notify` wakeup), Prost event codec + `NatsEventPublisher`, `CompositeReadinessChecker`, `OutboxRelay` (`FOR UPDATE SKIP LOCKED`, short-circuit on failure/timeout, mid-batch shutdown commit, `PRODUCER` OTel spans), and `ReservationSweeper` (draining chunks over `OverdueReservationExpirer`).
- **HTTP, gRPC, JWKS & Entrypoint (`src/adapter/{jwks,http,grpc}`, `src/main.rs`):**
  - Implemented hardened Ed25519 `JwksTokenVerifier` (TTL cache, single-flight refresh, rate-limited rotation refresh on signature mismatch, outbound W3C trace injection).
  - Implemented Axum REST `:8083` (`openapi/materials-v1.yaml` parity, uniform `ApiJson` `400` errors, `MatchedPath` low-cardinality OTel spans excluding `/healthz`/`/readyz`), Tonic gRPC `:9093` (all 5 `MaterialsService` RPCs, Bearer JWT/RBAC, `SERVER` OTel spans), and `src/main.rs` (`--healthcheck` loopback self-probe + coordinated graceful shutdown).
- **Swift Retirement, Distroless OCI Image & QA Tooling (`Containerfile`, `Makefile`, `.cargo/mutants.toml`, `tests/integration.rs`, `README.md`, `AGENTS.md`):**
  - Removed all legacy Swift files (`Package.swift`, `Package.resolved`, `Sources/`, `Tests/`), consolidated `buf.gen.yaml` to Rust Prost/Tonic plugins, and added `[[bin]] name = "materials"` in `Cargo.toml`.
  - Replaced `Containerfile` with multi-stage static `musl` Rust → `gcr.io/distroless/static-debian12:nonroot` (`/app/materials` + `/etc/forge/default.yaml`).
  - Added full Rust `Makefile` (`gen-proto`, `fmt`, `lint`, `test`, `coverage`, parallel `mutants` & `mutants-diff`, `test-integration`, `build-image`, and `run-local` per Slice 21 / ADR 0017), `.cargo/mutants.toml`, and `#[ignore]` live Postgres + NATS integration suite (`tests/integration.rs`).

### Metrics & Verification
- **Format & lint (`make fmt`, `make lint`):** Clean (`cargo clippy --all-targets -- -D warnings`, 0 warnings).
- **Unit tests (`make test`):** **87 passed** (86 lib + 1 bin `--healthcheck`, `0.11s`).
- **Line coverage (`make coverage`):** **92.2%** lines (87.3% regions; `adapter/postgres/{materials,reservations,movements}_repo.rs` covered by integration suite).
- **Mutation testing (`make mutants`):** **91.7%** (`caught=253`, `missed=23`, `timeout=0`, `unviable=56`); `make mutants-diff` passed.
- **Integration (`make test-integration`):** Passed (`materials_end_to_end_postgres_http_grpc_sweeper_and_nats` in `0.33s` against ephemeral `infra/compose.test.yml` Postgres `:5433` + NATS `:4223`).
- **OCI image (`make build-image`):** `localhost/rivendell-forge-materials:local` built cleanly at **10.8 MB** (`distroless/static-debian12:nonroot`).

---

## 2026-12-20 — Slice 6.4: OpenTelemetry Distributed Tracing & OTLP Structured Logs

### Summary of Changes
- **Dependencies & Configuration (`Package.swift`, `config/default.yaml`, `Sources/MaterialsCore/Config/`):**
  - Added `swift-distributed-tracing` (`1.8.0`) and `swift-otel` (`1.6.1`, OTLP/HTTP + Protobuf, zero `grpc-swift` v1 conflict with `grpc-swift-2` `2.4.4`).
  - Added `observability:` block (`service_name: rivendell-forge-materials`, `otlp_endpoint: ""`, `sampler: parentbased_always_on`, `sampler_arg: 1.0`) across `config/default.yaml`, `ConfigSchema.swift`, `ConfigYAML.swift` (strict key allowlist), `ConfigEnv.swift` (`OTEL_SERVICE_NAME`, `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_TRACES_SAMPLER`, `OTEL_TRACES_SAMPLER_ARG`), `ConfigValidator.swift`, and `Config*Tests.swift`.
- **Observability & Log Correlation (`Sources/MaterialsCore/Observability/`, `Logging/`):**
  - Added `TracePropagation.swift` (W3C `traceparent`/`tracestate` carriers for Hummingbird `HTTPFields`, `grpc-swift-2` `Metadata`, `AsyncHTTPClient`, Outbox rows, and NATS `HPUB` headers + validated active `(traceID, spanID)` extractor).
  - Added `OTelBootstrap.swift` (silent no-op when `otlp_endpoint == ""`; constructs both `OTel.makeTracingBackend` and `OTel.makeLoggingBackend` *before* `InstrumentationSystem.bootstrap` so exporter `AsyncHTTPClient` instances snapshot `NoOpTracer` instead of self-tracing `/v1/traces` and `/v1/logs`, uses standalone `JSONDailyLogHandler` for `diagnosticLogger`, and registers both services in `ServiceGroup` for graceful flush).
  - Updated `DailyJSONLogHandler.swift` to emit top-level `trace_id`/`span_id` on active spans and multiplex OTLP log export via `MultiplexLogHandler` when enabled.
- **Adapter Instrumentation & Wiring (Zero OTel/Tracing Imports in `Domain/` or `App/`):**
  - `Adapter/HTTP/{HTTPTracingMiddleware.swift,HTTPMiddleware.swift,MaterialsRoutes.swift}`: Hummingbird 2 middleware extracting W3C headers, excluding `/healthz` & `/readyz`, recording HTTP attributes + `forge.request_id` + `5xx`/error status.
  - `Adapter/GRPC/{GRPCTracingInterceptor.swift,MaterialsGRPCService.swift}`: `grpc-swift-2` `:9093` `ServerInterceptor` extracting W3C metadata and starting `SERVER` spans (`forge.materials.v1.MaterialsService/<Method>`, ready for Slice 7 `commissions`).
  - `Adapter/JWKS/JwksTokenVerifier.swift`: Outbound JWKS `.client` span + W3C header injection.
  - `Adapter/Postgres/{Migrations.swift,PostgresUnitOfWork.swift,PostgresOutboxStore.swift,OutboxRelay.swift}` & `Adapter/NATS/NatsJetStreamPublisher.swift`: Migration `0002_outbox_trace_context`, enqueue trace capture, relay `PRODUCER` spans (`<subject> publish`), and pure SwiftNIO NATS `HPUB` lowercase `traceparent`/`tracestate` header injection alongside `Nats-Msg-Id`.
  - `Sources/MaterialsApp/main.swift`: Wired `OTelBootstrap.bootstrapIfEnabled`, `ForgeLogging.bootstrap`, and `ServiceGroup` lifecycle registration.
  - Added `Tests/MaterialsTests/{Support/TestTracer.swift,ObservabilityTests.swift}` and updated `OutboxRelayTests.swift` / `TestFakes.swift`.

### Metrics & Verification
- **Build & unit tests:** `make build` clean (0 warnings); `make test` **51/51** tests in 13 suites green.
- **Line coverage (`make coverage`):** **84.81%** whole-repo lines (up from 83.58%; 87.34% regions, 89.26% functions).
- **Max modified/new non-test file:** **268 LOC** (≤ 350 LOC; zero OTel/Tracing imports in `Domain/` or `App/`).
- **Integration (Vault-free & LGTM-free):** `make test-integration` passed (`materialsIntegrationPostgresNatsHTTPAndGRPC` in `0.431s`, migrations `0001` & `0002` applied) against ephemeral `infra/compose.test.yml`.
- **Full-stack E2E (`infra/up.sh --observability` & default no-op):** Verified unified 4-span Tempo trace (`rivendell-forge-gateway` → `rivendell-forge-materials` `POST /v1/materials` + `forge.materials.v1.created publish` + `forge.materials.v1.low_stock_detected publish`) with zero self-tracing spans, correlated Loki OTLP logs, matching `trace_id`/`span_id` in `infra/logs/materials-2026-12-20.log`, `lgtm_data` persistence across restarts, and zero OTLP errors in default no-op mode.

---

## 2026-12-19 — Slice 5.4: Externalized YAML Configuration & `*_FILE` Secrets

### Summary of Changes
- **Baseline YAML & Container (`config/default.yaml`, `Containerfile`, `Package.swift`):**
  - Added `Yams` (`from: "5.3.0"`, resolved at `5.4.0`) to `Package.swift` / `Package.resolved`.
  - Created checked-in non-secret `config/default.yaml` (`server`, `database`, `nats`, `outbox`, `auth`, `materials`, `logging`), baked into `/etc/forge/default.yaml` (`0644`, `nonroot:nonroot`) in `Containerfile`.
- **Modular `Sources/MaterialsCore/Config/` Package (SRP + DIP, all production files ≤ 249 LOC):**
  - `ConfigDuration.swift` (74 LOC): Zero-dep Go-style duration parser (`ms`/`s`/`m`/`h`) and `Duration` converter.
  - `ConfigSchema.swift` (144 LOC): `Sendable` typed config structs, `LoggingConfig.logLevel()`, and `[REDACTED]` `CustomStringConvertible`/`CustomDebugStringConvertible`.
  - `ConfigYAML.swift` (249 LOC): Strict `Yams.compose_all(yaml:)` single-document decoding with explicit per-section key allowlists (rejects unknown keys, typos, and accidental plaintext secrets like `database.password`) + sparse `PartialConfig` overlay merging.
  - `ConfigEnv.swift` (115 LOC): Layer-3 strict operational/secret env overrides (standardized duration env vars `JWKS_CACHE_TTL`, `JWKS_MIN_REFRESH_INTERVAL`, `JWKS_HTTP_TIMEOUT`, `JWT_LEEWAY`, `RESERVATION_SWEEP_INTERVAL`, `RESERVATION_DEFAULT_TTL`) and trimmed layer-4 `DATABASE_PASSWORD_FILE` reader.
  - `ConfigValidator.swift` (178 LOC): Bounds/allowlist/URL validation and RFC 3986 percent-encoded `postgres://` DSN assembly (`DATABASE_URL` wins over `database.*` + `DATABASE_PASSWORD[_FILE]`).
  - `ConfigLoader.swift` (103 LOC): Strict disk-only `/etc/forge/default.yaml` → `config/default.yaml` lookup and secret-free `Config.loadHealthcheckPort()`.
  - Split Swift Testing suites (`ConfigLoaderTests`, `ConfigEnvTests`, `ConfigValidationTests`, `ConfigSchemaTests`).
- **Adapter, App & Entrypoint Wiring:**
  - `Adapter/Postgres/Migrations.swift`: Wired `database.max_connections` (`options.maximumConnections`) and `sslmode` TLS mapping (`.disable` / `.prefer` / `.require`) in `PostgresConfigParser.parse`.
  - `Adapter/Postgres/OutboxRelay.swift`: Added `publishTimeout` task-group enforcement and exposed `publishTimeout`, `baseBackoffSeconds`, and `maxBackoffSeconds` on the `PostgresClient` convenience `init` (+ timeout unit test).
  - `Adapter/JWKS/JwksTokenVerifier.swift`: Wired `httpTimeout` and `jwtLeeway` (`30s` default) (+ leeway unit test).
  - `App/MaterialsService.swift` & `MaterialsReservationService.swift`: Added `defaultReservationTTLSeconds` (`0s` default = no automatic expiry unless configured; + unit test).
  - `Sources/MaterialsApp/main.swift`: Wired secret-free `--healthcheck`, `Config.load()`, `ForgeLogging.bootstrap` log level, redacted startup log, Postgres pool/TLS, JWKS, Outbox relay, Reservation sweeper, and `MaterialsService`.
  - Updated `MaterialsIntegrationTests.swift` (`Config.load()`) and `README.md`.

### Metrics & Verification
- **Unit tests (`make test`):** **43 tests in 12 suites** passing in **0.107s** under Swift 6 strict concurrency.
- **Line coverage (`make coverage`):** **83.58%** whole-repo lines (up from 81.23%; regions 86.83%, functions 88.67%; `Config/{ConfigEnv,ConfigSchema}` 100%, `Config/{ConfigLoader,ConfigDuration,ConfigValidator}` 96.6–97.2%, `ConfigYAML` 94.4%).
- **Integration tests (Vault-free):** `make test-integration` passed (`materialsIntegrationPostgresNatsHTTPAndGRPC` in `0.373s`) against ephemeral `infra/compose.test.yml`.
- **Container & Slice 5.5 Full-Stack Verification:** Built `localhost/rivendell-forge-materials:local`; verified full `infra/up.sh --reset` stack (`openbao` → `openbao-init` → `postgres` + `nats` → `identity` + `smiths` + `materials` + `web` + `gateway`), `--healthcheck`, redacted logs, 6 seeded default materials via `:8080/v1/materials`, `0400` `secrets_materials`-only mount isolation, and pre-restart Ed25519 access token staying valid across all 3 services after `infra/up.sh --no-build` restart.

---

## 2026-12-18 — Slice 4.5: Ephemeral Integration Test Stack

- Wired `make test-integration` in `Makefile` to run `RUN_INTEGRATION_TESTS=1 swift test --filter Integration` via `../rivendell-forge-docs/infra/run-with-test-infra.sh` against the RAM-backed `tmpfs` test stack (`127.0.0.1:5433` Postgres + `127.0.0.1:4223` NATS JetStream).
- Verified `materialsIntegrationPostgresNatsHTTPAndGRPC()` passes cleanly in `0.36s` with automatic teardown.

---

## 2026-12-15 — Slice 4.2: Structural Refactoring & Unit Test Coverage

### Summary of Changes
- **Coverage Tooling (`make coverage`):** Added containerized `docker.io/library/swift:6.3-noble` `swift test --enable-code-coverage` + `llvm-cov` target with isolated `--scratch-path .build-coverage`, excluding `.build*`, `Tests/`, and `Gen/`, writing `coverage/index.html` and `coverage/lcov.info`. Ignored `coverage/` and `.build-coverage/` in `.gitignore` and `.containerignore` (plus `dev/` in `.containerignore`).
- **SOLID / SRP Structural Splits (zero wire-contract or DB-schema changes):**
  - `App/MaterialsService.swift` (**836 LOC**) → 6 cohesive `MaterialsService` files: `MaterialsService.swift` (129), `MaterialsCatalogService.swift` (176), `MaterialsStockService.swift` (121), `MaterialsReservationService.swift` (211), `MaterialsReservationResolutionService.swift` (192), `MaterialsSeedService.swift` (53).
  - `Adapter/Postgres/PostgresUnitOfWork.swift` (**551 LOC**) → `PostgresUnitOfWork.swift` (89), `PostgresMaterialsRepo.swift` (167), `PostgresReservationsRepo.swift` (233), `PostgresMovementsRepo.swift` (77).
  - `Adapter/Postgres/OutboxRelay.swift` (**256 LOC**) → `PostgresOutboxStore.swift` (126) + `OutboxRelay.swift` (147).
  - `Adapter/HTTP/MaterialsHTTPApp.swift` (**487 LOC**) → `HTTPModels.swift` (146), `HTTPMiddleware.swift` (145), `MaterialsRoutes.swift` (212).
  - `Adapter/GRPC/MaterialsGRPCService.swift` (**267 LOC**) → `GRPCMappers.swift` (79), `MaterialsGRPCService.swift` (193).
  - `Adapter/NATS/NatsJetStreamPublisher.swift` (**255 LOC**) → `NatsWireProtocol.swift` (100), `NatsJetStreamPublisher.swift` (198) (removed unused private fields).
  - `Adapter/JWKS/JwksTokenVerifier.swift` (252 LOC) — added backwards-compatible default `clock: any Clock = SystemClock()` and optional `JWKSFetcher` closure for deterministic tests.
- **Unit Test Expansion:** Replaced monolithic `MaterialsUnitTests.swift` (486 LOC, 6 tests) with `Support/` (`TestFakes.swift`, `TestJWT.swift`, `FakeNatsServer.swift`) + 8 focused Swift Testing suites (`MaterialsServiceTests`, `MaterialsHTTPTests`, `MaterialsGRPCTests`, `EventCodecTests`, `NatsJetStreamPublisherTests`, `JwksTokenVerifierTests`, `OutboxRelayTests`, `InfrastructureTests`).
- **Docs Updated:** Refreshed `AGENTS.md` and `README.md`.

### Metrics & Verification
- **Max non-test, non-generated source file:** **836 LOC → 273 LOC** (`Domain/Models.swift`; max in `App/` is **211 LOC**); all 30 source files strictly ≤ 350 LOC.
- **Unit tests:** **6 tests (1 file) → 30 tests (8 suites)** passing in **0.108s** under Swift 6 strict concurrency.
- **Whole-repo (`MaterialsCore`) unit coverage delta:**
  - Lines: **29.16% → 81.23%** (+52.07 pp)
  - Regions: **23.27% → 83.94%** (+60.67 pp)
  - Functions: **25.15% → 87.22%** (+62.07 pp)
- **`Domain/` + `App/` + non-DB adapters line coverage:** **99.33%** (`Domain/*` 100%, `App/*` 99.61–100%, `HTTP/*` 98.47–100%, `GRPC/*` 100%, `NATS/*` 96.47–100%, `JWKS` 98.98%, `OutboxRelay` 98.59%, `ReservationSweeper` 100%, `Config` 100%, `DailyJSONLogHandler` 96.21%).
- **Verification:** `make test` (30/30 green), `make coverage` (`coverage/index.html` + `coverage/lcov.info`), `make build-image` (`rivendell-forge-materials:local`). *(Live Postgres/NATS `make test-integration` deferred pending independent ephemeral test stack tracked in `rivendell-forge-docs/dev/ephemeral-test-infra-proposal.md`.)*
