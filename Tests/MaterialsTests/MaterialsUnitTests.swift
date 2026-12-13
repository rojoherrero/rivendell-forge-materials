import Crypto
import Foundation
import Testing
@testable import MaterialsCore

// MARK: - In-Memory Transactional Fakes

final class FakeClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date = Date(timeIntervalSince1970: 1_797_180_000)) {
        self.current = initial
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

final class InMemoryMaterialsUoW: UnitOfWork, @unchecked Sendable {
    struct State: Sendable {
        var materials: [UUID: Material] = [:]
        var movements: [StockMovement] = []
        var nextMovementID: Int64 = 1
        var reservations: [UUID: Reservation] = [:]
        var outbox: [OutboundMaterialEvent] = []
    }

    private let lock = NSLock()
    private var state = State()

    func snapshot() -> State {
        lock.withLock { state }
    }

    func withinTransaction<T: Sendable>(
        _ body: @Sendable (any MaterialsTx) async throws -> T
    ) async throws -> T {
        let initial = lock.withLock { state }
        let tx = InMemoryTx(working: initial)
        let result = try await body(tx)
        let committed = tx.snapshot()
        lock.withLock { state = committed }
        return result
    }
}

private final class InMemoryTx: MaterialsTx, @unchecked Sendable {
    private let lock = NSLock()
    private var working: InMemoryMaterialsUoW.State

    init(working: InMemoryMaterialsUoW.State) {
        self.working = working
    }

    func snapshot() -> InMemoryMaterialsUoW.State {
        lock.withLock { working }
    }

    func countMaterials() async throws -> Int64 {
        lock.withLock { Int64(working.materials.count) }
    }

