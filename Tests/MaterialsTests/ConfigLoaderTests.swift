import Foundation
import Testing
@testable import MaterialsCore

enum ConfigTestFixtures {
    static func repoDefaultYAML() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = root.appendingPathComponent("config/default.yaml").path
        return try String(contentsOfFile: path, encoding: .utf8)
    }

    static func makeOptions(
        defaultPaths: [String] = ["/etc/forge/default.yaml"],
        env: [String: String] = [:],
        files: [String: String] = [:]
    ) -> ConfigLoadOptions {
        ConfigLoadOptions(
            defaultPaths: defaultPaths,
            getenv: { env[$0] },
            readFile: { path in
                guard let content = files[path] else {
                    throw ConfigError.notFound("missing \(path)")
                }
                return content
            }
        )
    }
}

@Suite("Config Loader & Strict YAML")
struct ConfigLoaderTests {
    @Test func loadRepoDefaultYAMLAndComposeOverlay() throws {
        let overlay = """
            server:
              port: 8083
              grpc_port: 9093
            database:
              host: postgres
              port: 5432
              name: rivendell_forge
              user: materials_user
              ssl_mode: disable
            nats:
              url: nats://nats:4222
            auth:
              jwks_url: http://identity:8081/.well-known/jwks.json
            materials:
              seed_default_materials: true
            logging:
              dir: /var/log/forge
            """

        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/etc/forge/config.yaml": overlay,
            "/run/secrets/db_password": "p@ss:/?#% word!\n",
        ]
        let env: [String: String] = [
            "CONFIG_FILE": "/etc/forge/config.yaml",
            "DATABASE_PASSWORD_FILE": "/run/secrets/db_password",
        ]

        let cfg = try Config.load(options: ConfigTestFixtures.makeOptions(env: env, files: files))
        #expect(cfg.server.port == 8083)
        #expect(cfg.server.grpcPort == 9093)
        #expect(cfg.database.host == "postgres")
        #expect(cfg.database.maxConnections == 10)
        #expect(cfg.database.url.contains("%40"))
        #expect(cfg.database.url.contains("sslmode=disable"))

        let parsedPg = try PostgresConfigParser.parse(
            databaseURL: cfg.database.url,
            maxConnections: cfg.database.maxConnections
        )
        #expect(parsedPg.host == "postgres")
        #expect(parsedPg.password == "p@ss:/?#% word!")
        #expect(parsedPg.options.maximumConnections == 10)

