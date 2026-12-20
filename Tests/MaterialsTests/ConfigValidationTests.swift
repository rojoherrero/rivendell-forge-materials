import Foundation
import Testing
@testable import MaterialsCore

@Suite("Config Validation & Fail-Fast Rules")
struct ConfigValidationTests {
    @Test func validationBoundsAndMissingSecretsFailFast() throws {
        let defaultYAML = try ConfigTestFixtures.repoDefaultYAML()

        let cases: [(name: String, overlay: String, env: [String: String])] = [
            // Server
            ("zero port", "", ["PORT": "0", "DATABASE_PASSWORD": "s"]),
            ("out of range grpc_port", "", ["GRPC_PORT": "70000", "DATABASE_PASSWORD": "s"]),
            ("duplicate port and grpc_port", "", ["PORT": "9093", "GRPC_PORT": "9093", "DATABASE_PASSWORD": "s"]),
            // Database
            ("zero max_connections", "", ["DATABASE_MAX_CONNECTIONS": "0", "DATABASE_PASSWORD": "s"]),
            ("invalid DATABASE_URL scheme", "", ["DATABASE_URL": "mysql://u:p@localhost:3306/db"]),
            ("invalid sslmode in DATABASE_URL", "", ["DATABASE_URL": "postgres://u:p@localhost:5432/db?sslmode=bogus"]),
            ("empty database.host", "database:\n  host: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("zero database.port", "database:\n  port: 0\n", ["DATABASE_PASSWORD": "s"]),
            ("empty database.name", "database:\n  name: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("empty database.user", "database:\n  user: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("invalid database.ssl_mode", "", ["DATABASE_SSL_MODE": "bogus", "DATABASE_PASSWORD": "s"]),
            ("missing DB password", "", [:]),
            // NATS
            ("empty nats.url", "nats:\n  url: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("empty nats.stream_name", "nats:\n  stream_name: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            // Outbox
            ("zero poll_interval", "outbox:\n  poll_interval: 0s\n", ["DATABASE_PASSWORD": "s"]),
            ("zero batch_size", "outbox:\n  batch_size: 0\n", ["DATABASE_PASSWORD": "s"]),
            ("zero publish_timeout", "outbox:\n  publish_timeout: 0s\n", ["DATABASE_PASSWORD": "s"]),
            ("zero base_backoff", "outbox:\n  base_backoff: 0s\n", ["DATABASE_PASSWORD": "s"]),
            ("zero max_backoff", "outbox:\n  max_backoff: 0s\n", ["DATABASE_PASSWORD": "s"]),
            ("base_backoff > max_backoff", "outbox:\n  base_backoff: 60s\n  max_backoff: 10s\n", ["DATABASE_PASSWORD": "s"]),
            // Auth
            ("empty jwks_url", "auth:\n  jwks_url: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("invalid jwks_url scheme", "", ["IDENTITY_JWKS_URL": "ftp://id/jwks", "DATABASE_PASSWORD": "s"]),
            ("empty issuer", "auth:\n  issuer: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("empty audience", "auth:\n  audience: \"\"\n", ["DATABASE_PASSWORD": "s"]),
            ("zero jwks_cache_ttl", "", ["JWKS_CACHE_TTL": "0s", "DATABASE_PASSWORD": "s"]),
            ("zero jwks_min_refresh_interval", "", ["JWKS_MIN_REFRESH_INTERVAL": "0s", "DATABASE_PASSWORD": "s"]),
            ("zero jwks_http_timeout", "", ["JWKS_HTTP_TIMEOUT": "0s", "DATABASE_PASSWORD": "s"]),
            ("zero jwt_leeway", "", ["JWT_LEEWAY": "0s", "DATABASE_PASSWORD": "s"]),
            // Materials & Logging
            ("zero reservation_sweep_interval", "", ["RESERVATION_SWEEP_INTERVAL": "0s", "DATABASE_PASSWORD": "s"]),
            ("invalid logging.level", "", ["LOG_LEVEL": "verbose", "DATABASE_PASSWORD": "s"]),
            // Observability
            ("empty observability.service_name", "observability:\n  service_name: \"  \"\n", ["DATABASE_PASSWORD": "s"]),
            ("invalid otlp_endpoint scheme", "", ["OTEL_EXPORTER_OTLP_ENDPOINT": "grpc://jaeger:4317", "DATABASE_PASSWORD": "s"]),
            ("invalid otlp_endpoint missing host", "", ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://", "DATABASE_PASSWORD": "s"]),
            ("invalid observability.sampler", "", ["OTEL_TRACES_SAMPLER": "jaeger_remote", "DATABASE_PASSWORD": "s"]),
            ("negative sampler_arg", "", ["OTEL_TRACES_SAMPLER_ARG": "-0.1", "DATABASE_PASSWORD": "s"]),
            ("sampler_arg > 1.0", "", ["OTEL_TRACES_SAMPLER_ARG": "1.5", "DATABASE_PASSWORD": "s"]),
        ]

        for tc in cases {
            var files: [String: String] = ["/etc/forge/default.yaml": defaultYAML]
            var env = tc.env
            if !tc.overlay.isEmpty {
                files["/etc/forge/overlay.yaml"] = tc.overlay
                env["CONFIG_FILE"] = "/etc/forge/overlay.yaml"
            }
            #expect(throws: ConfigError.self, "case '\(tc.name)' should fail") {
                _ = try Config.load(options: ConfigTestFixtures.makeOptions(env: env, files: files))
            }
        }
    }
}
