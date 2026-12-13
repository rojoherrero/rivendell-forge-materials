import Foundation

public struct EventMeta: Sendable, Equatable {
    public let eventID: UUID
    public let occurredAt: Date
    public let producer: String
    public let correlationID: String
    public let causationID: String

    public init(
        eventID: UUID = UUID(),
        occurredAt: Date = Date(),
        producer: String = "rivendell-forge-materials",
        correlationID: String = "",
        causationID: String = ""
    ) {
        self.eventID = eventID
        self.occurredAt = occurredAt
        self.producer = producer
        self.correlationID = correlationID
        self.causationID = causationID
    }
}

public enum OutboundMaterialEvent: Sendable, Equatable {
    case created(
        meta: EventMeta,
        material: Material
    )
    case stockAdjusted(
        meta: EventMeta,
        materialID: UUID,
        code: String,
        movementType: MovementType,
        deltaAvailable: Int64,
        availableAfter: Int64,
        reason: String
    )
    case reserved(
        meta: EventMeta,
        reservationID: UUID,
        reservationKey: String,
        commissionID: String,
        items: [ReservationItem]
    )
    case released(
        meta: EventMeta,
        reservationID: UUID,
        commissionID: String,
        items: [ReservationItem],
        reason: String,
        expired: Bool
    )
    case consumed(
        meta: EventMeta,
        reservationID: UUID,
        commissionID: String,
        items: [ReservationItem],
        reason: String
    )
    case lowStockDetected(
        meta: EventMeta,
        materialID: UUID,
        code: String,
        name: String,
        availableQuantity: Int64,
        lowStockThreshold: Int64
    )

    public var subject: String {
        switch self {
        case .created: return "forge.materials.v1.created"
        case .stockAdjusted: return "forge.materials.v1.stock_adjusted"
        case .reserved: return "forge.materials.v1.reserved"
        case .released: return "forge.materials.v1.released"
        case .consumed: return "forge.materials.v1.consumed"
        case .lowStockDetected: return "forge.materials.v1.low_stock_detected"
        }
    }

    public var meta: EventMeta {
        switch self {
        case .created(let meta, _),
            .stockAdjusted(let meta, _, _, _, _, _, _),
            .reserved(let meta, _, _, _, _),
            .released(let meta, _, _, _, _, _),
            .consumed(let meta, _, _, _, _),
            .lowStockDetected(let meta, _, _, _, _, _):
            return meta
        }
    }
}
