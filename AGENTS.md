# AGENTS.md — `rivendell-forge-materials`

Service-level instructions for AI agents and contributors working in **The Forge of Rivendell — Materials Service** (Swift 6).

## Authoritative Context

Always consult sibling `../rivendell-forge-docs/` before changing contracts or behavior:
- `../rivendell-forge-docs/AGENTS.md`
- `../rivendell-forge-docs/docs/adr/0008-internal-grpc-boundary.md`
- `../rivendell-forge-docs/docs/adr/0010-swift-service-stack-and-testing.md`
- `../rivendell-forge-docs/specs/004-materials-service.md`
- `../rivendell-forge-docs/proto/forge/materials/v1/{service,events}.proto`
- `../rivendell-forge-docs/openapi/materials-v1.yaml`

## Conventions

- **Hexagonal Architecture:** Keep `Domain/` and `App/` free of Hummingbird, gRPC, `PostgresNIO`, NATS, and Protobuf imports.
- **Transactional Outbox:** All outbound `FORGE_MATERIALS` events are enqueued atomically inside the `UnitOfWork` transaction and published by `OutboxRelay` (`FOR UPDATE SKIP LOCKED`).
- **Atomic Reservations:** Lock materials in ascending UUID order (`SELECT ... FOR UPDATE`) to prevent deadlocks, and enforce `reservation_key` idempotency.
- **Quality gates:** Every change must pass `swift test` (strict Swift 6 concurrency) and `RUN_INTEGRATION_TESTS=1 swift test --filter Integration` against Compose Postgres + NATS.
