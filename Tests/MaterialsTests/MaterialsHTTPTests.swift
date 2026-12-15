import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing
@testable import MaterialsCore

@Suite("Materials HTTP Adapter")
struct MaterialsHTTPTests {
    private func makeApp(
        readinessError: (any Error & Sendable)? = nil,
        forcedUoWError: (any Error & Sendable)? = nil
    ) -> (Application<RouterResponder<MaterialsRequestContext>>, MaterialsService, InMemoryMaterialsUoW) {
        let uow = InMemoryMaterialsUoW()
        uow.setForcedError(forcedUoWError)
        let service = MaterialsService(uow: uow, clock: FakeClock())
        let verifier = StaticTokenVerifier([
            "steward-tok": makeClaims(email: "elrond@rivendell.elf", roles: [.steward]),
            "smith-tok": makeClaims(email: "celebrimbor@rivendell.elf", roles: [.smith]),
            "patron-tok": makeClaims(email: "aragorn@rivendell.elf", roles: [.patron]),
        ])
        let router = MaterialsHTTP.buildRouter(
            service: service,
            verifier: verifier,
            readiness: StubReadinessChecker(error: readinessError)
        )
        return (Application(router: router), service, uow)
    }

    @Test func healthAndReadyProbes() async throws {
        let (app, _, _) = makeApp()
        try await app.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { res in
                #expect(res.status == .ok)
                #expect(res.headers[HTTPField.Name("x-request-id")!] != nil)
            }
            try await client.execute(uri: "/readyz", method: .get) { res in
                #expect(res.status == .ok)
            }
        }

