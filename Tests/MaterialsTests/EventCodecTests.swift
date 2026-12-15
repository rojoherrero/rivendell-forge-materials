import Foundation
import SwiftProtobuf
import Testing
@testable import MaterialsCore

@Suite("Material Event Codec")
struct EventCodecTests {
    @Test func encodesAllSixOutboundEventsToValidProtobuf() throws {
        let now = Date(timeIntervalSince1970: 1_797_180_000)
        let meta = EventMeta(
            eventID: UUID(),
            occurredAt: now,
            producer: "rivendell-forge-materials",
            correlationID: "corr-123",
            causationID: "cause-456"
        )
        let matID = UUID()
        let resID = UUID()
        let mat = Material(
            id: matID,
            code: "mithril_ingot",
            name: "Mithril Ingot",
            category: .metal,
            unit: .ingot,
            rarity: .legendary,
            availableQty: 12,
            reservedQty: 0,
            lowStockThreshold: 5,
            notes: "",
            createdAt: now,
            updatedAt: now
        )
        let items = [ReservationItem(materialID: matID, quantity: 3)]

        let createdEvent = OutboundMaterialEvent.created(meta: meta, material: mat)
        let createdPB = try Forge_Materials_V1_MaterialCreated(serializedBytes: try MaterialEventCodec.encode(createdEvent))
        #expect(createdPB.metadata.eventID == meta.eventID.uuidString.lowercased())
        #expect(createdPB.metadata.eventType == "forge.materials.v1.created")
        #expect(createdPB.metadata.correlationID == "corr-123")
        #expect(createdPB.metadata.causationID == "cause-456")
        #expect(createdPB.code == "mithril_ingot")
        #expect(createdPB.category == .metal)
        #expect(createdPB.unit == .ingot)
        #expect(createdPB.rarity == .legendary)

        let adjustedEvent = OutboundMaterialEvent.stockAdjusted(
            meta: meta,
            materialID: matID,
            code: "mithril_ingot",
            movementType: .restock,
            deltaAvailable: 5,
            availableAfter: 17,
            reason: "shipment"
        )
        let adjustedPB = try Forge_Materials_V1_MaterialStockAdjusted(serializedBytes: try MaterialEventCodec.encode(adjustedEvent))
        #expect(adjustedPB.movementType == "restock")
        #expect(adjustedPB.deltaAvailable == 5)
        #expect(adjustedPB.availableAfter == 17)
        #expect(adjustedEvent.meta == meta)

        let reservedEvent = OutboundMaterialEvent.reserved(
            meta: meta,
            reservationID: resID,
            reservationKey: "k-1",
            commissionID: "comm-1",
            items: items
        )
        let reservedPB = try Forge_Materials_V1_MaterialsReserved(serializedBytes: try MaterialEventCodec.encode(reservedEvent))
        #expect(reservedPB.reservationKey == "k-1")
        #expect(reservedPB.items.count == 1)
        #expect(reservedPB.items[0].quantity == 3)

        let releasedEvent = OutboundMaterialEvent.released(
            meta: meta,
            reservationID: resID,
            commissionID: "comm-1",
            items: items,
            reason: "reservation_expired",
            expired: true
        )
        let releasedPB = try Forge_Materials_V1_MaterialsReleased(serializedBytes: try MaterialEventCodec.encode(releasedEvent))
        #expect(releasedPB.expired)
        #expect(releasedPB.reason == "reservation_expired")

        let consumedEvent = OutboundMaterialEvent.consumed(
            meta: meta,
            reservationID: resID,
            commissionID: "comm-1",
            items: items,
            reason: "forged"
        )
        let consumedPB = try Forge_Materials_V1_MaterialsConsumed(serializedBytes: try MaterialEventCodec.encode(consumedEvent))
        #expect(consumedPB.commissionID == "comm-1")
        #expect(consumedPB.reason == "forged")

        let lowStockEvent = OutboundMaterialEvent.lowStockDetected(
            meta: meta,
            materialID: matID,
            code: "mithril_ingot",
            name: "Mithril Ingot",
            availableQuantity: 2,
            lowStockThreshold: 5
        )
        let lowStockPB = try Forge_Materials_V1_LowStockDetected(serializedBytes: try MaterialEventCodec.encode(lowStockEvent))
        #expect(lowStockPB.availableQuantity == 2)
        #expect(lowStockPB.lowStockThreshold == 5)
    }

    @Test func mapsAllCategoryUnitRarityAndStatusEnums() {
        #expect(MaterialCategory.allCases.map(MaterialEventCodec.toProtoCategory) == [.metal, .wood, .gem, .reagent])
        #expect(MaterialUnit.allCases.map(MaterialEventCodec.toProtoUnit) == [.ingot, .bar, .plank, .gram, .shard])
        #expect(MaterialRarity.allCases.map(MaterialEventCodec.toProtoRarity) == [.common, .rare, .legendary])
        #expect(ReservationStatus.allCases.map(MaterialEventCodec.toProtoStatus) == [.reserved, .consumed, .released, .expired])
    }
}
