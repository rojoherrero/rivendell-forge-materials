import Foundation
import Testing
@testable import MaterialsCore

@Suite("Config Env & Secret File Precedence")
struct ConfigEnvTests {
    @Test func fourLayerPrecedence() throws {
        let overlay = """
            server:
              port: 8183
            database:
              host: overlay-db
              max_connections: 25
            nats:
              url: nats://overlay:4222
            logging:
              dir: /overlay/logs
              level: warn
            """
        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/etc/forge/overlay.yaml": overlay,
            "/secrets/db_pass": "from-file-db-pass\n",
        ]
        let env: [String: String] = [
            "CONFIG_FILE": "/etc/forge/overlay.yaml",
            "PORT": "9083",
            "GRPC_PORT": "9193",
            "DATABASE_HOST": "env-db",
            "DATABASE_PORT": "5433",
            "DATABASE_NAME": "env_forge",
            "DATABASE_USER": "env_user",
            "DATABASE_SSL_MODE": "require",
            "DATABASE_MAX_CONNECTIONS": "40",
            "DATABASE_PASSWORD": "from-env-db-pass",
            "DATABASE_PASSWORD_FILE": "/secrets/db_pass",
            "NATS_URL": "nats://env:4222",
            "MATERIALS_STREAM_NAME": "ENV_MATERIALS",
            "IDENTITY_JWKS_URL": "https://id.env/jwks.json",
            "JWT_ISSUER": "env-iss",
            "JWT_AUDIENCE": "env-aud",
            "JWKS_CACHE_TTL": "2m",
            "JWKS_MIN_REFRESH_INTERVAL": "15s",
            "JWKS_HTTP_TIMEOUT": "3s",
            "JWT_LEEWAY": "45s",
            "SEED_DEFAULT_MATERIALS": "yes",
            "RESERVATION_SWEEP_INTERVAL": "10s",
            "RESERVATION_DEFAULT_TTL": "30m",
            "LOG_DIR": "/env/logs",
            "LOG_LEVEL": "debug",
            "OTEL_SERVICE_NAME": "materials-env-svc",
            "OTEL_EXPORTER_OTLP_ENDPOINT": "https://otel.env:4318",
            "OTEL_TRACES_SAMPLER": "parentbased_traceidratio",
            "OTEL_TRACES_SAMPLER_ARG": "0.25",
        ]

        let cfg = try Config.load(options: ConfigTestFixtures.makeOptions(env: env, files: files))
        #expect(cfg.server.port == 9083)
        #expect(cfg.server.grpcPort == 9193)
        #expect(cfg.database.host == "env-db")
        #expect(cfg.database.port == 5433)
        #expect(cfg.database.name == "env_forge")
        #expect(cfg.database.user == "env_user")
        #expect(cfg.database.sslMode == "require")
        #expect(cfg.database.maxConnections == 40)

        let pg = try PostgresConfigParser.parse(databaseURL: cfg.database.url, maxConnections: cfg.database.maxConnections)
        #expect(pg.password == "from-file-db-pass")
        #expect(pg.options.maximumConnections == 40)

        #expect(cfg.nats.url == "nats://env:4222")
        #expect(cfg.nats.streamName == "ENV_MATERIALS")
        #expect(cfg.auth.jwksURL == "https://id.env/jwks.json")
        #expect(cfg.auth.issuer == "env-iss")
        #expect(cfg.auth.audience == "env-aud")
        #expect(cfg.auth.jwksCacheTTL == 120)
        #expect(cfg.auth.jwksMinRefreshInterval == 15)
        #expect(cfg.auth.jwksHTTPTimeout == 3)
        #expect(cfg.auth.jwtLeeway == 45)
        #expect(cfg.materials.seedDefaultMaterials)
        #expect(cfg.materials.reservationSweepInterval == 10)
        #expect(cfg.materials.reservationDefaultTTL == 1800)
        #expect(cfg.logging.logDir == "/env/logs")
        #expect(try cfg.logging.logLevel() == .debug)
        #expect(cfg.observability.serviceName == "materials-env-svc")
        #expect(cfg.observability.otlpEndpoint == "https://otel.env:4318")
        #expect(cfg.observability.sampler == "parentbased_traceidratio")
        #expect(cfg.observability.samplerArg == 0.25)
    }

    @Test func explicitDatabaseURLWinsAndPreservesMaxConnections() throws {
        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/secrets/db_pass": "ignored-when-url-set",
        ]
        let explicit = "postgres://test_u:test_p@127.0.0.1:5433/test_db?sslmode=disable"
        let cfg = try Config.load(
            options: ConfigTestFixtures.makeOptions(
                env: ["DATABASE_URL": explicit, "DATABASE_PASSWORD_FILE": "/secrets/db_pass", "SEED_DEFAULT_MATERIALS": "false"],
                files: files
            )
        )
        #expect(cfg.database.url == explicit)
        #expect(cfg.database.maxConnections == 10)
        #expect(!cfg.materials.seedDefaultMaterials)
    }

    @Test func envAndSecretFileParseErrors() throws {
        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/secrets/empty": "  \n\t ",
        ]

        let cases: [[String: String]] = [
            ["PORT": "abc", "DATABASE_PASSWORD": "s"],
            ["GRPC_PORT": "bad", "DATABASE_PASSWORD": "s"],
            ["DATABASE_PORT": "bad", "DATABASE_PASSWORD": "s"],
            ["DATABASE_MAX_CONNECTIONS": "nope", "DATABASE_PASSWORD": "s"],
            ["JWKS_CACHE_TTL": "5d", "DATABASE_PASSWORD": "s"],
            ["JWKS_MIN_REFRESH_INTERVAL": "-5s", "DATABASE_PASSWORD": "s"],
            ["JWKS_HTTP_TIMEOUT": "bad", "DATABASE_PASSWORD": "s"],
            ["JWT_LEEWAY": "10x", "DATABASE_PASSWORD": "s"],
            ["SEED_DEFAULT_MATERIALS": "maybe", "DATABASE_PASSWORD": "s"],
            ["RESERVATION_SWEEP_INTERVAL": "bad", "DATABASE_PASSWORD": "s"],
            ["RESERVATION_DEFAULT_TTL": "-1m", "DATABASE_PASSWORD": "s"],
            ["OTEL_TRACES_SAMPLER_ARG": "not-a-float", "DATABASE_PASSWORD": "s"],
            ["OTEL_TRACES_SAMPLER_ARG": "nan", "DATABASE_PASSWORD": "s"],
            ["DATABASE_PASSWORD_FILE": "/secrets/missing"],
            ["DATABASE_PASSWORD_FILE": "/secrets/empty"],
        ]

        for env in cases {
            #expect(throws: ConfigError.self) {
                _ = try Config.load(options: ConfigTestFixtures.makeOptions(env: env, files: files))
            }
        }
    }
}