        #expect(cfg.nats.url == "nats://nats:4222")
        #expect(cfg.nats.streamName == "FORGE_MATERIALS")
        #expect(cfg.outbox.pollInterval == 0.25)
        #expect(cfg.outbox.batchSize == 50)
        #expect(cfg.outbox.publishTimeout == 5)
        #expect(cfg.outbox.baseBackoff == 1)
        #expect(cfg.outbox.maxBackoff == 30)
        #expect(cfg.auth.jwksURL == "http://identity:8081/.well-known/jwks.json")
        #expect(cfg.auth.issuer == "rivendell-forge-identity")
        #expect(cfg.auth.audience == "rivendell-forge")
        #expect(cfg.auth.jwksCacheTTL == 300)
        #expect(cfg.auth.jwksMinRefreshInterval == 10)
        #expect(cfg.auth.jwksHTTPTimeout == 5)
        #expect(cfg.auth.jwtLeeway == 30)
        #expect(cfg.materials.seedDefaultMaterials)
        #expect(cfg.materials.reservationSweepInterval == 5)
        #expect(cfg.materials.reservationDefaultTTL == 0)
        #expect(cfg.logging.logDir == "/var/log/forge")
        #expect(cfg.logging.level == "info")
        #expect(cfg.observability.serviceName == "rivendell-forge-materials")
        #expect(cfg.observability.otlpEndpoint == "")
        #expect(!cfg.observability.isEnabled)
        #expect(cfg.observability.sampler == "parentbased_always_on")
        #expect(cfg.observability.samplerArg == 1.0)
    }

    @Test func overlayAppliesAllSections() throws {
        let overlay = """
            server:
              port: 8183
              grpc_port: 9193
            database:
              host: pg-overlay
              port: 5433
              name: forge_ov
              user: mat_ov
              ssl_mode: require
              max_connections: 25
            nats:
              url: nats://overlay:4222
              stream_name: MAT_OV
            outbox:
              poll_interval: 500ms
              batch_size: 20
              publish_timeout: 8s
              base_backoff: 2s
              max_backoff: 45s
            auth:
              jwks_url: https://id.example/jwks.json
              issuer: ov-iss
              audience: ov-aud
              jwks_cache_ttl: 10m
              jwks_min_refresh_interval: 20s
              jwks_http_timeout: 4s
              jwt_leeway: 15s
            materials:
              seed_default_materials: true
              reservation_sweep_interval: 12s
              reservation_default_ttl: 15m
            logging:
              dir: /tmp/ov-logs
              level: warn
            observability:
              service_name: materials-overlay
              otlp_endpoint: http://jaeger.local:4318
              sampler: traceidratio
              sampler_arg: 0.5
            """
        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/etc/forge/overlay.yaml": overlay,
        ]
        let cfg = try Config.load(
            options: ConfigTestFixtures.makeOptions(
                env: ["CONFIG_FILE": "/etc/forge/overlay.yaml", "DATABASE_PASSWORD": "pw"],
                files: files
            )
        )
        #expect(cfg.server.port == 8183)
        #expect(cfg.server.grpcPort == 9193)
        #expect(cfg.database.maxConnections == 25)
        #expect(cfg.nats.streamName == "MAT_OV")
        #expect(cfg.outbox.batchSize == 20)
        #expect(cfg.outbox.maxBackoff == 45)
        #expect(cfg.auth.jwtLeeway == 15)
        #expect(cfg.materials.reservationDefaultTTL == 900)
        #expect(cfg.logging.level == "warn")
        #expect(cfg.observability.serviceName == "materials-overlay")
        #expect(cfg.observability.otlpEndpoint == "http://jaeger.local:4318")
        #expect(cfg.observability.isEnabled)
        #expect(cfg.observability.sampler == "traceidratio")
        #expect(cfg.observability.samplerArg == 0.5)
    }

    @Test func strictDiskLookupAndYAMLDecodingErrors() throws {
        // Missing default.yaml fails fast
        #expect(throws: ConfigError.self) {
            _ = try Config.load(
                options: ConfigTestFixtures.makeOptions(defaultPaths: ["/missing/a.yaml", "/missing/b.yaml"])
            )
        }

        // Non-NotFound read error fails fast immediately
        struct PermissionDenied: Error {}
        #expect(throws: ConfigError.self) {
            _ = try Config.load(
                options: ConfigLoadOptions(
                    defaultPaths: ["/etc/forge/default.yaml"],
                    getenv: { _ in nil },
                    readFile: { _ in throw PermissionDenied() }
                )
            )
        }

        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/etc/forge/typo-top.yaml": "servr:\n  port: 8083\n",
            "/etc/forge/typo-nested.yaml": "server:\n  prot: 8083\n",
            "/etc/forge/typo-otel.yaml": "observability:\n  unknown_key: true\n",
            "/etc/forge/secret-in-yaml.yaml": "database:\n  password: leaked\n",
            "/etc/forge/not-mapping.yaml": "- just\n- a-list\n",
            "/etc/forge/bad-section.yaml": "server: 8083\n",
            "/etc/forge/multi.yaml": "server:\n  port: 8083\n---\nserver:\n  port: 9090\n",
            "/etc/forge/bad-dur.yaml": "outbox:\n  poll_interval: nope\n",
            "/etc/forge/empty.yaml": "   \n# comment only\n",
        ]

        for overlay in [
            "/etc/forge/typo-top.yaml",
            "/etc/forge/typo-nested.yaml",
            "/etc/forge/typo-otel.yaml",
            "/etc/forge/secret-in-yaml.yaml",
            "/etc/forge/not-mapping.yaml",
            "/etc/forge/bad-section.yaml",
            "/etc/forge/multi.yaml",
            "/etc/forge/bad-dur.yaml",
            "/etc/forge/missing.yaml",
        ] {
            #expect(throws: ConfigError.self) {
                _ = try Config.load(
                    options: ConfigTestFixtures.makeOptions(
                        env: ["CONFIG_FILE": overlay, "DATABASE_PASSWORD": "pw"],
                        files: files
                    )
                )
            }
        }

        // Empty default.yaml rejected, empty overlay allowed
        #expect(throws: ConfigError.self) {
            _ = try Config.load(
                options: ConfigTestFixtures.makeOptions(
                    defaultPaths: ["/etc/forge/empty.yaml"],
                    env: ["DATABASE_PASSWORD": "pw"],
                    files: files
                )
            )
        }
        let ok = try Config.load(
            options: ConfigTestFixtures.makeOptions(
                env: ["CONFIG_FILE": "/etc/forge/empty.yaml", "DATABASE_PASSWORD": "pw"],
                files: files
            )
        )
        #expect(ok.server.port == 8083)
    }

    @Test func healthcheckPortSkipsSecretsAndValidatesInput() throws {
        let files: [String: String] = [
            "/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML(),
            "/etc/forge/overlay.yaml": "server:\n  port: 8883\n",
        ]

        let overlayPort = try Config.loadHealthcheckPort(
            options: ConfigTestFixtures.makeOptions(
                env: ["CONFIG_FILE": "/etc/forge/overlay.yaml"],
                files: files
            )
        )
        #expect(overlayPort == 8883)

        let envPort = try Config.loadHealthcheckPort(
            options: ConfigTestFixtures.makeOptions(
                env: ["CONFIG_FILE": "/etc/forge/overlay.yaml", "PORT": "9183"],
                files: files
            )
        )
        #expect(envPort == 9183)

        #expect(throws: ConfigError.self) {
            _ = try Config.loadHealthcheckPort(
                options: ConfigTestFixtures.makeOptions(defaultPaths: ["/missing.yaml"], files: files)
            )
        }
        #expect(throws: ConfigError.self) {
            _ = try Config.loadHealthcheckPort(
                options: ConfigTestFixtures.makeOptions(env: ["PORT": "abc"], files: files)
            )
        }
        #expect(throws: ConfigError.self) {
            _ = try Config.loadHealthcheckPort(
                options: ConfigTestFixtures.makeOptions(env: ["PORT": "0"], files: files)
            )
        }

        // Default disk lookup works from repo root
        let diskPort = try Config.loadHealthcheckPort()
        #expect(diskPort == 8083)
    }
}