    func listMaterials(filter: ListMaterialsFilter) async throws -> Page<Material> {
        lock.withLock {
            var items = Array(working.materials.values)
            if let cat = filter.category {
                items = items.filter { $0.category == cat }
            }
            if let rarity = filter.rarity {
                items = items.filter { $0.rarity == rarity }
            }
            if let low = filter.lowStockOnly {
                items = items.filter { $0.isLowStock == low }
            }
            items.sort { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
            let total = Int64(items.count)
            let sliced = Array(items.dropFirst(filter.offset).prefix(filter.limit))
            return Page(items: sliced, total: total)
        }
    }

    func findMaterial(id: UUID) async throws -> Material? {
        lock.withLock { working.materials[id] }
    }

    func findMaterialsForUpdate(ids: [UUID]) async throws -> [Material] {
        lock.withLock {
            ids.compactMap { working.materials[$0] }
                .sorted { $0.id.uuidString < $1.id.uuidString }
        }
    }

    func insertMaterial(_ material: Material) async throws {
        try lock.withLock {
            if working.materials.values.contains(where: { $0.code == material.code }) {
                throw DomainError.conflict("duplicate code \(material.code)")
            }
            working.materials[material.id] = material
        }
    }

    func updateMaterial(_ material: Material) async throws {
        lock.withLock {
            working.materials[material.id] = material
        }
    }

    func insertMovement(
        materialID: UUID,
        movementType: MovementType,
        deltaAvailable: Int64,
        deltaReserved: Int64,
        reservationID: UUID?,
        actorID: UUID?,
        reason: String,
        createdAt: Date
    ) async throws {
        lock.withLock {
            let id = working.nextMovementID
            working.nextMovementID += 1
            working.movements.append(
                StockMovement(
                    id: id,
                    materialID: materialID,
                    movementType: movementType,
                    deltaAvailable: deltaAvailable,
                    deltaReserved: deltaReserved,
                    reservationID: reservationID,
                    actorID: actorID,
                    reason: reason,
                    createdAt: createdAt
                )
            )
        }
    }

    func listMovements(materialID: UUID, limit: Int, offset: Int) async throws -> Page<StockMovement> {
        lock.withLock {
            let matching = working.movements
                .filter { $0.materialID == materialID }
                .sorted { $0.id > $1.id }
            return Page(
                items: Array(matching.dropFirst(offset).prefix(limit)),
                total: Int64(matching.count)
            )
        }
    }

    func findReservation(id: UUID) async throws -> Reservation? {
        lock.withLock { working.reservations[id] }
    }

    func findReservation(key: String) async throws -> Reservation? {
        lock.withLock { working.reservations.values.first { $0.reservationKey == key } }
    }

    func findReservationForUpdate(id: UUID) async throws -> Reservation? {
        lock.withLock { working.reservations[id] }
    }

    func listReservations(filter: ListReservationsFilter) async throws -> Page<Reservation> {
        lock.withLock {
            var items = Array(working.reservations.values)
            if let st = filter.status {
                items = items.filter { $0.status == st }
            }
            if let comm = filter.commissionID, !comm.isEmpty {
                items = items.filter { $0.commissionID == comm }
            }
            items.sort { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
            return Page(
                items: Array(items.dropFirst(filter.offset).prefix(filter.limit)),
                total: Int64(items.count)
            )
        }
    }

    func insertReservation(_ reservation: Reservation) async throws {
        try lock.withLock {
            if working.reservations.values.contains(where: { $0.reservationKey == reservation.reservationKey }) {
                throw DomainError.conflict("duplicate reservation_key")
            }
            working.reservations[reservation.id] = reservation
        }
    }

    func updateReservationStatus(
        id: UUID,
        status: ReservationStatus,
        reason: String,
        updatedAt: Date,
        resolvedAt: Date
    ) async throws {
        lock.withLock {
            if var r = working.reservations[id] {
                r.status = status
                r.reason = reason
                r.updatedAt = updatedAt
                r.resolvedAt = resolvedAt
                working.reservations[id] = r
            }
        }
    }

    func findExpiredReservationsForUpdate(now: Date, limit: Int) async throws -> [Reservation] {
        lock.withLock {
            let expired = working.reservations.values
                .filter { $0.status == .reserved && ($0.expiresAt.map { $0 <= now } ?? false) }
                .sorted { ($0.expiresAt ?? now) < ($1.expiresAt ?? now) }
            return Array(expired.prefix(limit))
        }
    }

    func enqueueEvent(_ event: OutboundMaterialEvent) async throws {
        lock.withLock {
            working.outbox.append(event)
        }
    }
}

// MARK: - Unit Tests

private func claims(_ roles: [Role]) -> Claims {
    Claims(identityID: UUID(), email: "caller@rivendell.elf", roles: roles)
}

@Test func createRestockAdjustAndLowStockEvent() async throws {
    let uow = InMemoryMaterialsUoW()
    let clock = FakeClock()
    let svc = MaterialsService(uow: uow, clock: clock)
    let steward = claims([.steward])

    let mithril = try await svc.createMaterial(
        caller: steward,
        input: CreateMaterialInput(
            code: "Mithril_Ingot",
            name: "Mithril Ingot",
            category: .metal,
            unit: .ingot,
            rarity: .legendary,
            initialQty: 10,
            lowStockThreshold: 5
        ),
        correlationID: "req-1"
    )
    #expect(mithril.code == "mithril_ingot")
    #expect(mithril.availableQty == 10)
    #expect(!mithril.isLowStock)

    // Adjustment crossing below threshold emits StockAdjusted + LowStockDetected
    let lowered = try await svc.adjustStock(
        caller: steward,
        materialID: mithril.id,
        movementType: .adjustment,
        delta: -6,
        reason: "Audit recount",
        correlationID: "req-2"
    )
    #expect(lowered.availableQty == 4)
    #expect(lowered.isLowStock)

    let subjects = uow.snapshot().outbox.map(\.subject)
    #expect(subjects == [
        "forge.materials.v1.created",
        "forge.materials.v1.stock_adjusted",
        "forge.materials.v1.low_stock_detected",
    ])

