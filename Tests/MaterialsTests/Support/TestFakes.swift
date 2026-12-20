import Foundation
@testable import MaterialsCore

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

func makeClaims(
    identityID: UUID = UUID(),
    email: String = "caller@rivendell.elf",
    roles: [Role]
) -> Claims {
    Claims(identityID: identityID, email: email, roles: roles)
}

struct StaticTokenVerifier: TokenVerifier {
    let tokens: [String: Claims]
    let fallbackError: DomainError

    init(_ tokens: [String: Claims], fallbackError: DomainError = .unauthorized("invalid token")) {
        self.tokens = tokens
        self.fallbackError = fallbackError
    }

    func verify(token: String) async throws -> Claims {
        guard let claims = tokens[token] else {
            throw fallbackError
        }
        return claims
    }
}

struct StubReadinessChecker: ReadinessChecker {
    let error: (any Error & Sendable)?

    init(error: (any Error & Sendable)? = nil) {
        self.error = error
    }

    func checkReady() async throws {
        if let error {
            throw error
        }
    }
}

final class FakeRawPublisher: RawEventPublisher, @unchecked Sendable {
    struct PublishedMessage: Sendable, Equatable {
        let subject: String
        let eventID: UUID
        let correlationID: String
        let traceHeaders: [String: String]
        let payload: Data
    }

    private let lock = NSLock()
    private var messages: [PublishedMessage] = []
    private var failSubjects: Set<String> = []
    private var errorToThrow: (any Error & Sendable)?

    func setFail(subjects: Set<String> = [], error: (any Error & Sendable)? = nil) {
        lock.withLock {
            failSubjects = subjects
            errorToThrow = error
        }
    }

    func published() -> [PublishedMessage] {
        lock.withLock { messages }
    }

    func publishRaw(
        subject: String,
        eventID: UUID,
        correlationID: String,
        traceHeaders: [(String, String)],
        payload: Data
    ) async throws {
        try lock.withLock {
            if let err = errorToThrow, failSubjects.isEmpty || failSubjects.contains(subject) {
                throw err
            }
            let headersMap = Dictionary(traceHeaders, uniquingKeysWith: { _, new in new })
            messages.append(
                PublishedMessage(
                    subject: subject,
                    eventID: eventID,
                    correlationID: correlationID,
                    traceHeaders: headersMap,
                    payload: payload
                )
            )
        }
    }
}

final class FakeOutboxStore: OutboxBatchStore, @unchecked Sendable {
    struct FailureRecord: Sendable, Equatable {
        let id: Int64
        let lastError: String
        let nextAttemptAt: Date
    }

    private let lock = NSLock()
    private var batches: [[OutboxRecord]]
    private var publishedIDs: [Int64] = []
    private var failures: [FailureRecord] = []
    private var storeError: (any Error & Sendable)?

    init(batches: [[OutboxRecord]] = [], storeError: (any Error & Sendable)? = nil) {
        self.batches = batches
        self.storeError = storeError
    }

    func enqueueBatch(_ records: [OutboxRecord]) {
        lock.withLock { batches.append(records) }
    }

    func published() -> [Int64] {
        lock.withLock { publishedIDs }
    }

    func failed() -> [FailureRecord] {
        lock.withLock { failures }
    }

    func withPendingBatch(
        now _: Date,
        limit: Int,
        body: @Sendable (any OutboxBatchHandle) async throws -> Void
    ) async throws -> Int {
        let nextRecords: [OutboxRecord] = try lock.withLock {
            if let storeError {
                throw storeError
            }
            guard !batches.isEmpty else { return [] }
            let first = batches.removeFirst()
            return Array(first.prefix(limit))
        }
        guard !nextRecords.isEmpty else { return 0 }

        let handle = Handle(records: nextRecords, store: self)
        try await body(handle)
        return nextRecords.count
    }

    fileprivate func recordPublished(_ id: Int64) {
        lock.withLock { publishedIDs.append(id) }
    }

    fileprivate func recordFailed(id: Int64, lastError: String, nextAttemptAt: Date) {
        lock.withLock {
            failures.append(FailureRecord(id: id, lastError: lastError, nextAttemptAt: nextAttemptAt))
        }
    }

    private final class Handle: OutboxBatchHandle, @unchecked Sendable {
        let records: [OutboxRecord]
        let store: FakeOutboxStore

        init(records: [OutboxRecord], store: FakeOutboxStore) {
            self.records = records
            self.store = store
        }

        func markPublished(id: Int64, publishedAt _: Date) async throws {
            store.recordPublished(id)
        }

        func markFailed(id: Int64, lastError: String, nextAttemptAt: Date) async throws {
            store.recordFailed(id: id, lastError: lastError, nextAttemptAt: nextAttemptAt)
        }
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
    private var forcedError: (any Error & Sendable)?

    func snapshot() -> State {
        lock.withLock { state }
    }

    func mutateState(_ body: (inout State) -> Void) {
        lock.withLock { body(&state) }
    }

    func setForcedError(_ error: (any Error & Sendable)?) {
        lock.withLock { forcedError = error }
    }

    func withinTransaction<T: Sendable>(
        _ body: @Sendable (any MaterialsTx) async throws -> T
    ) async throws -> T {
        if let forced = lock.withLock({ forcedError }) {
            throw forced
        }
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
