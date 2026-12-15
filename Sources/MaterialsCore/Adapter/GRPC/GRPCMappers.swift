import Foundation
import GRPCCore
import Logging
import SwiftProtobuf

@available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
enum GRPCMappers {
    static func parseItems(_ pbItems: [Forge_Materials_V1_MaterialQuantity]) throws -> [ReservationItem] {
        try pbItems.map { item in
            guard let id = UUID(uuidString: item.materialID) else {
                throw DomainError.validation("invalid material_id UUID: \(item.materialID)")
            }
            return ReservationItem(materialID: id, quantity: item.quantity)
        }
    }

    static func parseRequiredUUID(_ raw: String, field: String) throws -> UUID {
        guard let id = UUID(uuidString: raw) else {
            throw RPCError(code: .invalidArgument, message: "invalid \(field) UUID")
        }
        return id
    }

    static func parseOptionalUUID(_ raw: String, field: String) throws -> UUID? {
        guard !raw.isEmpty else { return nil }
        return try parseRequiredUUID(raw, field: field)
    }

    static func toProtoAvailability(_ r: MaterialAvailabilityResult) -> Forge_Materials_V1_MaterialAvailabilityItem {
        var item = Forge_Materials_V1_MaterialAvailabilityItem()
        item.materialID = r.materialID.uuidString.lowercased()
        item.requestedQuantity = r.requestedQuantity
        item.availableQuantity = r.availableQuantity
        item.sufficient = r.sufficient
        item.found = r.found
        return item
    }

    static func toProtoReservation(_ r: Reservation) -> Forge_Materials_V1_Reservation {
        var pb = Forge_Materials_V1_Reservation()
        pb.reservationID = r.id.uuidString.lowercased()
        pb.reservationKey = r.reservationKey
        pb.commissionID = r.commissionID
        pb.status = MaterialEventCodec.toProtoStatus(r.status)
        pb.items = r.items.map(MaterialEventCodec.toProtoQuantity)
        if let exp = r.expiresAt {
            pb.expiresAt = Google_Protobuf_Timestamp(date: exp)
        }
        pb.reason = r.reason
        pb.createdAt = Google_Protobuf_Timestamp(date: r.createdAt)
        pb.updatedAt = Google_Protobuf_Timestamp(date: r.updatedAt)
        if let resolved = r.resolvedAt {
            pb.resolvedAt = Google_Protobuf_Timestamp(date: resolved)
        }
        return pb
    }

    static func mapRPCError(_ error: DomainError, logger: Logger) -> RPCError {
        switch error {
        case .validation(let msg):
            return RPCError(code: .invalidArgument, message: msg)
        case .unauthorized(let msg):
            return RPCError(code: .unauthenticated, message: msg)
        case .forbidden(let msg):
            return RPCError(code: .permissionDenied, message: msg)
        case .notFound(let msg):
            return RPCError(code: .notFound, message: msg)
        case .conflict(let msg):
            return RPCError(code: .alreadyExists, message: msg)
        case .insufficientStock, .invalidReservationState:
            return RPCError(code: .failedPrecondition, message: error.description)
        case .unavailable(let msg):
            return RPCError(code: .unavailable, message: msg)
        case .internalError(let msg):
            logger.error("internal grpc error", metadata: ["error": "\(msg)"])
            return RPCError(code: .internalError, message: "internal server error")
        }
    }
}
