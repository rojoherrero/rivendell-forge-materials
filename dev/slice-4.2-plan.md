# Slice 4.2 Plan — `rivendell-forge-materials` Refactoring & Unit Test Coverage

> **Status:** Locked (via `/grill-me` on 2026-12-15)  
> **Parent Plan:** [slice-4-refactoring-plan.md](../../rivendell-forge-docs/dev/slice-4-refactoring-plan.md)  
> **Target Repo:** `rivendell-forge-materials` (Swift 6)

---

## 1. Locked Design Decisions

1. **Coverage Tooling (`make coverage`):**
   - Run `swift test --enable-code-coverage` + `llvm-cov` (`report`, `show --format=html` → `coverage/index.html`, `export --format=lcov` → `coverage/lcov.info`) inside **`docker.io/library/swift:6.3-noble`** via Podman.
   - Use an isolated **`--scratch-path .build-coverage`** so Ubuntu Noble SwiftPM build artifacts never collide with host Fedora Swift 6.3.2 `.build/`.
   - Exclude non-production files via `--ignore-filename-regex='(\.build(-coverage)?/|Tests/|/Gen/)'`.
   - Add `coverage/` and `.build-coverage/` to both `.gitignore` and `.containerignore` (plus `dev/` to `.containerignore`).
   - Keep `make coverage` informational (terminal summary + HTML + LCOV).

2. **Structural Decomposition (Hard Ceiling ≤ 350 LOC per non-test, non-generated file):**
   - **`App/` (`MaterialsService.swift`, 836 LOC → 4 cohesive files using Swift `extension MaterialsService`, 100% public API compatible):**
     - `MaterialsService.swift` — DTO inputs/outputs (`CreateMaterialInput`, `UpdateMaterialInput`, `ReserveMaterialsOutput`), `MaterialsService` struct/init, and shared internal helpers (`normalizePagination`, `mergeAndValidateItems`, `lockMaterialsByID`, `enqueueLowStockIfCrossed`).
     - `MaterialsCatalogService.swift` — `listMaterials`, `getMaterial`, `createMaterial`, `updateMaterial`, `adjustStock`, `listMovements`.
     - `MaterialsReservationService.swift` — `listReservations`, `checkAvailability`, `reserveMaterials`, `consumeReservation`, `releaseReservation`, `getReservation`, `expireOverdueReservations`, plus shared reservation-resolution helpers eliminating consume/release/expire duplication.
     - `MaterialsSeedService.swift` — `seedDefaultMaterialsIfEmpty`.
   - **`Adapter/Postgres/` (`PostgresUnitOfWork.swift` 551 LOC & `OutboxRelay.swift` 256 LOC):**
     - `PostgresUnitOfWork.swift` — `OutboxWakeup`, `PostgresUnitOfWork`, `EnqueueTracker`, `PostgresMaterialsTx` core + `enqueueEvent`.
     - `PostgresMaterialsRepo.swift` — `extension PostgresMaterialsTx` (materials queries/mutations + `decodeMaterials`).
     - `PostgresReservationsRepo.swift` — `extension PostgresMaterialsTx` (reservations queries/mutations + `decodeReservations`).
     - `PostgresMovementsRepo.swift` — `extension PostgresMaterialsTx` (`insertMovement`, `listMovements`).
     - `PostgresOutboxStore.swift` — extracted `OutboxRecord`, `OutboxBatchHandle`, `OutboxBatchStore`, `PostgresOutboxStore`, `PostgresOutboxBatchHandle`.
     - `OutboxRelay.swift` — pure relay service (`OutboxRelay`, `drain`, `processBatch`, `backoffSeconds`) decoupled from raw SQL.
     - Leave `Migrations.swift` (167 LOC) untouched.
   - **`Adapter/HTTP/` (`MaterialsHTTPApp.swift`, 487 LOC → 3 files):**
     - `HTTPModels.swift` — all REST DTO structs (`internal`).
     - `HTTPMiddleware.swift` — `MaterialsRequestContext`, `RequestIDAndLogMiddleware`, `authenticate`, `parseUUID`, `decodeJSON`, `jsonResponse`, `errorResponse`.
     - `MaterialsRoutes.swift` — `MaterialsHTTP.buildRouter` + flat route handlers and query-filter parsers.
   - **`Adapter/GRPC/` (`MaterialsGRPCService.swift`, 267 LOC → 2 files):**
     - `GRPCMappers.swift` — `parseItems`, `parseUUID`, `toProtoReservation`, `toProtoAvailability`, `mapRPCError`.
     - `MaterialsGRPCService.swift` — `MaterialsGRPCProvider` (with shared authenticated RPC wrapper eliminating repetitive `do/catch DomainError` blocks) + `MaterialsGRPCServerService`.
   - **`Adapter/NATS/` (`NatsJetStreamPublisher.swift`, 255 LOC → 2 files):**
     - `NatsWireProtocol.swift` — pure framing/parsing helpers (`CONNECT`, `SUB`, `PUB`/`HPUB`, `MSG`/`HMSG` header parsing, JetStream `PubAck` & stream-create JSON checks).
     - `NatsJetStreamPublisher.swift` — actor + `NatsLineReader` + `sendRequest`, removing dead unused private fields (`connection`, `readBuffer`) while keeping `public func close() async` intact.
   - **`Adapter/JWKS/` (`JwksTokenVerifier.swift`, 242 LOC):**
     - Keep single file; add default-valued `clock: any Clock = SystemClock()` and an optional JWKS fetch closure (defaulting to existing `AsyncHTTPClient.HTTPClient` GET fetch) so all public `init` signatures remain 100% source-compatible.

