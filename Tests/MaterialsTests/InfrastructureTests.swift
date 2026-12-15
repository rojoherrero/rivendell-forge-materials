import Foundation
import Logging
import ServiceLifecycle
import Testing
@testable import MaterialsCore

@Suite("Config, Logging, Sweeper & Domain Infrastructure")
struct InfrastructureTests {
    @Test func configFromEnvParsesDefaultsOverridesAndClamping() {
        let defaults = Config.fromEnv([:])
        #expect(defaults.port == 8083)
        #expect(defaults.grpcPort == 9093)
        #expect(defaults.materialsStreamName == "FORGE_MATERIALS")
        #expect(!defaults.seedDefaultMaterials)
        #expect(defaults.reservationSweepIntervalSeconds == 5)
        #expect(defaults.logDir == nil)

        let custom = Config.fromEnv([
            "PORT": "9000",
            "GRPC_PORT": "9999",
            "DATABASE_URL": "  postgres://u:p@db:5432/mydb  ",
            "NATS_URL": "nats://nats:4222",
            "IDENTITY_JWKS_URL": "http://id/.well-known/jwks.json",
            "JWT_ISSUER": "custom-iss",
            "JWT_AUDIENCE": "custom-aud",
            "JWKS_CACHE_TTL_SECS": "60",
            "JWKS_MIN_REFRESH_SECS": "3",
            "MATERIALS_STREAM_NAME": "CUSTOM_STREAM",
            "SEED_DEFAULT_MATERIALS": "TRUE",
            "RESERVATION_SWEEP_INTERVAL_SECS": "0",
            "LOG_DIR": "  /tmp/forge-logs  ",
        ])
        #expect(custom.port == 9000)
        #expect(custom.grpcPort == 9999)
        #expect(custom.databaseURL == "postgres://u:p@db:5432/mydb")
        #expect(custom.jwtIssuer == "custom-iss")
        #expect(custom.jwtAudience == "custom-aud")
        #expect(custom.jwksCacheTTL == 60)
        #expect(custom.jwksMinRefreshInterval == 3)
        #expect(custom.materialsStreamName == "CUSTOM_STREAM")
        #expect(custom.seedDefaultMaterials)
        #expect(custom.reservationSweepIntervalSeconds == 1)
        #expect(custom.logDir == "/tmp/forge-logs")

        let blankLogDir = Config.fromEnv(["LOG_DIR": "   ", "SEED_DEFAULT_MATERIALS": "yes"])
        #expect(blankLogDir.logDir == nil)
        #expect(blankLogDir.seedDefaultMaterials)
    }

    @Test func postgresConfigParserHandlesValidAndInvalidURLs() throws {
        let cfg = try PostgresConfigParser.parse(databaseURL: "postgres://mat:secret@db.local:5439/forge_db?sslmode=disable")
        #expect(cfg.host == "db.local")
        #expect(cfg.port == 5439)
        #expect(cfg.username == "mat")
        #expect(cfg.database == "forge_db")

        let defaultCfg = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/forge")
        #expect(defaultCfg.port == 5432)
        #expect(defaultCfg.username == "materials_user")

        #expect(throws: DomainError.self) {
            _ = try PostgresConfigParser.parse(databaseURL: "not a url")
        }
        #expect(throws: DomainError.self) {
            _ = try PostgresConfigParser.parse(databaseURL: "postgres://localhost/")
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
