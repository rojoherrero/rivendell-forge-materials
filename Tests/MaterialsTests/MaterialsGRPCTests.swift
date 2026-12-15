import Foundation
import GRPCCore
import Logging
import ServiceLifecycle
import Testing
@testable import MaterialsCore

@Suite("Materials gRPC Adapter")
struct MaterialsGRPCTests {
    private func makeContext(method: String = "CheckAvailability") -> ServerContext {
        ServerContext(
            descriptor: MethodDescriptor(
                fullyQualifiedService: "forge.materials.v1.MaterialsService",
                method: method
            ),
            remotePeer: "in-process:1",
            localPeer: "in-process:0",
            cancellation: ServerContext.RPCCancellationHandle()
        )
    }

    private func makeProvider(
        forcedError: (any Error & Sendable)? = nil
    ) -> (MaterialsGRPCProvider, MaterialsService, InMemoryMaterialsUoW) {
        let uow = InMemoryMaterialsUoW()
        uow.setForcedError(forcedError)
        let service = MaterialsService(uow: uow, clock: FakeClock())
        let verifier = StaticTokenVerifier([
            "smith-tok": makeClaims(email: "smith@rivendell.elf", roles: [.smith]),
            "patron-tok": makeClaims(email: "patron@rivendell.elf", roles: [.patron]),
        ])
        let provider = MaterialsGRPCProvider(service: service, verifier: verifier)
        return (provider, service, uow)
    }

    private func authMetadata(token: String = "smith-tok", requestID: String? = "grpc-req-1") -> Metadata {
        var md = Metadata()
        md.addString("Bearer \(token)", forKey: "authorization")
        if let requestID {
            md.addString(requestID, forKey: "x-request-id")
        }
        return md
    }

    @Test func checkReserveGetConsumeAndReleaseRoundtrip() async throws {
        let (provider, service, _) = makeProvider()
        let steward = makeClaims(roles: [.steward])
        let mat = try await service.createMaterial(
            caller: steward,
            input: CreateMaterialInput(
                code: "star_iron",
                name: "Star Iron",
                category: .metal,
                unit: .bar,
                rarity: .rare,
                initialQty: 10,
                lowStockThreshold: 2
            ),
            correlationID: "seed"
        )

        var item = Forge_Materials_V1_MaterialQuantity()
        item.materialID = mat.id.uuidString.lowercased()
        item.quantity = 4

        var checkReq = Forge_Materials_V1_CheckAvailabilityRequest()
        checkReq.items = [item]
        let checkResp = try await provider.checkAvailability(
            request: ServerRequest(metadata: authMetadata(requestID: nil), message: checkReq),
            context: makeContext(method: "CheckAvailability")
        )
        #expect(try checkResp.message.allSufficient)

        // Reserve -> Get by ID -> Get by Key -> Consume
        var reserveReq = Forge_Materials_V1_ReserveMaterialsRequest()
        reserveReq.reservationKey = "grpc-k-1"
        reserveReq.commissionID = "comm-1"
        reserveReq.items = [item]
        reserveReq.ttlSeconds = 120
        reserveReq.reason = "Forge sword"
        let reserveResp = try await provider.reserveMaterials(
            request: ServerRequest(metadata: authMetadata(), message: reserveReq),
            context: makeContext(method: "ReserveMaterials")
        )
        #expect(try !reserveResp.message.alreadyExisted)
        let resID = try reserveResp.message.reservation.reservationID

        var getByID = Forge_Materials_V1_GetReservationRequest()
        getByID.reservationID = resID
        let gotByID = try await provider.getReservation(
            request: ServerRequest(metadata: authMetadata(), message: getByID),
            context: makeContext(method: "GetReservation")
        )
        #expect(try gotByID.message.reservation.reservationKey == "grpc-k-1")

        var getByKey = Forge_Materials_V1_GetReservationRequest()
        getByKey.reservationKey = "grpc-k-1"
        let gotByKey = try await provider.getReservation(
            request: ServerRequest(metadata: authMetadata(), message: getByKey),
            context: makeContext(method: "GetReservation")
        )
        #expect(try gotByKey.message.reservation.reservationID == resID)

        var consumeReq = Forge_Materials_V1_ConsumeReservationRequest()
        consumeReq.reservationID = resID
        consumeReq.reason = "Forging complete"
        let consumeResp = try await provider.consumeReservation(
            request: ServerRequest(metadata: authMetadata(), message: consumeReq),
            context: makeContext(method: "ConsumeReservation")
        )
        #expect(try consumeResp.message.reservation.status == .consumed)
        #expect(try consumeResp.message.reservation.hasResolvedAt)

        // Second reservation -> Release
        var reserve2 = Forge_Materials_V1_ReserveMaterialsRequest()
        reserve2.reservationKey = "grpc-k-2"
        reserve2.commissionID = "comm-2"
        reserve2.items = [item]
        let reserve2Resp = try await provider.reserveMaterials(
            request: ServerRequest(metadata: authMetadata(), message: reserve2),
            context: makeContext(method: "ReserveMaterials")
        )
        var releaseReq = Forge_Materials_V1_ReleaseReservationRequest()
        releaseReq.reservationID = try reserve2Resp.message.reservation.reservationID
        releaseReq.reason = "Cancelled"
        let releaseResp = try await provider.releaseReservation(
            request: ServerRequest(metadata: authMetadata(), message: releaseReq),
            context: makeContext(method: "ReleaseReservation")
        )
        #expect(try releaseResp.message.reservation.status == .released)
    }

