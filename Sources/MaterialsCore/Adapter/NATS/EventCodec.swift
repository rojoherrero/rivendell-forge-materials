import Foundation
import SwiftProtobuf

public enum MaterialEventCodec {
    public static func encode(_ event: OutboundMaterialEvent) throws -> Data {
        switch event {
        case .created(let meta, let mat):
            var pb = Forge_Materials_V1_MaterialCreated()
            pb.metadata = toProtoMeta(meta, eventType: event.subject)
            pb.materialID = mat.id.uuidString.lowercased()
            pb.code = mat.code
            pb.name = mat.name
            pb.category = toProtoCategory(mat.category)
            pb.unit = toProtoUnit(mat.unit)
            pb.rarity = toProtoRarity(mat.rarity)
            pb.initialQuantity = mat.availableQty
            pb.lowStockThreshold = mat.lowStockThreshold
            return try pb.serializedData()

        case .stockAdjusted(let meta, let materialID, let code, let movementType, let delta, let after, let reason):
            var pb = Forge_Materials_V1_MaterialStockAdjusted()
            pb.metadata = toProtoMeta(meta, eventType: event.subject)
            pb.materialID = materialID.uuidString.lowercased()
            pb.code = code
            pb.movementType = movementType.rawValue
            pb.deltaAvailable = delta
            pb.availableAfter = after
            pb.reason = reason
            return try pb.serializedData()

        case .reserved(let meta, let reservationID, let reservationKey, let commissionID, let items):
            var pb = Forge_Materials_V1_MaterialsReserved()
            pb.metadata = toProtoMeta(meta, eventType: event.subject)
            pb.reservationID = reservationID.uuidString.lowercased()
            pb.reservationKey = reservationKey
            pb.commissionID = commissionID
            pb.items = items.map(toProtoQuantity)
            return try pb.serializedData()

        case .released(let meta, let reservationID, let commissionID, let items, let reason, let expired):
            var pb = Forge_Materials_V1_MaterialsReleased()
            pb.metadata = toProtoMeta(meta, eventType: event.subject)
            pb.reservationID = reservationID.uuidString.lowercased()
            pb.commissionID = commissionID
            pb.items = items.map(toProtoQuantity)
            pb.reason = reason
            pb.expired = expired
            return try pb.serializedData()

        case .consumed(let meta, let reservationID, let commissionID, let items, let reason):
            var pb = Forge_Materials_V1_MaterialsConsumed()
            pb.metadata = toProtoMeta(meta, eventType: event.subject)
            pb.reservationID = reservationID.uuidString.lowercased()
            pb.commissionID = commissionID
            pb.items = items.map(toProtoQuantity)
            pb.reason = reason
            return try pb.serializedData()

        case .lowStockDetected(let meta, let materialID, let code, let name, let avail, let threshold):
            var pb = Forge_Materials_V1_LowStockDetected()
            pb.metadata = toProtoMeta(meta, eventType: event.subject)
            pb.materialID = materialID.uuidString.lowercased()
            pb.code = code
            pb.name = name
            pb.availableQuantity = avail
            pb.lowStockThreshold = threshold
            return try pb.serializedData()
        }
    }

    public static func toProtoMeta(_ meta: EventMeta, eventType: String) -> Forge_Common_V1_EventMetadata {
        var pb = Forge_Common_V1_EventMetadata()
        pb.eventID = meta.eventID.uuidString.lowercased()
        pb.eventType = eventType
        pb.occurredAt = Google_Protobuf_Timestamp(date: meta.occurredAt)
        pb.producer = meta.producer
        pb.correlationID = meta.correlationID
        pb.causationID = meta.causationID
        return pb
    }

    public static func toProtoQuantity(_ item: ReservationItem) -> Forge_Materials_V1_MaterialQuantity {
        var pb = Forge_Materials_V1_MaterialQuantity()
        pb.materialID = item.materialID.uuidString.lowercased()
        pb.quantity = item.quantity
        return pb
    }

    public static func toProtoCategory(_ c: MaterialCategory) -> Forge_Materials_V1_MaterialCategory {
        switch c {
        case .metal: return .metal
        case .wood: return .wood
        case .gem: return .gem
        case .reagent: return .reagent
        }
    }

    public static func toProtoUnit(_ u: MaterialUnit) -> Forge_Materials_V1_MaterialUnit {
        switch u {
        case .ingot: return .ingot
        case .bar: return .bar
        case .plank: return .plank
        case .gram: return .gram
        case .shard: return .shard
        }
    }

    public static func toProtoRarity(_ r: MaterialRarity) -> Forge_Materials_V1_MaterialRarity {
        switch r {
        case .common: return .common
        case .rare: return .rare
        case .legendary: return .legendary
        }
    }

    public static func toProtoStatus(_ s: ReservationStatus) -> Forge_Materials_V1_ReservationStatus {
        switch s {
        case .reserved: return .reserved
        case .consumed: return .consumed
        case .released: return .released
        case .expired: return .expired
        }
    }
}
