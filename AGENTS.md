# AGENTS.md — `rivendell-forge-materials`

> **Status: Swift Frozen (Maintenance-Only)** — Per [`../rivendell-forge-docs/docs/adr/0015-consolidate-backend-to-go-and-rust.md`](../rivendell-forge-docs/docs/adr/0015-consolidate-backend-to-go-and-rust.md), Swift is frozen across The Forge of Rivendell and this service is scheduled for a contract-preserving rewrite in **Rust or Go** (Slice 11 in `../rivendell-forge-docs/dev/roadmap.md`). Limit Swift changes here to critical bug or contract fixes; do not add new Swift features or non-essential refactors.

Service-level instructions for AI agents and contributors working in **The Forge of Rivendell — Materials Service** (Swift 6).

## Authoritative Context

Always consult sibling `../rivendell-forge-docs/` before changing contracts or behavior:
- `../rivendell-forge-docs/AGENTS.md`
- `../rivendell-forge-docs/docs/adr/0008-internal-grpc-boundary.md`
- `../rivendell-forge-docs/docs/adr/0010-swift-service-stack-and-testing.md`
- `../rivendell-forge-docs/specs/004-materials-service.md`
- `../rivendell-forge-docs/proto/forge/materials/v1/{service,events}.proto`
- `../rivendell-forge-docs/openapi/materials-v1.yaml`

## Module Layout (`Sources/MaterialsCore/`)

Keep non-test, non-generated source files cohesive (one responsibility per file, hard ceiling **≤ 350 LOC**):

- **`Domain/`:** `Models.swift`, `Ports.swift`, `Errors.swift`, `Events.swift` (zero infrastructure imports).
- **`App/` (`MaterialsService` extensions):**
  - `MaterialsService.swift` — DTO inputs/outputs, service init, shared pagination/item/locking helpers.
  - `MaterialsCatalogService.swift` — catalog reads & metadata CRUD (`listMaterials`, `getMaterial`, `createMaterial`, `updateMaterial`).
  - `MaterialsStockService.swift` — stock adjustments & movement ledger (`adjustStock`, `listMovements`).
  - `MaterialsReservationService.swift` — reservation queries, availability checks, atomic creation (`listReservations`, `getReservation`, `checkAvailability`, `reserveMaterials`).
  - `MaterialsReservationResolutionService.swift` — reservation lifecycle resolution (`consumeReservation`, `releaseReservation`, `expireOverdueReservations`).
  - `MaterialsSeedService.swift` — idempotent starter catalog seed (`seedDefaultMaterialsIfEmpty`).
- **`Adapter/HTTP/`:** `HTTPModels.swift` (DTOs), `HTTPMiddleware.swift` (request ID, auth, JSON/error helpers), `MaterialsRoutes.swift` (router + flat handlers & query parsers).
- **`Adapter/GRPC/`:** `GRPCMappers.swift` (Protobuf/UUID/error mappers), `MaterialsGRPCService.swift` (`MaterialsGRPCProvider` + `MaterialsGRPCServerService`).
- **`Adapter/Postgres/`:** `PostgresUnitOfWork.swift` (`OutboxWakeup`, `PostgresUnitOfWork`, `PostgresMaterialsTx` core + `enqueueEvent`), `PostgresMaterialsRepo.swift`, `PostgresReservationsRepo.swift`, `PostgresMovementsRepo.swift`, `PostgresOutboxStore.swift`, `OutboxRelay.swift`, `Migrations.swift`.
- **`Adapter/NATS/`:** `NatsWireProtocol.swift` (pure framing & reply validation), `NatsJetStreamPublisher.swift` (SwiftNIO actor), `EventCodec.swift`.
- **`Adapter/JWKS/`:** `JwksTokenVerifier.swift` (injectable `Clock` & JWKS fetcher for deterministic tests).
- **`Adapter/Background/`:** `ReservationSweeper.swift`.
- **`Logging/` & `Config.swift`:** `DailyJSONLogHandler.swift`, `Config.swift`.

## Conventions & Quality Gates

- **Hexagonal Architecture:** Keep `Domain/` and `App/` free of Hummingbird, gRPC, `PostgresNIO`, NATS, and Protobuf imports.
- **Transactional Outbox:** All outbound `FORGE_MATERIALS` events are enqueued atomically inside the `UnitOfWork` transaction and published by `OutboxRelay` (`FOR UPDATE SKIP LOCKED`).
- **Atomic Reservations:** Lock materials in ascending UUID order (`SELECT ... FOR UPDATE`) to prevent deadlocks, and enforce `reservation_key` idempotency.
- **Test layout (`Tests/MaterialsTests/`):** Shared fakes/helpers live in `Support/` (`TestFakes.swift`, `TestJWT.swift`, `FakeNatsServer.swift`); keep unit tests split into focused per-module suites alongside `MaterialsIntegrationTests.swift`.
- **Quality gates:**
  - `make test` — fast Swift 6 strict-concurrency unit tests with in-memory fakes and loopback NIO tests.
  - `make coverage` — containerized `swift:6.3-noble` `swift test --enable-code-coverage` + `llvm-cov` (`coverage/index.html`, `coverage/lcov.info`, isolated `--scratch-path .build-coverage`).
  - `make test-integration` — live Postgres + NATS integration suite (`RUN_INTEGRATION_TESTS=1`).
  - `make build-image` — multi-stage release OCI container build.
