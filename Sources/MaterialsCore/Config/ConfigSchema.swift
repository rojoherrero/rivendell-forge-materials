import Foundation
import Logging

public enum ConfigError: Error, Sendable, CustomStringConvertible {
    case notFound(String)
    case readFailed(String)
    case parseFailed(String)
    case unknownKey(String)
    case invalidValue(String)
    case missingSecret(String)

    public var description: String {
        switch self {
        case .notFound(let msg),
             .readFailed(let msg),
             .parseFailed(let msg),
             .unknownKey(let msg),
             .invalidValue(let msg),
             .missingSecret(let msg):
            return msg
        }
    }
}

/// Complete resolved configuration for `rivendell-forge-materials`.
/// Secret fields are excluded from YAML decoding and redacted in `description` / `debugDescription`.
public struct Config: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var server: ServerConfig
    public var database: DatabaseConfig
    public var nats: NATSConfig
    public var outbox: OutboxConfig
    public var auth: AuthConfig
    public var materials: MaterialsConfig
    public var logging: LoggingConfig
    public var observability: ObservabilityConfig

    public init(
        server: ServerConfig,
        database: DatabaseConfig,
        nats: NATSConfig,
        outbox: OutboxConfig,
        auth: AuthConfig,
        materials: MaterialsConfig,
        logging: LoggingConfig,
        observability: ObservabilityConfig = .default
    ) {
        self.server = server
        self.database = database
        self.nats = nats
        self.outbox = outbox
        self.auth = auth
        self.materials = materials
        self.logging = logging
        self.observability = observability
    }

    public var description: String {
        let otelEndpoint = observability.isEnabled ? observability.otlpEndpoint : "disabled"
        return "Config{server.port=\(server.port) grpc=\(server.grpcPort) db=\(database.host):\(database.port)/\(database.name)?sslmode=\(database.sslMode)(max_conns=\(database.maxConnections),url=\(Self.redactIfSet(database.url))) nats=\(nats.url)(\(nats.streamName)) auth.jwks=\(auth.jwksURL) materials.seed=\(materials.seedDefaultMaterials) sweep=\(materials.reservationSweepInterval)s default_ttl=\(materials.reservationDefaultTTL)s log=\(logging.level)(\(logging.dir)) otel=\(observability.serviceName)(endpoint=\(otelEndpoint),sampler=\(observability.sampler),arg=\(observability.samplerArg))}"
    }

    public var debugDescription: String { description }

    static func redactIfSet(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "[REDACTED]"
    }
}

public struct ServerConfig: Sendable, Equatable {
    public var port: Int
    public var grpcPort: Int
}

public struct DatabaseConfig: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var host: String
    public var port: Int
    public var name: String
    public var user: String
    public var sslMode: String
    public var maxConnections: Int

    /// Resolved PostgreSQL connection URI (explicit `DATABASE_URL` or assembled
    /// from fields above + `DATABASE_PASSWORD[_FILE]`). Never decoded from YAML.
    public var url: String
    var password: String?

    public var description: String {
        "DatabaseConfig{host=\(host) port=\(port) name=\(name) user=\(user) ssl_mode=\(sslMode) max_connections=\(maxConnections) url=\(Config.redactIfSet(url))}"
    }

    public var debugDescription: String { description }
}

public struct NATSConfig: Sendable, Equatable {
    public var url: String
    public var streamName: String
}

public struct OutboxConfig: Sendable, Equatable {
    public var pollInterval: TimeInterval
    public var batchSize: Int
    public var publishTimeout: TimeInterval
    public var baseBackoff: TimeInterval
    public var maxBackoff: TimeInterval
}

public struct AuthConfig: Sendable, Equatable {
    public var jwksURL: String
    public var issuer: String
    public var audience: String
    public var jwksCacheTTL: TimeInterval
    public var jwksMinRefreshInterval: TimeInterval
    public var jwksHTTPTimeout: TimeInterval
    public var jwtLeeway: TimeInterval
}

public struct MaterialsConfig: Sendable, Equatable {
    public var seedDefaultMaterials: Bool
    public var reservationSweepInterval: TimeInterval
    public var reservationDefaultTTL: TimeInterval
}

public struct LoggingConfig: Sendable, Equatable {
    public var dir: String
    public var level: String

    public var logDir: String? {
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func logLevel() throws -> Logger.Level {
        switch level.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "debug":
            return .debug
        case "info":
            return .info
        case "warn", "warning":
            return .warning
        case "error":
            return .error
        default:
            throw ConfigError.invalidValue(
                "invalid logging.level '\(level)' (expected debug, info, warn, or error)"
            )
        }
    }
}

public struct ObservabilityConfig: Sendable, Equatable {
    public static let `default` = ObservabilityConfig(
        serviceName: "rivendell-forge-materials",
        otlpEndpoint: "",
        sampler: "parentbased_always_on",
        samplerArg: 1.0
    )

    public var serviceName: String
    public var otlpEndpoint: String
    public var sampler: String
    public var samplerArg: Double

    public init(
        serviceName: String,
        otlpEndpoint: String,
        sampler: String,
        samplerArg: Double
    ) {
        self.serviceName = serviceName
        self.otlpEndpoint = otlpEndpoint
        self.sampler = sampler
        self.samplerArg = samplerArg
    }

    public var isEnabled: Bool {
        !otlpEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