        let (unhealthyApp, _, _) = makeApp(readinessError: DomainError.unavailable("db down"))
        try await unhealthyApp.test(.router) { client in
            try await client.execute(uri: "/readyz", method: .get) { res in
                #expect(res.status == .serviceUnavailable)
            }
        }
    }

    @Test func authHeaderErrorsAndNotFoundRoutes() async throws {
        let (app, _, _) = makeApp()
        try await app.test(.router) { client in
            // Missing auth header -> 401
            try await client.execute(uri: "/v1/materials", method: .get) { res in
                #expect(res.status == .unauthorized)
            }
            // Empty bearer token -> 401
            try await client.execute(
                uri: "/v1/materials",
                method: .get,
                headers: [.authorization: "Bearer \t"]
            ) { res in
                #expect(res.status == .unauthorized)
            }
            // Invalid bearer token -> 401
            try await client.execute(
                uri: "/v1/materials",
                method: .get,
                headers: [.authorization: "Bearer bogus"]
            ) { res in
                #expect(res.status == .unauthorized)
            }
            // Unknown route -> Hummingbird HTTPError 404 formatted as JSON
            try await client.execute(uri: "/v1/does-not-exist", method: .get) { res in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test func catalogCreateListGetPatchAdjustAndMovementsRoundtrip() async throws {
        let (app, service, _) = makeApp()
        let steward = makeClaims(roles: [.steward])

        try await app.test(.router) { client in
            // Create material
            let createdID: String = try await client.execute(
                uri: "/v1/materials",
                method: .post,
                headers: [
                    .authorization: "Bearer steward-tok",
                    .contentType: "application/json",
                    HTTPField.Name("x-request-id")!: "req-http-1",
                ],
                body: ByteBuffer(string: #"{"code":"mithril_bar","name":"Mithril Bar","category":"metal","unit":"bar","rarity":"legendary","initial_qty":10,"low_stock_threshold":3}"#)
            ) { res in
                #expect(res.status == .created)
                #expect(res.headers[HTTPField.Name("x-request-id")!] == "req-http-1")
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                return obj?["id"] as? String ?? ""
            }
            #expect(!createdID.isEmpty)

            // Duplicate code -> 409 Conflict
            try await client.execute(
                uri: "/v1/materials",
                method: .post,
                headers: [.authorization: "Bearer steward-tok", .contentType: "application/json"],
                body: ByteBuffer(string: #"{"code":"mithril_bar","name":"Dup","category":"metal","unit":"bar","rarity":"legendary"}"#)
            ) { res in
                #expect(res.status == .conflict)
            }

            // List with valid filters (both low_stock=false and low_stock=1)
            try await client.execute(
                uri: "/v1/materials?category=metal&rarity=legendary&low_stock=false&limit=10&offset=0",
                method: .get,
                headers: [.authorization: "Bearer patron-tok"]
            ) { res in
                #expect(res.status == .ok)
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(obj?["total"] as? Int == 1)
            }
            try await client.execute(
                uri: "/v1/materials?low_stock=1",
                method: .get,
                headers: [.authorization: "Bearer patron-tok"]
            ) { res in
                #expect(res.status == .ok)
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(obj?["total"] as? Int == 0)
            }

            // Get by ID
            try await client.execute(
                uri: "/v1/materials/\(createdID)",
                method: .get,
                headers: [.authorization: "Bearer patron-tok"]
            ) { res in
                #expect(res.status == .ok)
            }

            // PATCH empty body -> 400
            try await client.execute(
                uri: "/v1/materials/\(createdID)",
                method: .patch,
                headers: [.authorization: "Bearer steward-tok", .contentType: "application/json"],
                body: ByteBuffer(string: "{}")
            ) { res in
                #expect(res.status == .badRequest)
            }

            // PATCH valid update
            try await client.execute(
                uri: "/v1/materials/\(createdID)",
                method: .patch,
                headers: [.authorization: "Bearer steward-tok", .contentType: "application/json"],
                body: ByteBuffer(string: #"{"name":"Refined Mithril Bar","notes":"Vault A"}"#)
            ) { res in
                #expect(res.status == .ok)
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(obj?["name"] as? String == "Refined Mithril Bar")
            }

            // Adjust stock (restock + insufficient stock 409)
            try await client.execute(
                uri: "/v1/materials/\(createdID)/adjustments",
                method: .post,
                headers: [.authorization: "Bearer steward-tok", .contentType: "application/json"],
                body: ByteBuffer(string: #"{"movement_type":"restock","delta":5,"reason":"Delivery"}"#)
            ) { res in
                #expect(res.status == .ok)
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(obj?["available_qty"] as? Int == 15)
            }
            try await client.execute(
                uri: "/v1/materials/\(createdID)/adjustments",
                method: .post,
                headers: [.authorization: "Bearer steward-tok", .contentType: "application/json"],
                body: ByteBuffer(string: #"{"movement_type":"adjustment","delta":-99,"reason":"Too low"}"#)
            ) { res in
                #expect(res.status == .conflict)
            }

            // List movements (smith ok, patron 403)
            try await client.execute(
                uri: "/v1/materials/\(createdID)/movements?limit=10&offset=0",
                method: .get,
                headers: [.authorization: "Bearer smith-tok"]
            ) { res in
                #expect(res.status == .ok)
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(obj?["total"] as? Int == 2)
            }
            try await client.execute(
                uri: "/v1/materials/\(createdID)/movements",
                method: .get,
                headers: [.authorization: "Bearer patron-tok"]
            ) { res in
                #expect(res.status == .forbidden)
            }

            // Create & consume reservation via service and list via HTTP with filters
            let matUUID = try #require(UUID(uuidString: createdID))
            let createdRes = try await service.reserveMaterials(
                caller: steward,
                reservationKey: "http-res-1",
                commissionID: "comm-http-1",
                items: [ReservationItem(materialID: matUUID, quantity: 2)],
                ttlSeconds: 120,
                reason: "For sword",
                correlationID: "r1"
            )
            _ = try await service.consumeReservation(
                caller: steward,
                reservationID: createdRes.reservation.id,
                reason: "Forged",
                correlationID: "r2"
            )
            try await client.execute(
                uri: "/v1/materials/reservations?status=consumed&commission_id=comm-http-1&limit=10&offset=0",
                method: .get,
                headers: [.authorization: "Bearer smith-tok"]
            ) { res in
                #expect(res.status == .ok)
                let obj = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(obj?["total"] as? Int == 1)
            }
        }
    }

    @Test func queryValidationBadUUIDsMalformedJSONAndServerErrors() async throws {
        let (app, _, _) = makeApp()
        try await app.test(.router) { client in
            for badQuery in [
                "/v1/materials?category=invalid",
                "/v1/materials?rarity=mythic",
                "/v1/materials?low_stock=maybe",
                "/v1/materials?limit=abc",
                "/v1/materials?offset=xyz",
                "/v1/materials/reservations?status=unknown",
                "/v1/materials/not-a-uuid",
                "/v1/materials/not-a-uuid/movements",
            ] {
                try await client.execute(
                    uri: badQuery,
                    method: .get,
                    headers: [.authorization: "Bearer smith-tok"]
                ) { res in
                    #expect(res.status == .badRequest, "Expected 400 for \(badQuery)")
                }
            }

            // Malformed JSON -> 400
            try await client.execute(
                uri: "/v1/materials",
                method: .post,
                headers: [.authorization: "Bearer steward-tok", .contentType: "application/json"],
                body: ByteBuffer(string: "{not-json")
            ) { res in
                #expect(res.status == .badRequest)
            }

            // Unknown material UUID -> 404
            try await client.execute(
                uri: "/v1/materials/\(UUID().uuidString.lowercased())",
                method: .get,
                headers: [.authorization: "Bearer smith-tok"]
            ) { res in
                #expect(res.status == .notFound)
            }
        }

        // DomainError.unavailable -> 503, DomainError.internalError -> 500, unexpected error -> 500
        let (unavailApp, _, _) = makeApp(forcedUoWError: DomainError.unavailable("db busy"))
        try await unavailApp.test(.router) { client in
            try await client.execute(uri: "/v1/materials", method: .get, headers: [.authorization: "Bearer smith-tok"]) { res in
                #expect(res.status == .serviceUnavailable)
            }
        }

        let (internalErrApp, _, _) = makeApp(forcedUoWError: DomainError.internalError("corrupt row"))
        try await internalErrApp.test(.router) { client in
            try await client.execute(uri: "/v1/materials", method: .get, headers: [.authorization: "Bearer smith-tok"]) { res in
                #expect(res.status == .internalServerError)
            }
        }

        struct UnexpectedBoom: Error, Sendable {}
        let (boomApp, _, _) = makeApp(forcedUoWError: UnexpectedBoom())
        try await boomApp.test(.router) { client in
            try await client.execute(uri: "/v1/materials", method: .get, headers: [.authorization: "Bearer smith-tok"]) { res in
                #expect(res.status == .internalServerError)
            }
        }
    }
}
