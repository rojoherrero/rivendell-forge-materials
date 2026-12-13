import Foundation

public enum Role: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case steward
    case masterSmith = "master_smith"
    case smith
    case patron
}

public struct Claims: Sendable, Equatable {
    public let identityID: UUID
    public let email: String
    public let roles: [Role]

    public init(identityID: UUID, email: String, roles: [Role]) {
        self.identityID = identityID
        self.email = email
        self.roles = roles
    }

    public func hasRole(_ role: Role) -> Bool {
        roles.contains(role)
    }

    public var canManageCatalog: Bool {
        hasRole(.steward) || hasRole(.masterSmith)
    }

    public var isForgeStaff: Bool {
        hasRole(.steward) || hasRole(.masterSmith) || hasRole(.smith)
    }
}

public enum MaterialCategory: String, Sendable, Codable, Equatable, CaseIterable {
    case metal
    case wood
    case gem
    case reagent
}

public enum MaterialUnit: String, Sendable, Codable, Equatable, CaseIterable {
    case ingot
    case bar
    case plank
    case gram
    case shard
}

public enum MaterialRarity: String, Sendable, Codable, Equatable, CaseIterable {
    case common
    case rare
    case legendary
}

public enum MovementType: String, Sendable, Codable, Equatable, CaseIterable {
    case restock
    case adjustment
    case reserve
    case release
    case consume
    case expire
}

public enum ReservationStatus: String, Sendable, Codable, Equatable, CaseIterable {
    case reserved
    case consumed
    case released
    case expired
}

public struct Material: Sendable, Equatable {
    public let id: UUID
    public let code: String
    public var name: String
    public let category: MaterialCategory
    public let unit: MaterialUnit
    public var rarity: MaterialRarity
    public var availableQty: Int64
    public var reservedQty: Int64
    public var lowStockThreshold: Int64
    public var notes: String
    public let createdAt: Date
    public var updatedAt: Date

    public var isLowStock: Bool {
        availableQty <= lowStockThreshold
    }

    public init(
        id: UUID,
        code: String,
        name: String,
        category: MaterialCategory,
        unit: MaterialUnit,
        rarity: MaterialRarity,
        availableQty: Int64,
        reservedQty: Int64,
        lowStockThreshold: Int64,
        notes: String,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.code = code
        self.name = name
        self.category = category
        self.unit = unit
        self.rarity = rarity
        self.availableQty = availableQty
        self.reservedQty = reservedQty
        self.lowStockThreshold = lowStockThreshold
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct StockMovement: Sendable, Equatable {
    public let id: Int64
    public let materialID: UUID
    public let movementType: MovementType
    public let deltaAvailable: Int64
    public let deltaReserved: Int64
    public let reservationID: UUID?
    public let actorID: UUID?
    public let reason: String
    public let createdAt: Date

    public init(
        id: Int64,
        materialID: UUID,
        movementType: MovementType,
        deltaAvailable: Int64,
        deltaReserved: Int64,
        reservationID: UUID?,
        actorID: UUID?,
        reason: String,
        createdAt: Date
    ) {
        self.id = id
        self.materialID = materialID
        self.movementType = movementType
        self.deltaAvailable = deltaAvailable
        self.deltaReserved = deltaReserved
        self.reservationID = reservationID
        self.actorID = actorID
        self.reason = reason
        self.createdAt = createdAt
    }
}

public struct ReservationItem: Sendable, Equatable {
    public let materialID: UUID
    public let quantity: Int64

    public init(materialID: UUID, quantity: Int64) {
        self.materialID = materialID
        self.quantity = quantity
    }
}

public struct Reservation: Sendable, Equatable {
    public let id: UUID
    public let reservationKey: String
    public let commissionID: String
    public var status: ReservationStatus
    public let items: [ReservationItem]
    public let expiresAt: Date?
    public var reason: String
    public let createdBy: UUID?
    public let createdAt: Date
    public var updatedAt: Date
    public var resolvedAt: Date?

    public init(
        id: UUID,
        reservationKey: String,
        commissionID: String,
        status: ReservationStatus,
        items: [ReservationItem],
        expiresAt: Date?,
        reason: String,
        createdBy: UUID?,
        createdAt: Date,
        updatedAt: Date,
        resolvedAt: Date?
    ) {
        self.id = id
        self.reservationKey = reservationKey
        self.commissionID = commissionID
        self.status = status
        self.items = items
        self.expiresAt = expiresAt
        self.reason = reason
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.resolvedAt = resolvedAt
    }
}

public struct MaterialAvailabilityResult: Sendable, Equatable {
    public let materialID: UUID
    public let requestedQuantity: Int64
    public let availableQuantity: Int64
    public let sufficient: Bool
    public let found: Bool

    public init(
        materialID: UUID,
        requestedQuantity: Int64,
        availableQuantity: Int64,
        sufficient: Bool,
        found: Bool
    ) {
        self.materialID = materialID
        self.requestedQuantity = requestedQuantity
        self.availableQuantity = availableQuantity
        self.sufficient = sufficient
        self.found = found
    }
}

public struct ListMaterialsFilter: Sendable, Equatable {
    public var category: MaterialCategory?
    public var rarity: MaterialRarity?
    public var lowStockOnly: Bool?
    public var limit: Int
    public var offset: Int

    public init(
        category: MaterialCategory? = nil,
        rarity: MaterialRarity? = nil,
        lowStockOnly: Bool? = nil,
        limit: Int = 50,
        offset: Int = 0
    ) {
        self.category = category
        self.rarity = rarity
        self.lowStockOnly = lowStockOnly
        self.limit = limit
        self.offset = offset
    }
}

public struct ListReservationsFilter: Sendable, Equatable {
    public var status: ReservationStatus?
    public var commissionID: String?
    public var limit: Int
    public var offset: Int

    public init(
        status: ReservationStatus? = nil,
        commissionID: String? = nil,
        limit: Int = 50,
        offset: Int = 0
    ) {
        self.status = status
        self.commissionID = commissionID
        self.limit = limit
        self.offset = offset
    }
}

public struct Page<T: Sendable>: Sendable {
    public let items: [T]
    public let total: Int64

    public init(items: [T], total: Int64) {
        self.items = items
        self.total = total
    }
}
