import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import ServiceLifecycle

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
        try await runAuthenticated(metadata: request.metadata) { claims, reqID in
            let items = try GRPCMappers.parseItems(request.message.items)
            let results = try await service.checkAvailability(caller: claims, items: items)
            var resp = Forge_Materials_V1_CheckAvailabilityResponse()
            resp.allSufficient = results.allSatisfy(\.sufficient)
            resp.items = results.map(GRPCMappers.toProtoAvailability)
            logger.info("grpc CheckAvailability", metadata: ["all_sufficient": "\(resp.allSufficient)", "request_id": "\(reqID)"])
            return ServerResponse(message: resp)
        }
    }

    public func reserveMaterials(
        request: ServerRequest<Forge_Materials_V1_ReserveMaterialsRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_ReserveMaterialsResponse> {
        try await runAuthenticated(metadata: request.metadata) { claims, reqID in
            let msg = request.message
            let items = try GRPCMappers.parseItems(msg.items)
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
            resp.reservation = GRPCMappers.toProtoReservation(output.reservation)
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
        }
    }

    public func consumeReservation(
        request: ServerRequest<Forge_Materials_V1_ConsumeReservationRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_ConsumeReservationResponse> {
        try await runAuthenticated(metadata: request.metadata) { claims, reqID in
            let id = try GRPCMappers.parseRequiredUUID(request.message.reservationID, field: "reservation_id")
            let updated = try await service.consumeReservation(
                caller: claims,
                reservationID: id,
                reason: request.message.reason,
                correlationID: reqID
            )
            var resp = Forge_Materials_V1_ConsumeReservationResponse()
            resp.reservation = GRPCMappers.toProtoReservation(updated)
            logger.info("grpc ConsumeReservation", metadata: ["reservation_id": "\(updated.id)", "request_id": "\(reqID)"])
            return ServerResponse(message: resp)
        }
    }

    public func releaseReservation(
        request: ServerRequest<Forge_Materials_V1_ReleaseReservationRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_ReleaseReservationResponse> {
        try await runAuthenticated(metadata: request.metadata) { claims, reqID in
            let id = try GRPCMappers.parseRequiredUUID(request.message.reservationID, field: "reservation_id")
            let updated = try await service.releaseReservation(
                caller: claims,
                reservationID: id,
                reason: request.message.reason,
                correlationID: reqID
            )
            var resp = Forge_Materials_V1_ReleaseReservationResponse()
            resp.reservation = GRPCMappers.toProtoReservation(updated)
            logger.info("grpc ReleaseReservation", metadata: ["reservation_id": "\(updated.id)", "request_id": "\(reqID)"])
            return ServerResponse(message: resp)
        }
    }

    public func getReservation(
        request: ServerRequest<Forge_Materials_V1_GetReservationRequest>,
        context _: ServerContext
    ) async throws -> ServerResponse<Forge_Materials_V1_GetReservationResponse> {
        try await runAuthenticated(metadata: request.metadata) { claims, _ in
            let msg = request.message
            let id = try GRPCMappers.parseOptionalUUID(msg.reservationID, field: "reservation_id")
            let key: String? = msg.reservationKey.isEmpty ? nil : msg.reservationKey
            let found = try await service.getReservation(caller: claims, id: id, key: key)
            var resp = Forge_Materials_V1_GetReservationResponse()
            resp.reservation = GRPCMappers.toProtoReservation(found)
            return ServerResponse(message: resp)
        }
    }

    // MARK: - Auth & Error Translation

    private func runAuthenticated<Response: Sendable>(
        metadata: Metadata,
        body: (Claims, String) async throws -> Response
    ) async throws -> Response {
        let (claims, reqID) = try await authenticate(metadata: metadata)
        do {
            return try await body(claims, reqID)
        } catch let err as DomainError {
            throw GRPCMappers.mapRPCError(err, logger: logger)
        }
    }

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
            throw GRPCMappers.mapRPCError(err, logger: logger)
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
            services: [provider],
            interceptors: [GRPCTracingInterceptor()]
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
