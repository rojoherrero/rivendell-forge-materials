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
        if CommandLine.arguments.contains("--healthcheck") {
            let port: Int
            do {
                port = try Config.loadHealthcheckPort()
            } catch {
                FileHandle.standardError.write(Data("load healthcheck port: \(error)\n".utf8))
                Foundation.exit(1)
            }
            let code = await runHealthcheck(port: port)
            Foundation.exit(code)
        }

        let cfg: Config
        do {
            cfg = try Config.load()
        } catch {
            FileHandle.standardError.write(Data("load config: \(error)\n".utf8))
            Foundation.exit(1)
        }

        let logLevel = try cfg.logging.logLevel()
        let logSink: DailyFileSink? = try cfg.logging.logDir.map {
            try DailyFileSink(dir: $0, prefix: "materials")
        }
        defer { logSink?.close() }

        let otelBootstrap = try OTelBootstrap.bootstrapIfEnabled(
            config: cfg.observability,
            logLevel: logLevel,
            diagnosticFileSink: logSink
        )
        ForgeLogging.bootstrap(
            fileSink: logSink,
            level: logLevel,
            additionalHandlerFactory: otelBootstrap?.logHandlerFactory
        )

        let logger = Logger(label: "materials.main")
        logger.info("configuration loaded", metadata: ["config": "\(cfg)"])
        if otelBootstrap != nil {
            logger.info(
                "opentelemetry tracing and logging enabled",
                metadata: [
                    "service_name": "\(cfg.observability.serviceName)",
                    "traces_endpoint": "\(OTelBootstrap.tracesEndpointURL(from: cfg.observability.otlpEndpoint))",
                    "logs_endpoint": "\(OTelBootstrap.logsEndpointURL(from: cfg.observability.otlpEndpoint))",
                    "sampler": "\(cfg.observability.sampler)",
                ]
            )
        } else {
            logger.info("opentelemetry disabled (no-op tracer active, local JSONL logging only)")
        }

        let pgConfig = try PostgresConfigParser.parse(
            databaseURL: cfg.database.url,
            maxConnections: cfg.database.maxConnections
        )
        let pgClient = PostgresClient(configuration: pgConfig)
        let pgTask = Task { await pgClient.run() }

        do {
            try await PostgresMigrations.run(client: pgClient, logger: logger)
            logger.info(
                "postgres connected and migrations applied",
                metadata: ["max_connections": "\(pgConfig.options.maximumConnections)"]
            )

            let natsPublisher = try await NatsJetStreamPublisher.connect(
                url: cfg.nats.url,
                streamName: cfg.nats.streamName
            )
            logger.info("nats jetstream connected", metadata: ["stream": "\(cfg.nats.streamName)"])

            let jwksVerifier = JwksTokenVerifier(
                jwksURL: cfg.auth.jwksURL,
                expectedIssuer: cfg.auth.issuer,
                expectedAudience: cfg.auth.audience,
                cacheTTL: cfg.auth.jwksCacheTTL,
                minRefreshInterval: cfg.auth.jwksMinRefreshInterval,
                httpTimeout: cfg.auth.jwksHTTPTimeout,
                jwtLeeway: cfg.auth.jwtLeeway
            )
            do {
                try await jwksVerifier.refresh(force: true)
                logger.info("initial JWKS fetched", metadata: ["url": "\(cfg.auth.jwksURL)"])
            } catch {
                logger.warning("initial JWKS fetch failed; will retry on demand", metadata: ["error": "\(error)"])
            }

            let outboxWakeup = OutboxWakeup()
            let uow = PostgresUnitOfWork(client: pgClient, wakeup: outboxWakeup)
            let materialsService = MaterialsService(
                uow: uow,
                defaultReservationTTLSeconds: Int64(cfg.materials.reservationDefaultTTL.rounded())
            )

            if cfg.materials.seedDefaultMaterials {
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
                configuration: .init(address: .hostname("0.0.0.0", port: cfg.server.port)),
                logger: Logger(label: "materials.http")
            )

            let grpcProvider = MaterialsGRPCProvider(service: materialsService, verifier: jwksVerifier)
            let grpcServer = MaterialsGRPCServerService(port: cfg.server.grpcPort, provider: grpcProvider)
            let outboxRelay = OutboxRelay(
                client: pgClient,
                publisher: natsPublisher,
                wakeup: outboxWakeup,
                pollInterval: ConfigDuration.toSwiftDuration(cfg.outbox.pollInterval),
                batchSize: cfg.outbox.batchSize,
                publishTimeout: ConfigDuration.toSwiftDuration(cfg.outbox.publishTimeout),
                baseBackoffSeconds: cfg.outbox.baseBackoff,
                maxBackoffSeconds: cfg.outbox.maxBackoff
            )
            let sweeper = ReservationSweeper(
                service: materialsService,
                interval: ConfigDuration.toSwiftDuration(cfg.materials.reservationSweepInterval)
            )

            var services: [any Service] = [httpApp, grpcServer, outboxRelay, sweeper]
            if let otelBootstrap {
                services.append(contentsOf: otelBootstrap.services)
            }

            let serviceGroup = ServiceGroup(
                services: services,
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