    @Test func authValidationAndErrorMapping() async throws {
        let (provider, _, _) = makeProvider()

        // Missing authorization metadata -> UNAUTHENTICATED
        do {
            _ = try await provider.checkAvailability(
                request: ServerRequest(metadata: Metadata(), message: Forge_Materials_V1_CheckAvailabilityRequest()),
                context: makeContext()
            )
            Issue.record("expected unauthenticated error")
        } catch let err as RPCError {
            #expect(err.code == .unauthenticated)
        }

        // Invalid token -> UNAUTHENTICATED
        do {
            _ = try await provider.checkAvailability(
                request: ServerRequest(metadata: authMetadata(token: "bad-tok"), message: Forge_Materials_V1_CheckAvailabilityRequest()),
                context: makeContext()
            )
            Issue.record("expected unauthenticated error")
        } catch let err as RPCError {
            #expect(err.code == .unauthenticated)
        }

        // Patron role -> PERMISSION_DENIED
        do {
            var badItem = Forge_Materials_V1_MaterialQuantity()
            badItem.materialID = UUID().uuidString.lowercased()
            badItem.quantity = 1
            var req = Forge_Materials_V1_CheckAvailabilityRequest()
            req.items = [badItem]
            _ = try await provider.checkAvailability(
                request: ServerRequest(metadata: authMetadata(token: "patron-tok"), message: req),
                context: makeContext()
            )
            Issue.record("expected permissionDenied error")
        } catch let err as RPCError {
            #expect(err.code == .permissionDenied)
        }

        // Invalid material_id UUID -> INVALID_ARGUMENT
        do {
            var badItem = Forge_Materials_V1_MaterialQuantity()
            badItem.materialID = "not-a-uuid"
            badItem.quantity = 1
            var req = Forge_Materials_V1_CheckAvailabilityRequest()
            req.items = [badItem]
            _ = try await provider.checkAvailability(
                request: ServerRequest(metadata: authMetadata(), message: req),
                context: makeContext()
            )
            Issue.record("expected invalidArgument error")
        } catch let err as RPCError {
            #expect(err.code == .invalidArgument)
        }

        // Invalid reservation_id UUID on consume / release / get -> INVALID_ARGUMENT
        var badConsume = Forge_Materials_V1_ConsumeReservationRequest()
        badConsume.reservationID = "bad"
        await #expect(throws: RPCError.self) {
            _ = try await provider.consumeReservation(
                request: ServerRequest(metadata: authMetadata(), message: badConsume),
                context: makeContext(method: "ConsumeReservation")
            )
        }
        var badRelease = Forge_Materials_V1_ReleaseReservationRequest()
        badRelease.reservationID = "bad"
        await #expect(throws: RPCError.self) {
            _ = try await provider.releaseReservation(
                request: ServerRequest(metadata: authMetadata(), message: badRelease),
                context: makeContext(method: "ReleaseReservation")
            )
        }
        var badGet = Forge_Materials_V1_GetReservationRequest()
        badGet.reservationID = "bad"
        await #expect(throws: RPCError.self) {
            _ = try await provider.getReservation(
                request: ServerRequest(metadata: authMetadata(), message: badGet),
                context: makeContext(method: "GetReservation")
            )
        }

        // Direct mapper verification for every DomainError -> RPCError.Code
        let logger = Logger(label: "test.grpc")
        let cases: [(DomainError, RPCError.Code)] = [
            (.validation("bad"), .invalidArgument),
            (.unauthorized("no"), .unauthenticated),
            (.forbidden("denied"), .permissionDenied),
            (.notFound("missing"), .notFound),
            (.conflict("exists"), .alreadyExists),
            (.insufficientStock(materialID: UUID(), requested: 5, available: 1), .failedPrecondition),
            (.invalidReservationState("consumed"), .failedPrecondition),
            (.unavailable("down"), .unavailable),
            (.internalError("boom"), .internalError),
        ]
        for (domainErr, expectedCode) in cases {
            let mapped = GRPCMappers.mapRPCError(domainErr, logger: logger)
            #expect(mapped.code == expectedCode)
        }
    }

    @Test func grpcServerServiceStartsAndStopsGracefully() async throws {
        let (provider, _, _) = makeProvider()
        let serverService = MaterialsGRPCServerService(host: "127.0.0.1", port: 19094, provider: provider)
        let group = ServiceGroup(services: [serverService], logger: Logger(label: "test.grpc.lifecycle"))
        let runTask = Task { try await group.run() }

        try await Task.sleep(for: .milliseconds(60))
        await group.triggerGracefulShutdown()
        try await runTask.value
    }
}
