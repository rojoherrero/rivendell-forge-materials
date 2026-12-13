import Foundation

public protocol MaterialsTx: Sendable {
    func countMaterials() async throws -> Int64
    func listMaterials(filter: ListMaterialsFilter) async throws -> Page<Material>
    func findMaterial(id: UUID) async throws -> Material?
    func findMaterialsForUpdate(ids: [UUID]) async throws -> [Material]
    func insertMaterial(_ material: Material) async throws
    func updateMaterial(_ material: Material) async throws

    func insertMovement(
        materialID: UUID,
        movementType: MovementType,
        deltaAvailable: Int64,
        deltaReserved: Int64,
        reservationID: UUID?,
        actorID: UUID?,
        reason: String,
        createdAt: Date
    ) async throws
    func listMovements(materialID: UUID, limit: Int, offset: Int) async throws -> Page<StockMovement>

    func findReservation(id: UUID) async throws -> Reservation?
    func findReservation(key: String) async throws -> Reservation?
    func findReservationForUpdate(id: UUID) async throws -> Reservation?
    func listReservations(filter: ListReservationsFilter) async throws -> Page<Reservation>
    func insertReservation(_ reservation: Reservation) async throws
    func updateReservationStatus(
        id: UUID,
        status: ReservationStatus,
        reason: String,
        updatedAt: Date,
        resolvedAt: Date
    ) async throws
    func findExpiredReservationsForUpdate(now: Date, limit: Int) async throws -> [Reservation]

    func enqueueEvent(_ event: OutboundMaterialEvent) async throws
}

public protocol UnitOfWork: Sendable {
    func withinTransaction<T: Sendable>(
        _ body: @Sendable (any MaterialsTx) async throws -> T
    ) async throws -> T
}

public protocol TokenVerifier: Sendable {
    func verify(token: String) async throws -> Claims
}

public protocol ReadinessChecker: Sendable {
    func checkReady() async throws
}

public protocol Clock: Sendable {
    func now() -> Date
}

public struct SystemClock: Clock {
    public init() {}
    public func now() -> Date { Date() }
}
