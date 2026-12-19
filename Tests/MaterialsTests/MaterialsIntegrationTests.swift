import Crypto
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Hummingbird
import HummingbirdTesting
import Logging
import PostgresNIO
import Testing
@testable import MaterialsCore

private func makeTestJWT(privKey: Curve25519.Signing.PrivateKey, roles: [String]) throws -> String {
    let header = JwksTokenVerifier.base64URLEncode(Data("{\"alg\":\"EdDSA\",\"typ\":\"JWT\",\"kid\":\"it-key\"}".utf8))
    let sub = UUID().uuidString.lowercased()
    let exp = Int64(Date().timeIntervalSince1970) + 900
    let rolesJSON = roles.map { "\"\($0)\"" }.joined(separator: ",")
    let payloadJSON = """
        {"iss":"rivendell-forge-identity","aud":["rivendell-forge"],"sub":"\(sub)","email":"elrond@rivendell.elf","roles":[\(rolesJSON)],"exp":\(exp)}
        """
    let payload = JwksTokenVerifier.base64URLEncode(Data(payloadJSON.utf8))
    let sig = try privKey.signature(for: Data("\(header).\(payload)".utf8))
    return "\(header).\(payload).\(JwksTokenVerifier.base64URLEncode(sig))"
}

@Test func materialsIntegrationPostgresNatsHTTPAndGRPC() async throws {
    guard ProcessInfo.processInfo.environment["RUN_INTEGRATION_TESTS"] == "1" else {
        return
    }

    let cfg = try Config.load()
    let logger = Logger(label: "materials.integration")
    let pgConfig = try PostgresConfigParser.parse(
        databaseURL: cfg.database.url,
        maxConnections: cfg.database.maxConnections
    )
    let pgClient = PostgresClient(configuration: pgConfig)
    let pgTask = Task { await pgClient.run() }
    defer { pgTask.cancel() }

    try await PostgresMigrations.run(client: pgClient, logger: logger)

    // 1. Verify Postgres schema isolation: materials_user must NOT query identity.identities.
    var isolationDenied = false
    do {
        _ = try await pgClient.query("SELECT 1 FROM identity.identities LIMIT 1", logger: logger)
    } catch {
        isolationDenied = true
    }
    #expect(isolationDenied, "materials_user must be denied access to identity schema")

    // Clean tables for deterministic test run
    _ = try await pgClient.query(
        "TRUNCATE TABLE outbox_events, stock_movements, reservation_items, reservations, materials RESTART IDENTITY CASCADE",
        logger: logger
    )

    let natsPublisher = try await NatsJetStreamPublisher.connect(url: cfg.nats.url, streamName: cfg.nats.streamName)
    defer {
        Task { await natsPublisher.close() }
    }

    let privKey = Curve25519.Signing.PrivateKey()
    let pubB64 = JwksTokenVerifier.base64URLEncode(privKey.publicKey.rawRepresentation)
    let verifier = try JwksTokenVerifier(
        expectedIssuer: cfg.auth.issuer,
        expectedAudience: cfg.auth.audience,
        staticKeys: [(kid: "it-key", publicKeyBase64URL: pubB64)]
    )
    let stewardToken = try makeTestJWT(privKey: privKey, roles: ["steward"])
    let patronToken = try makeTestJWT(privKey: privKey, roles: ["patron"])

    let wakeup = OutboxWakeup()
    let uow = PostgresUnitOfWork(client: pgClient, wakeup: wakeup, logger: logger)
    let service = MaterialsService(uow: uow)
    let relay = OutboxRelay(client: pgClient, publisher: natsPublisher, wakeup: wakeup, logger: logger)

    struct AlwaysReady: ReadinessChecker {
        func checkReady() async throws {}
    }

    // 2. REST create + adjust + RBAC check via HummingbirdTesting
    let router = MaterialsHTTP.buildRouter(service: service, verifier: verifier, readiness: AlwaysReady(), logger: logger)
    let app = Application(router: router)

    let createdIDString: String = try await app.test(.router) { client in
        // Patron forbidden from creating
        try await client.execute(
            uri: "/v1/materials",
            method: .post,
            headers: [
                .authorization: "Bearer \(patronToken)",
                .contentType: "application/json",
            ],
            body: ByteBuffer(string: #"{"code":"mithril_it","name":"Mithril","category":"metal","unit":"ingot","rarity":"legendary","initial_qty":10,"low_stock_threshold":3}"#)
        ) { res in
            #expect(res.status == .forbidden)
        }

        // Steward creates material
        return try await client.execute(
            uri: "/v1/materials",
            method: .post,
            headers: [
                .authorization: "Bearer \(stewardToken)",
                .contentType: "application/json",
            ],
            body: ByteBuffer(string: #"{"code":"mithril_it","name":"Mithril Ingot","category":"metal","unit":"ingot","rarity":"legendary","initial_qty":10,"low_stock_threshold":3}"#)
        ) { res -> String in
            #expect(res.status == .created)
            let data = Data(buffer: res.body)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let id = obj?["id"] as? String ?? ""
            #expect(!id.isEmpty)
            return id
        }
    }

    // 3. Internal gRPC roundtrip via live grpc-swift-2 server + generated client
    let grpcPort = 19093
    let grpcProvider = MaterialsGRPCProvider(service: service, verifier: verifier, logger: logger)
    let grpcServer = GRPCServer(
        transport: .http2NIOPosix(address: .ipv4(host: "127.0.0.1", port: grpcPort), transportSecurity: .plaintext),
        services: [grpcProvider]
    )
    let serverTask = Task { try await grpcServer.serve() }
    defer {
        grpcServer.beginGracefulShutdown()
        serverTask.cancel()
    }
    try await Task.sleep(for: .milliseconds(150))

    try await withGRPCClient(
        transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: grpcPort), transportSecurity: .plaintext)
    ) { grpcClient in
        let materialsClient = Forge_Materials_V1_MaterialsService.Client(wrapping: grpcClient)
        var md = Metadata()
        md.addString("Bearer \(stewardToken)", forKey: "authorization")
        md.addString("grpc-it-corr-1", forKey: "x-request-id")

        // CheckAvailability
        var checkReq = Forge_Materials_V1_CheckAvailabilityRequest()
        var qtyItem = Forge_Materials_V1_MaterialQuantity()
        qtyItem.materialID = createdIDString
        qtyItem.quantity = 4
        checkReq.items = [qtyItem]

        let checkResp = try await materialsClient.checkAvailability(request: ClientRequest(message: checkReq, metadata: md))
        #expect(checkResp.allSufficient)

        // ReserveMaterials
        var reserveReq = Forge_Materials_V1_ReserveMaterialsRequest()
        reserveReq.reservationKey = "it-comm-1"
        reserveReq.commissionID = "comm-1"
        reserveReq.items = [qtyItem]
        reserveReq.ttlSeconds = 120
        reserveReq.reason = "Forge Anduril"

        let reserveResp = try await materialsClient.reserveMaterials(request: ClientRequest(message: reserveReq, metadata: md))
        #expect(!reserveResp.alreadyExisted)
        #expect(reserveResp.reservation.status == .reserved)

        // Idempotent retry
        let reserveDup = try await materialsClient.reserveMaterials(request: ClientRequest(message: reserveReq, metadata: md))
        #expect(reserveDup.alreadyExisted)
        #expect(reserveDup.reservation.reservationID == reserveResp.reservation.reservationID)

        // ConsumeReservation
        var consumeReq = Forge_Materials_V1_ConsumeReservationRequest()
        consumeReq.reservationID = reserveResp.reservation.reservationID
        consumeReq.reason = "Forging completed"
        let consumeResp = try await materialsClient.consumeReservation(request: ClientRequest(message: consumeReq, metadata: md))
        #expect(consumeResp.reservation.status == .consumed)
    }

    // 4. Flush OutboxRelay to NATS JetStream FORGE_MATERIALS and confirm 0 unpublished rows remain
    let processed = try await relay.processBatch()
    #expect(processed >= 3)

    let unpublishedRows = try await pgClient.query(
        "SELECT COUNT(*) FROM outbox_events WHERE published_at IS NULL",
        logger: logger
    )
    var unpublished: Int64 = -1
    for try await c in unpublishedRows.decode(Int64.self, context: .default) {
        unpublished = c
    }
    #expect(unpublished == 0)

    // Deterministic teardown before pgClient closes
    _ = try await pgClient.query(
        "TRUNCATE TABLE outbox_events, stock_movements, reservation_items, reservations, materials RESTART IDENTITY CASCADE",
        logger: logger
    )
}
