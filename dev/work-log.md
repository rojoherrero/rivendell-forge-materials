# Work Log — `rivendell-forge-materials`

Chronological record of completed slices, refactors, verification results, and metrics for the Materials Service (Swift 6).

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


---

## 2026-12-18 — Slice 4.5: Ephemeral Integration Test Stack

- Wired `make test-integration` in `Makefile` to run `RUN_INTEGRATION_TESTS=1 swift test --filter Integration` via `../rivendell-forge-docs/infra/run-with-test-infra.sh` against the RAM-backed `tmpfs` test stack (`127.0.0.1:5433` Postgres + `127.0.0.1:4223` NATS JetStream).
- Verified `materialsIntegrationPostgresNatsHTTPAndGRPC()` passes cleanly in `0.36s` with automatic teardown.