    let movements = try await svc.listMovements(caller: claims([.smith]), materialID: mithril.id)
    #expect(movements.total == 2)
    #expect(movements.items[0].movementType == .adjustment)
    #expect(movements.items[1].movementType == .restock)
}

@Test func rbacGuardsRestrictMutationsAndAuditToAppropriateRoles() async throws {
    let uow = InMemoryMaterialsUoW()
    let svc = MaterialsService(uow: uow)
    let seededCount = try await svc.seedDefaultMaterialsIfEmpty()
    #expect(seededCount == 6)

    let patron = claims([.patron])
    let smith = claims([.smith])

    // Patron can browse catalog
    let catalog = try await svc.listMaterials(caller: patron, filter: ListMaterialsFilter())
    #expect(catalog.total == 6)

    let firstID = catalog.items[0].id

    // Patron cannot view movements or reserve
    await #expect(throws: DomainError.self) {
        _ = try await svc.listMovements(caller: patron, materialID: firstID)
    }
    await #expect(throws: DomainError.self) {
        _ = try await svc.reserveMaterials(
            caller: patron,
            reservationKey: "k1",
            commissionID: "c1",
            items: [ReservationItem(materialID: firstID, quantity: 1)],
            ttlSeconds: nil,
            reason: "test",
            correlationID: "req"
        )
    }

    // Regular smith cannot adjust stock
    await #expect(throws: DomainError.self) {
        _ = try await svc.adjustStock(
            caller: smith,
            materialID: firstID,
            movementType: .restock,
            delta: 5,
            reason: "nope",
            correlationID: "req"
        )
    }
}

@Test func atomicReservationIdempotencyConsumeReleaseAndExpiration() async throws {
    let uow = InMemoryMaterialsUoW()
    let clock = FakeClock()
    let svc = MaterialsService(uow: uow, clock: clock)
    let master = claims([.masterSmith])

    let m1 = try await svc.createMaterial(
        caller: master,
        input: CreateMaterialInput(code: "mithril", name: "Mithril", category: .metal, unit: .ingot, rarity: .legendary, initialQty: 10, lowStockThreshold: 2),
        correlationID: "c1"
    )
    let m2 = try await svc.createMaterial(
        caller: master,
        input: CreateMaterialInput(code: "timber", name: "Mallorn", category: .wood, unit: .plank, rarity: .rare, initialQty: 2, lowStockThreshold: 1),
        correlationID: "c2"
    )

    // All-or-nothing: requesting 3 timber (only 2 available) must NOT deduct m1
    await #expect(throws: DomainError.insufficientStock(materialID: m2.id, requested: 3, available: 2)) {
        _ = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "comm:fail",
            commissionID: "comm-fail",
            items: [
                ReservationItem(materialID: m1.id, quantity: 4),
                ReservationItem(materialID: m2.id, quantity: 3),
            ],
            ttlSeconds: 60,
            reason: "too much",
            correlationID: "c3"
        )
    }
    let m1AfterFail = try await svc.getMaterial(caller: master, id: m1.id)
    #expect(m1AfterFail.availableQty == 10)
    #expect(m1AfterFail.reservedQty == 0)

    // Valid reservation with 60s TTL
    let res1 = try await svc.reserveMaterials(
        caller: master,
        reservationKey: "comm:101",
        commissionID: "comm-101",
        items: [
            ReservationItem(materialID: m1.id, quantity: 4),
            ReservationItem(materialID: m2.id, quantity: 1),
        ],
        ttlSeconds: 60,
        reason: "Reforge blade",
        correlationID: "c4"
    )
    #expect(!res1.alreadyExisted)
    #expect(res1.reservation.status == .reserved)

    // Idempotent retry returns the same reservation without double-deducting
    let res1Dup = try await svc.reserveMaterials(
        caller: master,
        reservationKey: "comm:101",
        commissionID: "comm-101",
        items: [ReservationItem(materialID: m1.id, quantity: 4)],
        ttlSeconds: 60,
        reason: "Retry",
        correlationID: "c4"
    )
    #expect(res1Dup.alreadyExisted)
    #expect(res1Dup.reservation.id == res1.reservation.id)
    #expect((try await svc.getMaterial(caller: master, id: m1.id)).availableQty == 6)

    // Consume reservation permanently deducts reservedQty
    let consumed = try await svc.consumeReservation(
        caller: master,
        reservationID: res1.reservation.id,
        reason: "Forging started",
        correlationID: "c5"
    )
    #expect(consumed.status == .consumed)
    let m1AfterConsume = try await svc.getMaterial(caller: master, id: m1.id)
    #expect(m1AfterConsume.availableQty == 6)
    #expect(m1AfterConsume.reservedQty == 0)

    // Second reservation expires via TTL sweeper
    let res2 = try await svc.reserveMaterials(
        caller: master,
        reservationKey: "comm:202",
        commissionID: "comm-202",
        items: [ReservationItem(materialID: m1.id, quantity: 3)],
        ttlSeconds: 30,
        reason: "Temporary hold",
        correlationID: "c6"
    )
    #expect((try await svc.getMaterial(caller: master, id: m1.id)).availableQty == 3)

    clock.advance(seconds: 31)
    let expiredCount = try await svc.expireOverdueReservations()
    #expect(expiredCount == 1)

    let m1AfterExpire = try await svc.getMaterial(caller: master, id: m1.id)
    #expect(m1AfterExpire.availableQty == 6)
    #expect(m1AfterExpire.reservedQty == 0)

    let fetchedRes2 = try await svc.getReservation(caller: master, id: res2.reservation.id, key: nil)
    #expect(fetchedRes2.status == .expired)
}

