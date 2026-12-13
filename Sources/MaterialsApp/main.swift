import AsyncHTTPClient
import Foundation
import Hummingbird
import Logging
import MaterialsCore
import PostgresNIO
import ServiceLifecycle

struct DepsReadinessChecker: ReadinessChecker {
    let pgClient: PostgresClient
    let natsPublisher: NatsJetStreamPublisher
    let logger: Logger

    func checkReady() async throws {
        _ = try await pgClient.query("SELECT 1", logger: logger)
        let natsOK = await natsPublisher.isConnected()
        if !natsOK {
            throw DomainError.unavailable("nats jetstream unreachable")
        }
    }
}

func runHealthcheck(port: Int) async -> Int32 {
    let url = "http://127.0.0.1:\(port)/healthz"
    var req = HTTPClientRequest(url: url)
    req.method = .GET
    do {
        let resp = try await HTTPClient.shared.execute(req, timeout: .seconds(2))
        return resp.status == .ok ? 0 : 1
    } catch {
        return 1
    }
}

@main
struct MaterialsMain {
    static func main() async throws {
        let cfg = Config.fromEnv()

        if CommandLine.arguments.contains("--healthcheck") {
            let code = await runHealthcheck(port: cfg.port)
            Foundation.exit(code)
        }

        let logSink = try ForgeLogging.bootstrap(logDir: cfg.logDir)
        defer { logSink?.close() }
        let logger = Logger(label: "materials.main")

        let pgConfig = try PostgresConfigParser.parse(databaseURL: cfg.databaseURL)
        let pgClient = PostgresClient(configuration: pgConfig)
        let pgTask = Task { await pgClient.run() }

        do {
            try await PostgresMigrations.run(client: pgClient, logger: logger)
            logger.info("postgres connected and migrations applied")

            let natsPublisher = try await NatsJetStreamPublisher.connect(
                url: cfg.natsURL,
                streamName: cfg.materialsStreamName
            )
            logger.info("nats jetstream connected", metadata: ["stream": "\(cfg.materialsStreamName)"])

            let jwksVerifier = JwksTokenVerifier(
                jwksURL: cfg.identityJwksURL,
                expectedIssuer: cfg.jwtIssuer,
                expectedAudience: cfg.jwtAudience,
                cacheTTL: cfg.jwksCacheTTL,
                minRefreshInterval: cfg.jwksMinRefreshInterval
            )
            do {
                try await jwksVerifier.refresh(force: true)
                logger.info("initial JWKS fetched", metadata: ["url": "\(cfg.identityJwksURL)"])
            } catch {
                logger.warning("initial JWKS fetch failed; will retry on demand", metadata: ["error": "\(error)"])
            }

            let outboxWakeup = OutboxWakeup()
            let uow = PostgresUnitOfWork(client: pgClient, wakeup: outboxWakeup)
            let materialsService = MaterialsService(uow: uow)

            if cfg.seedDefaultMaterials {
                let seeded = try await materialsService.seedDefaultMaterialsIfEmpty()
                if seeded > 0 {
                    logger.info("seeded default materials catalog", metadata: ["count": "\(seeded)"])
                }
            }

            let readiness = DepsReadinessChecker(pgClient: pgClient, natsPublisher: natsPublisher, logger: logger)
            let router = MaterialsHTTP.buildRouter(
                service: materialsService,
                verifier: jwksVerifier,
                readiness: readiness
            )
            let httpApp = Application(
                router: router,
                configuration: .init(address: .hostname("0.0.0.0", port: cfg.port)),
                logger: Logger(label: "materials.http")
            )

            let grpcProvider = MaterialsGRPCProvider(service: materialsService, verifier: jwksVerifier)
            let grpcServer = MaterialsGRPCServerService(port: cfg.grpcPort, provider: grpcProvider)
            let outboxRelay = OutboxRelay(client: pgClient, publisher: natsPublisher, wakeup: outboxWakeup)
            let sweeper = ReservationSweeper(
                service: materialsService,
                interval: .seconds(cfg.reservationSweepIntervalSeconds)
            )

            let serviceGroup = ServiceGroup(
                services: [httpApp, grpcServer, outboxRelay, sweeper],
                gracefulShutdownSignals: [.sigterm, .sigint],
                logger: logger
            )
            try await serviceGroup.run()

            await natsPublisher.close()
            pgTask.cancel()
            await pgTask.value
            logger.info("materials service shut down cleanly")
        } catch {
            logger.error("materials service terminated with error", metadata: ["error": "\(error)"])
            pgTask.cancel()
            throw error
        }
    }
}
