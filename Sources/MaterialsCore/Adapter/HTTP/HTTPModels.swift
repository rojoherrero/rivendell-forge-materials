import Foundation

// MARK: - HTTP DTOs (aligned with openapi/materials-v1.yaml)

struct HealthDTO: Encodable {
    let status: String
}

struct ErrorDTO: Encodable {
    let code: String
    let message: String
    let request_id: String
}

struct MaterialDTO: Encodable {
    let id: String
    let code: String
    let name: String
    let category: MaterialCategory
    let unit: MaterialUnit
    let rarity: MaterialRarity
    let available_qty: Int64
    let reserved_qty: Int64
    let low_stock_threshold: Int64
    let low_stock: Bool
    let notes: String
    let created_at: String
    let updated_at: String

    init(_ m: Material) {
        self.id = m.id.uuidString.lowercased()
        self.code = m.code
        self.name = m.name
        self.category = m.category
        self.unit = m.unit
        self.rarity = m.rarity
        self.available_qty = m.availableQty
        self.reserved_qty = m.reservedQty
        self.low_stock_threshold = m.lowStockThreshold
        self.low_stock = m.isLowStock
        self.notes = m.notes
        self.created_at = ISO8601DateFormatter.utcFractional.string(from: m.createdAt)
        self.updated_at = ISO8601DateFormatter.utcFractional.string(from: m.updatedAt)
    }
}

struct MaterialListDTO: Encodable {
    let items: [MaterialDTO]
    let total: Int64
}

struct CreateMaterialDTO: Decodable {
    let code: String
    let name: String
    let category: MaterialCategory
    let unit: MaterialUnit
    let rarity: MaterialRarity
    let initial_qty: Int64?
    let low_stock_threshold: Int64?
    let notes: String?
}

struct UpdateMaterialDTO: Decodable {
    let name: String?
    let rarity: MaterialRarity?
    let low_stock_threshold: Int64?
    let notes: String?
}

struct AdjustStockDTO: Decodable {
    let movement_type: MovementType
    let delta: Int64
    let reason: String
}

struct StockMovementDTO: Encodable {
    let id: Int64
    let material_id: String
    let movement_type: MovementType
    let delta_available: Int64
    let delta_reserved: Int64
    let reservation_id: String?
    let actor_id: String?
    let reason: String
    let created_at: String

    init(_ m: StockMovement) {
        self.id = m.id
        self.material_id = m.materialID.uuidString.lowercased()
        self.movement_type = m.movementType
        self.delta_available = m.deltaAvailable
        self.delta_reserved = m.deltaReserved
        self.reservation_id = m.reservationID?.uuidString.lowercased()
        self.actor_id = m.actorID?.uuidString.lowercased()
        self.reason = m.reason
        self.created_at = ISO8601DateFormatter.utcFractional.string(from: m.createdAt)
    }
}

struct StockMovementListDTO: Encodable {
    let items: [StockMovementDTO]
    let total: Int64
}

struct ReservationItemDTO: Encodable {
    let material_id: String
    let quantity: Int64

    init(_ item: ReservationItem) {
        self.material_id = item.materialID.uuidString.lowercased()
        self.quantity = item.quantity
    }
}

struct ReservationDTO: Encodable {
    let id: String
    let reservation_key: String
    let commission_id: String
    let status: ReservationStatus
    let items: [ReservationItemDTO]
    let expires_at: String?
    let reason: String
    let created_by: String?
    let created_at: String
    let updated_at: String
    let resolved_at: String?

    init(_ r: Reservation) {
        self.id = r.id.uuidString.lowercased()
        self.reservation_key = r.reservationKey
        self.commission_id = r.commissionID
        self.status = r.status
        self.items = r.items.map(ReservationItemDTO.init)
        self.expires_at = r.expiresAt.map { ISO8601DateFormatter.utcFractional.string(from: $0) }
        self.reason = r.reason
        self.created_by = r.createdBy?.uuidString.lowercased()
        self.created_at = ISO8601DateFormatter.utcFractional.string(from: r.createdAt)
        self.updated_at = ISO8601DateFormatter.utcFractional.string(from: r.updatedAt)
        self.resolved_at = r.resolvedAt.map { ISO8601DateFormatter.utcFractional.string(from: $0) }
    }
}

struct ReservationListDTO: Encodable {
    let items: [ReservationDTO]
    let total: Int64
}
