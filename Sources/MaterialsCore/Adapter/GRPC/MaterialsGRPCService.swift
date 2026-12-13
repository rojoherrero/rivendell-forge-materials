import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import ServiceLifecycle
import SwiftProtobuf

/// Internal gRPC server implementation for `forge.materials.v1.MaterialsService`.
@available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
public struct MaterialsGRPCProvider: Forge_Materials_V1_MaterialsService.ServiceProtocol {
    private let service: MaterialsService
    private let verifier: any TokenVerifier
    private let logger: Logger

    public init(
        service: MaterialsService,
        verifier: any TokenVerifier,
        logger: Logger = Logger(label: "materials.grpc")
    ) {
        self.service = service
        self.verifier = verifier
        self.logger = logger
    }

    public func checkAvailability(
        request: ServerRequest<Forge_Materials_V1_CheckAvailabilityRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_CheckAvailabilityResponse> {
        let (claims, reqID) = try await authenticate(metadata: request.metadata)
        do {
            let items = try parseItems(request.message.items)
            let results = try await service.checkAvailability(caller: claims, items: items)
            var resp = Forge_Materials_V1_CheckAvailabilityResponse()
            resp.allSufficient = results.allSatisfy(\.sufficient)
            resp.items = results.map { r in
                var item = Forge_Materials_V1_MaterialAvailabilityItem()
                item.materialID = r.materialID.uuidString.lowercased()
                item.requestedQuantity = r.requestedQuantity
                item.availableQuantity = r.availableQuantity
                item.sufficient = r.sufficient
                item.found = r.found
                return item
            }
            logger.info("grpc CheckAvailability", metadata: ["all_sufficient": "\(resp.allSufficient)", "request_id": "\(reqID)"])
            return ServerResponse(message: resp)
        } catch let err as DomainError {
            throw mapRPCError(err)
        }
    }

    public func reserveMaterials(
        request: ServerRequest<Forge_Materials_V1_ReserveMaterialsRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_ReserveMaterialsResponse> {
        let (claims, reqID) = try await authenticate(metadata: request.metadata)
        do {
            let msg = request.message
            let items = try parseItems(msg.items)
            let ttl: Int64? = msg.ttlSeconds > 0 ? msg.ttlSeconds : nil
            let output = try await service.reserveMaterials(
                caller: claims,
                reservationKey: msg.reservationKey,
                commissionID: msg.commissionID,
                items: items,
                ttlSeconds: ttl,
                reason: msg.reason,
                correlationID: reqID
            )
            var resp = Forge_Materials_V1_ReserveMaterialsResponse()
            resp.reservation = toProtoReservation(output.reservation)
            resp.alreadyExisted = output.alreadyExisted
            logger.info(
                "grpc ReserveMaterials",
                metadata: [
                    "reservation_id": "\(output.reservation.id)",
                    "already_existed": "\(output.alreadyExisted)",
                    "request_id": "\(reqID)",
                ]
            )
            return ServerResponse(message: resp)
        } catch let err as DomainError {
            throw mapRPCError(err)
        }
    }

    public func consumeReservation(
        request: ServerRequest<Forge_Materials_V1_ConsumeReservationRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_ConsumeReservationResponse> {
        let (claims, reqID) = try await authenticate(metadata: request.metadata)
        do {
            guard let id = UUID(uuidString: request.message.reservationID) else {
                throw RPCError(code: .invalidArgument, message: "invalid reservation_id UUID")
            }
            let updated = try await service.consumeReservation(
                caller: claims,
                reservationID: id,
                reason: request.message.reason,
                correlationID: reqID
            )
            var resp = Forge_Materials_V1_ConsumeReservationResponse()
            resp.reservation = toProtoReservation(updated)
            logger.info("grpc ConsumeReservation", metadata: ["reservation_id": "\(updated.id)", "request_id": "\(reqID)"])
            return ServerResponse(message: resp)
        } catch let err as DomainError {
            throw mapRPCError(err)
        }
    }

    public func releaseReservation(
        request: ServerRequest<Forge_Materials_V1_ReleaseReservationRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_ReleaseReservationResponse> {
        let (claims, reqID) = try await authenticate(metadata: request.metadata)
        do {
            guard let id = UUID(uuidString: request.message.reservationID) else {
                throw RPCError(code: .invalidArgument, message: "invalid reservation_id UUID")
            }
            let updated = try await service.releaseReservation(
                caller: claims,
                reservationID: id,
                reason: request.message.reason,
                correlationID: reqID
            )
            var resp = Forge_Materials_V1_ReleaseReservationResponse()
            resp.reservation = toProtoReservation(updated)
            logger.info("grpc ReleaseReservation", metadata: ["reservation_id": "\(updated.id)", "request_id": "\(reqID)"])
            return ServerResponse(message: resp)
        } catch let err as DomainError {
            throw mapRPCError(err)
        }
    }

    public func getReservation(
        request: ServerRequest<Forge_Materials_V1_GetReservationRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_GetReservationResponse> {
        let (claims, _) = try await authenticate(metadata: request.metadata)
        do {
            let msg = request.message
            let id: UUID?
            if !msg.reservationID.isEmpty {
                guard let parsed = UUID(uuidString: msg.reservationID) else {
                    throw RPCError(code: .invalidArgument, message: "invalid reservation_id UUID")
                }
                id = parsed
            } else {
                id = nil
            }
            let key: String? = msg.reservationKey.isEmpty ? nil : msg.reservationKey
            let found = try await service.getReservation(caller: claims, id: id, key: key)
            var resp = Forge_Materials_V1_GetReservationResponse()
            resp.reservation = toProtoReservation(found)
            return ServerResponse(message: resp)
        } catch let err as DomainError {
            throw mapRPCError(err)
        }
    }

    // MARK: - Helpers

    private func authenticate(metadata: Metadata) async throws -> (Claims, String) {
        let reqID = metadata[stringValues: "x-request-id"].first(where: { !$0.isEmpty })
            ?? UUID().uuidString.lowercased()

        guard let authz = metadata[stringValues: "authorization"].first(where: { !$0.isEmpty }),
              authz.hasPrefix("Bearer ")
        else {
            throw RPCError(code: .unauthenticated, message: "missing bearer authorization metadata")
        }
        let token = String(authz.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let claims = try await verifier.verify(token: token)
            return (claims, reqID)
        } catch let err as DomainError {
            throw mapRPCError(err)
        }
    }

    private func parseItems(_ pbItems: [Forge_Materials_V1_MaterialQuantity]) throws -> [ReservationItem] {
        try pbItems.map { item in
            guard let id = UUID(uuidString: item.materialID) else {
                throw DomainError.validation("invalid material_id UUID: \(item.materialID)")
            }
            return ReservationItem(materialID: id, quantity: item.quantity)
        }
    }

    private func toProtoReservation(_ r: Reservation) -> Forge_Materials_V1_Reservation {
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

    private func mapRPCError(_ error: DomainError) -> RPCError {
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

/// `ServiceLifecycle.Service` wrapper for the `grpc-swift-2` HTTP/2 server.
@available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
public struct MaterialsGRPCServerService: Service, Sendable {
    private let host: String
    private let port: Int
    private let provider: MaterialsGRPCProvider
    private let logger: Logger

    public init(
        host: String = "0.0.0.0",
        port: Int,
        provider: MaterialsGRPCProvider,
        logger: Logger = Logger(label: "materials.grpc.server")
    ) {
        self.host = host
        self.port = port
        self.provider = provider
        self.logger = logger
    }

    public func run() async throws {
        let server = GRPCServer(
            transport: .http2NIOPosix(
                address: .ipv4(host: host, port: port),
                transportSecurity: .plaintext
            ),
            services: [provider]
        )
        logger.info("grpc server listening", metadata: ["addr": "\(host):\(port)"])
        try await withGracefulShutdownHandler {
            try await server.serve()
        } onGracefulShutdown: {
            server.beginGracefulShutdown()
        }
        logger.info("grpc server stopped gracefully")
    }
}
