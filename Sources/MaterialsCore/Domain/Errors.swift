import Foundation

public enum DomainError: Error, Sendable, Equatable, CustomStringConvertible {
    case validation(String)
    case unauthorized(String)
    case forbidden(String)
    case notFound(String)
    case conflict(String)
    case insufficientStock(materialID: UUID, requested: Int64, available: Int64)
    case invalidReservationState(String)
    case unavailable(String)
    case internalError(String)

    public var description: String {
        switch self {
        case .validation(let msg): return msg
        case .unauthorized(let msg): return msg
        case .forbidden(let msg): return msg
        case .notFound(let msg): return msg
        case .conflict(let msg): return msg
        case .insufficientStock(let id, let req, let avail):
            return "insufficient stock for material \(id): requested \(req), available \(avail)"
        case .invalidReservationState(let msg): return msg
        case .unavailable(let msg): return msg
        case .internalError(let msg): return msg
        }
    }
}