3. **Test Suite Layout & Formatting Scope:**
   - Split `Tests/MaterialsTests/` into:
     - `Support/TestFakes.swift` (`FakeClock`, `InMemoryMaterialsUoW`, `InMemoryTx`, `StaticTokenVerifier`, `StubReadinessChecker`, `FakeOutboxStore`, `FakeRawPublisher`).
     - `Support/TestJWT.swift` (Ed25519 keypair + signed JWT builder).
     - `Support/FakeNatsServer.swift` (in-process SwiftNIO `ServerBootstrap` loopback server on `127.0.0.1:0`).
     - Focused test files:
       - `MaterialsServiceTests.swift` (catalog CRUD, updates, stock adjustments, low-stock edge transitions, pagination bounds, RBAC, reservation merge/idempotency/consume/release/invalid-state/expire, seeding idempotency).
       - `MaterialsHTTPTests.swift` (`HummingbirdTesting` against `MaterialsHTTP.buildRouter`: all routes, query filters, invalid UUID/JSON 400s, auth 401/403, 404/409/503/500 mapping, `X-Request-Id` propagation, `/healthz`, `/readyz`).
       - `MaterialsGRPCTests.swift` (direct `MaterialsGRPCProvider` calls with `ServerContext`: all 5 RPCs, auth metadata, `x-request-id` correlation, `GetReservation` by ID & key, all `DomainError` → `RPCError.Code` mappings, `GRPCMappers`).
       - `NatsJetStreamPublisherTests.swift` (`NatsWireProtocol` + loopback `FakeNatsServer` covering `CONNECT`/`PING`→`PONG`/`+OK`/`-ERR`/`MSG`/`HMSG`/chunked TCP reads, `ensureStream` including `10058` idempotency, `publishRaw` `PubAck` success & error paths, `isConnected`, invalid `NATS_URL`).
       - `JwksTokenVerifierTests.swift` (valid/expired/tampered/malformed JWTs, string & array `aud`, cache TTL expiry, unknown `kid` refresh, rate-limited refresh-on-signature-mismatch within & past `minRefreshInterval`, HTTP non-200 / empty-keys errors).
       - `EventCodecTests.swift` (all 6 `OutboundMaterialEvent` Protobuf roundtrips & enum mappers).
       - `OutboxRelayTests.swift` (`processBatch` success/failure/retry/backoff, `drain` multi-batch & error handling, `OutboxWakeup` + graceful cancellation).
       - `InfrastructureTests.swift` (`ReservationSweeper` sweep & graceful shutdown, `Config.fromEnv`, `PostgresConfigParser`, `DailyFileSink` rollover, `JSONDailyLogHandler` output, `DomainError.description`).
     - Keep `MaterialsIntegrationTests.swift` intact for live Compose Postgres + NATS verification.
   - Skip adding `swift-format` enforcement in Slice 4.2 to keep diffs surgical and contract-preserving.