@Test func ed25519JwksVerifierValidatesSignedJWTAndRejectsExpired() async throws {
    let privKey = Curve25519.Signing.PrivateKey()
    let pubB64 = JwksTokenVerifier.base64URLEncode(privKey.publicKey.rawRepresentation)
    let verifier = try JwksTokenVerifier(
        expectedIssuer: "rivendell-forge-identity",
        expectedAudience: "rivendell-forge",
        staticKeys: [(kid: "k1", publicKeyBase64URL: pubB64)]
    )

    func makeToken(exp: Int64) throws -> String {
        let header = JwksTokenVerifier.base64URLEncode(Data("{\"alg\":\"EdDSA\",\"typ\":\"JWT\",\"kid\":\"k1\"}".utf8))
        let sub = UUID().uuidString.lowercased()
        let payloadJSON = """
            {"iss":"rivendell-forge-identity","aud":["rivendell-forge"],"sub":"\(sub)","email":"elrond@rivendell.elf","roles":["steward"],"exp":\(exp)}
            """
        let payload = JwksTokenVerifier.base64URLEncode(Data(payloadJSON.utf8))
        let signingInput = Data("\(header).\(payload)".utf8)
        let sig = try privKey.signature(for: signingInput)
        return "\(header).\(payload).\(JwksTokenVerifier.base64URLEncode(sig))"
    }

    let validToken = try makeToken(exp: Int64(Date().timeIntervalSince1970) + 600)
    let verified = try await verifier.verify(token: validToken)
    #expect(verified.email == "elrond@rivendell.elf")
    #expect(verified.hasRole(.steward))

    let expiredToken = try makeToken(exp: Int64(Date().timeIntervalSince1970) - 60)
    await #expect(throws: DomainError.self) {
        _ = try await verifier.verify(token: expiredToken)
    }
}

@Test func dailyFileSinkRollsOverAtUTCMidnight() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("materials-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let clock = FakeClock(Date(timeIntervalSince1970: 1_797_206_390)) // 2026-12-13T23:59:50Z
    let sink = try DailyFileSink(dir: tmpDir.path, prefix: "materials", now: { clock.now() })
    defer { sink.close() }

    sink.write(Data("{\"msg\":\"day1\"}\n".utf8))
    clock.advance(seconds: 20) // 2026-12-14T00:00:10Z
    sink.write(Data("{\"msg\":\"day2\"}\n".utf8))
    sink.close()

    let day1 = try String(contentsOf: tmpDir.appendingPathComponent("materials-2026-12-13.log"), encoding: .utf8)
    let day2 = try String(contentsOf: tmpDir.appendingPathComponent("materials-2026-12-14.log"), encoding: .utf8)
    #expect(day1 == "{\"msg\":\"day1\"}\n")
    #expect(day2 == "{\"msg\":\"day2\"}\n")
}

@Test func outboxBackoffIsExponentialAndCapped() {
    #expect(OutboxRelay.backoffSeconds(attempts: 0) == 1)
    #expect(OutboxRelay.backoffSeconds(attempts: 1) == 2)
    #expect(OutboxRelay.backoffSeconds(attempts: 2) == 4)
    #expect(OutboxRelay.backoffSeconds(attempts: 3) == 8)
    #expect(OutboxRelay.backoffSeconds(attempts: 4) == 16)
    #expect(OutboxRelay.backoffSeconds(attempts: 5) == 30)
    #expect(OutboxRelay.backoffSeconds(attempts: 20) == 30)
}
