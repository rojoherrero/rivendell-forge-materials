import Foundation

public struct CreateMaterialInput: Sendable {
    public let code: String
    public let name: String
    public let category: MaterialCategory
    public let unit: MaterialUnit
    public let rarity: MaterialRarity
    public let initialQty: Int64
    public let lowStockThreshold: Int64
    public let notes: String

    public init(
        code: String,
        name: String,
        category: MaterialCategory,
        unit: MaterialUnit,
        rarity: MaterialRarity,
        initialQty: Int64 = 0,
        lowStockThreshold: Int64 = 5,
        notes: String = ""
    ) {
        self.code = code
        self.name = name
        self.category = category
        self.unit = unit
        self.rarity = rarity
        self.initialQty = initialQty
        self.lowStockThreshold = lowStockThreshold
        self.notes = notes
    }
}

public struct UpdateMaterialInput: Sendable {
    public let name: String?
    public let rarity: MaterialRarity?
    public let lowStockThreshold: Int64?
    public let notes: String?

    public init(
        name: String? = nil,
        rarity: MaterialRarity? = nil,
        lowStockThreshold: Int64? = nil,
        notes: String? = nil
    ) {
        self.name = name
        self.rarity = rarity
        self.lowStockThreshold = lowStockThreshold
        self.notes = notes
    }
}

public struct ReserveMaterialsOutput: Sendable, Equatable {
    public let reservation: Reservation
    public let alreadyExisted: Bool

    public init(reservation: Reservation, alreadyExisted: Bool) {
        self.reservation = reservation
        self.alreadyExisted = alreadyExisted
    }
}

public struct MaterialsService: Sendable {
    let uow: any UnitOfWork
    let clock: any Clock
    let defaultReservationTTLSeconds: Int64

    public init(
        uow: any UnitOfWork,
        clock: any Clock = SystemClock(),
        defaultReservationTTLSeconds: Int64 = 0
    ) {
        self.uow = uow
        self.clock = clock
        self.defaultReservationTTLSeconds = max(0, defaultReservationTTLSeconds)
    }

    // MARK: - Shared Internal Helpers

    func normalizePagination(limit: Int, offset: Int) throws -> (limit: Int, offset: Int) {
        let finalLimit = limit == 0 ? 50 : limit
        guard (1...100).contains(finalLimit) else {
            throw DomainError.validation("limit must be between 1 and 100")
        }
        guard offset >= 0 else {
            throw DomainError.validation("offset must be greater than or equal to 0")
        }
        return (finalLimit, offset)
    }

    func mergeAndValidateItems(_ items: [ReservationItem]) throws -> [ReservationItem] {
        guard !items.isEmpty else {
            throw DomainError.validation("at least one material item is required")
        }
        var totals: [UUID: Int64] = [:]
        var order: [UUID] = []
        for item in items {
            guard item.quantity > 0 else {
                throw DomainError.validation("quantity for material \(item.materialID) must be > 0")
            }
            if totals[item.materialID] == nil {
                order.append(item.materialID)
            }
            totals[item.materialID, default: 0] += item.quantity
        }
        return order.map { ReservationItem(materialID: $0, quantity: totals[$0]!) }
    }

    func lockMaterialsByID(
        tx: any MaterialsTx,
        ids: [UUID]
    ) async throws -> [UUID: Material] {
        let sortedIDs = Set(ids).sorted { $0.uuidString < $1.uuidString }
        let locked = try await tx.findMaterialsForUpdate(ids: sortedIDs)
        return Dictionary(uniqueKeysWithValues: locked.map { ($0.id, $0) })
    }

    func enqueueLowStockEvent(
        tx: any MaterialsTx,
        material: Material,
        now: Date,
        correlationID: String
    ) async throws {
        try await tx.enqueueEvent(
            .lowStockDetected(
                meta: EventMeta(occurredAt: now, correlationID: correlationID),
                materialID: material.id,
                code: material.code,
                name: material.name,
                availableQuantity: material.availableQty,
                lowStockThreshold: material.lowStockThreshold
            )
        )
    }
}