---

## 2. Execution Plan (3-Step Commit Rhythm)

### Step 1 — Coverage Tooling & Baseline
- [x] Add `make coverage` target to `Makefile` using `docker.io/library/swift:6.3-noble` + `--scratch-path .build-coverage`.
- [x] Add `coverage/` and `.build-coverage/` to `.gitignore` and `.containerignore` (plus `dev/` to `.containerignore`).
- [x] Run `make coverage` and record baseline metrics (6 unit tests; whole-repo `MaterialsCore`: **29.16%** lines [1,144/3,923], **23.27%** regions [259/1,113], **25.15%** functions [83/330]; `App/MaterialsService.swift` 69.60% lines, `JwksTokenVerifier.swift` 58.47%, `DailyJSONLogHandler.swift` 55.30%, HTTP/gRPC/NATS/Sweeper/Config 0.00%, `OutboxRelay.swift` 1.27%).
- [x] Commit Step 1.

### Step 2 — Characterization Tests & Structural Refactor
- [x] Extract shared test helpers (`Tests/MaterialsTests/Support/`) and add thin HTTP/gRPC characterization tests before moving code.
- [x] Perform mechanical structural splits:
  - `MaterialsService.swift` (836 LOC) → 6 cohesive SRP files (`MaterialsService` 129, `MaterialsCatalogService` 176, `MaterialsStockService` 121, `MaterialsReservationService` 211, `MaterialsReservationResolutionService` 192, `MaterialsSeedService` 53).
  - `PostgresUnitOfWork.swift` (551 LOC) → 4 files (`PostgresUnitOfWork` 89, `PostgresMaterialsRepo` 167, `PostgresReservationsRepo` 233, `PostgresMovementsRepo` 77).
  - `OutboxRelay.swift` (256 LOC) → `PostgresOutboxStore.swift` (126) + `OutboxRelay.swift` (147).
  - `MaterialsHTTPApp.swift` (487 LOC) → `HTTPModels.swift` (146) + `HTTPMiddleware.swift` (145) + `MaterialsRoutes.swift` (212).
  - `MaterialsGRPCService.swift` (267 LOC) → `GRPCMappers.swift` (79) + `MaterialsGRPCService.swift` (193).
  - `NatsJetStreamPublisher.swift` (255 LOC) → `NatsWireProtocol.swift` (100) + `NatsJetStreamPublisher.swift` (198).
  - Add backwards-compatible `clock` + JWKS fetch closure defaults to `JwksTokenVerifier.swift` (252).
- [x] Verify all non-test, non-generated source files are strictly **≤ 350 LOC** (max is **273 LOC** in `Domain/Models.swift`; max in `App/` is **211 LOC**).
- [x] Verify `swift test` passes (live Compose `make test-integration` deferred per user decision; ephemeral `infra/compose.test.yml` proposal logged in `rivendell-forge-docs/dev/ephemeral-test-infra-proposal.md`).

### Step 3 — Expanded Unit Tests, Docs & Full Verification
- [x] Expand unit test suites across all 8 focused test files (30 tests in 8 suites, passing in `0.108s`) hitting **99.33% line coverage** on `Domain/` + `App/` + non-DB adapters (target ≥ 80%).
- [x] Run `make coverage` and record before/after metrics (whole-repo `MaterialsCore` lines **29.16% → 81.23%** [+52.07 pp], regions **23.27% → 83.94%** [+60.67 pp], functions **25.15% → 87.22%** [+62.07 pp]).
- [x] Run `make test` and `make build-image` (verifying `coverage/`, `.build-coverage/`, and `dev/` are excluded from build context).
- [x] Update `AGENTS.md`, `README.md`, and `dev/work-log.md` with the refactored module layout, `make coverage`, and Slice 4.2 summary/metrics.
- [x] Update `../rivendell-forge-docs/dev/progress-log.md` + `../rivendell-forge-docs/dev/slice-4-refactoring-plan.md` checklist (pending explicit user approval before committing).
