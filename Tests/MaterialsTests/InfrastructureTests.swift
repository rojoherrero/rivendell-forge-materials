import Foundation
import Logging
import ServiceLifecycle
import Testing
@testable import MaterialsCore

@Suite("Logging, Postgres Config, Sweeper & Domain Infrastructure")
struct InfrastructureTests {
    @Test func postgresConfigParserHandlesValidTLSAndInvalidURLs() throws {
        let cfg = try PostgresConfigParser.parse(
            databaseURL: "postgres://mat:secret@db.local:5439/forge_db?sslmode=disable",
            maxConnections: 16
        )
        #expect(cfg.host == "db.local")
        #expect(cfg.port == 5439)
        #expect(cfg.username == "mat")
        #expect(cfg.password == "secret")
        #expect(cfg.database == "forge_db")
        #expect(cfg.options.maximumConnections == 16)

        let defaultCfg = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/forge")
        #expect(defaultCfg.port == 5432)
        #expect(defaultCfg.username == "materials_user")

        _ = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/forge?sslmode=prefer")
        _ = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/forge?sslmode=require")
        _ = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/forge", sslModeOverride: "verify-full")

        #expect(throws: DomainError.self) {
            _ = try PostgresConfigParser.parse(databaseURL: "not a url")
        }
        #expect(throws: DomainError.self) {
            _ = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/")
        }
        #expect(throws: DomainError.self) {
            _ = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/forge?sslmode=bogus")
        }
    }

    @Test func dailyFileSinkAndJSONLogHandlerRollOverAndEmitJSONL() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("materials-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let clock = FakeClock(Date(timeIntervalSince1970: 1_797_206_390)) // 2026-12-13T23:59:50Z
        let sink = try DailyFileSink(dir: tmpDir.path, prefix: "materials", now: { clock.now() })
        defer { sink.close() }

        var handler = JSONDailyLogHandler(label: "materials.test", fileSink: sink, level: .info)
        handler[metadataKey: "service"] = "materials"
        #expect(handler[metadataKey: "service"] == "materials")
        handler.log(
            event: LogEvent(
                level: .info,
                message: "day1 event",
                metadata: ["request_id": "req-1"],
                source: "Tests",
                file: #file,
                function: #function,
                line: #line
            )
        )

        clock.advance(seconds: 20) // 2026-12-14T00:00:10Z
        sink.write(Data("{\"msg\":\"day2\"}\n".utf8))
        sink.close()

        let day1 = try String(contentsOf: tmpDir.appendingPathComponent("materials-2026-12-13.log"), encoding: .utf8)
        let day2 = try String(contentsOf: tmpDir.appendingPathComponent("materials-2026-12-14.log"), encoding: .utf8)
        #expect(day1.contains("\"msg\":\"day1 event\""))
        #expect(day1.contains("\"service\":\"materials\""))
        #expect(day1.contains("\"request_id\":\"req-1\""))
        #expect(day2 == "{\"msg\":\"day2\"}\n")

        // Exercise default clock closure + ForgeLogging.bootstrap
        let bootDir = tmpDir.appendingPathComponent("boot")
        let bootSink = try ForgeLogging.bootstrap(logDir: bootDir.path, level: .debug)
        #expect(bootSink != nil)
        let bootLogger = Logger(label: "materials.bootstrap.test")
        bootLogger.info("bootstrapped log entry")
        bootSink?.close()
    }

    @Test func reservationSweeperExpiresOverdueHandlesErrorsAndStopsGracefully() async throws {
        let uow = InMemoryMaterialsUoW()
        let clock = FakeClock()
        let service = MaterialsService(uow: uow, clock: clock)
        let steward = makeClaims(roles: [.steward])

        let mat = try await service.createMaterial(
            caller: steward,
            input: CreateMaterialInput(code: "silver", name: "Silver", category: .metal, unit: .ingot, rarity: .common, initialQty: 10, lowStockThreshold: 1),
            correlationID: "s1"
        )
        let res = try await service.reserveMaterials(
            caller: steward,
            reservationKey: "sweep-1",
            commissionID: "comm-sweep",
            items: [ReservationItem(materialID: mat.id, quantity: 3)],
            ttlSeconds: 10,
            reason: "temp",
            correlationID: "s2"
        )
        clock.advance(seconds: 15)

        let sweeper = ReservationSweeper(service: service, interval: .milliseconds(25))
        let group = ServiceGroup(services: [sweeper], logger: .init(label: "test.sweeper"))
        let task = Task { try await group.run() }

        try await Task.sleep(for: .milliseconds(60))
        uow.setForcedError(DomainError.unavailable("transient db blip"))
        try await Task.sleep(for: .milliseconds(40))
        await group.triggerGracefulShutdown()
        try await task.value

        uow.setForcedError(nil)
        let fetched = try await service.getReservation(caller: steward, id: res.reservation.id, key: nil)
        #expect(fetched.status == .expired)
    }

    @Test func domainErrorDescriptionsAndSystemClock() {
        let id = UUID()
        let errors: [DomainError] = [
            .validation("v"),
            .unauthorized("u"),
            .forbidden("f"),
            .notFound("n"),
            .conflict("c"),
            .insufficientStock(materialID: id, requested: 5, available: 2),
            .invalidReservationState("s"),
            .unavailable("x"),
            .internalError("i"),
        ]
        for err in errors {
            #expect(!err.description.isEmpty)
        }
        #expect(errors[5].description.contains("requested 5, available 2"))
        #expect(SystemClock().now().timeIntervalSince1970 > 0)
    }
}
