import Foundation
import Yams

enum ConfigYAML {
    private static let allowedSectionKeys: [String: Set<String>] = [
        "server": ["port", "grpc_port"],
        "database": ["host", "port", "name", "user", "ssl_mode", "max_connections"],
        "nats": ["url", "stream_name"],
        "outbox": ["poll_interval", "batch_size", "publish_timeout", "base_backoff", "max_backoff"],
        "auth": [
            "jwks_url",
            "issuer",
            "audience",
            "jwks_cache_ttl",
            "jwks_min_refresh_interval",
            "jwks_http_timeout",
            "jwt_leeway",
        ],
        "materials": [
            "seed_default_materials",
            "reservation_sweep_interval",
            "reservation_default_ttl",
        ],
        "logging": ["dir", "level"],
        "observability": ["service_name", "otlp_endpoint", "sampler", "sampler_arg"],
    ]

    static func decodeBase(source: String, raw: String) throws -> Config {
        guard let root = try parseSingleDocument(source: source, raw: raw, allowEmpty: false) else {
            throw ConfigError.parseFailed("parse YAML '\(source)': file is empty")
        }
        try validateKeys(root: root, source: source)
        let decoded: RawConfig
        do {
            decoded = try YAMLDecoder().decode(RawConfig.self, from: raw)
        } catch {
            throw ConfigError.parseFailed("parse YAML '\(source)': \(error)")
        }
        return try decoded.toConfig(source: source)
    }

    static func applyOverlay(source: String, raw: String, onto cfg: inout Config) throws {
        guard let root = try parseSingleDocument(source: source, raw: raw, allowEmpty: true) else {
            return
        }
        try validateKeys(root: root, source: source)
        let overlay: RawPartialConfig
        do {
            overlay = try YAMLDecoder().decode(RawPartialConfig.self, from: raw)
        } catch {
            throw ConfigError.parseFailed("parse YAML '\(source)': \(error)")
        }
        try overlay.apply(to: &cfg, source: source)
    }

    private static func parseSingleDocument(
        source: String,
        raw: String,
        allowEmpty: Bool
    ) throws -> Yams.Node? {
        if isBlankYAML(raw) {
            if allowEmpty {
                return nil
            }
            throw ConfigError.parseFailed("parse YAML '\(source)': file is empty")
        }

        let docs: [Yams.Node]
        do {
            docs = try Array(Yams.compose_all(yaml: raw))
        } catch {
            throw ConfigError.parseFailed("parse YAML '\(source)': \(error)")
        }

        guard let first = docs.first else {
            if allowEmpty {
                return nil
            }
            throw ConfigError.parseFailed("parse YAML '\(source)': file is empty")
        }
        if docs.count > 1 {
            throw ConfigError.parseFailed("parse YAML '\(source)': unexpected trailing YAML document")
        }
        return first
    }

    private static func validateKeys(root: Yams.Node, source: String) throws {
        guard case .mapping(let topMapping) = root else {
            throw ConfigError.parseFailed("parse YAML '\(source)': top-level document must be a mapping")
        }

        for (keyNode, valueNode) in topMapping {
            guard case .scalar(let keyScalar) = keyNode else {
                throw ConfigError.parseFailed("parse YAML '\(source)': non-scalar top-level key")
            }
            let section = keyScalar.string
            guard let allowedChildren = allowedSectionKeys[section] else {
                throw ConfigError.unknownKey("parse YAML '\(source)': unknown top-level key '\(section)'")
            }
            guard case .mapping(let childMapping) = valueNode else {
                throw ConfigError.parseFailed("parse YAML '\(source)': section '\(section)' must be a mapping")
            }
            for (childKeyNode, _) in childMapping {
                guard case .scalar(let childScalar) = childKeyNode else {
                    throw ConfigError.parseFailed("parse YAML '\(source)': non-scalar key in '\(section)'")
                }
                let childKey = childScalar.string
                if !allowedChildren.contains(childKey) {
                    throw ConfigError.unknownKey(
                        "parse YAML '\(source)': unknown key '\(section).\(childKey)'"
                    )
                }
            }
        }
    }

    private static func isBlankYAML(_ raw: String) -> Bool {
        raw.split(separator: "\n", omittingEmptySubsequences: false).allSatisfy { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed.hasPrefix("#")
        }
    }
}

private struct RawConfig: Decodable {
    let server: RawServer
    let database: RawDatabase
    let nats: RawNATS
    let outbox: RawOutbox
    let auth: RawAuth
    let materials: RawMaterials
    let logging: RawLogging
    let observability: RawObservability

    func toConfig(source: String) throws -> Config {
        Config(
            server: ServerConfig(port: server.port, grpcPort: server.grpc_port),
            database: DatabaseConfig(
                host: database.host,
                port: database.port,
                name: database.name,
                user: database.user,
                sslMode: database.ssl_mode,
                maxConnections: database.max_connections,
                url: "",
                password: nil
            ),
            nats: NATSConfig(url: nats.url, streamName: nats.stream_name),
            outbox: OutboxConfig(
                pollInterval: try parseYAMLDuration(outbox.poll_interval, field: "outbox.poll_interval", source: source),
                batchSize: outbox.batch_size,
                publishTimeout: try parseYAMLDuration(outbox.publish_timeout, field: "outbox.publish_timeout", source: source),
                baseBackoff: try parseYAMLDuration(outbox.base_backoff, field: "outbox.base_backoff", source: source),
                maxBackoff: try parseYAMLDuration(outbox.max_backoff, field: "outbox.max_backoff", source: source)
            ),
            auth: AuthConfig(
                jwksURL: auth.jwks_url,
                issuer: auth.issuer,
                audience: auth.audience,
                jwksCacheTTL: try parseYAMLDuration(auth.jwks_cache_ttl, field: "auth.jwks_cache_ttl", source: source),
                jwksMinRefreshInterval: try parseYAMLDuration(auth.jwks_min_refresh_interval, field: "auth.jwks_min_refresh_interval", source: source),
                jwksHTTPTimeout: try parseYAMLDuration(auth.jwks_http_timeout, field: "auth.jwks_http_timeout", source: source),
                jwtLeeway: try parseYAMLDuration(auth.jwt_leeway, field: "auth.jwt_leeway", source: source)
            ),
            materials: MaterialsConfig(
                seedDefaultMaterials: materials.seed_default_materials,
                reservationSweepInterval: try parseYAMLDuration(materials.reservation_sweep_interval, field: "materials.reservation_sweep_interval", source: source),
                reservationDefaultTTL: try parseYAMLDuration(materials.reservation_default_ttl, field: "materials.reservation_default_ttl", source: source)
            ),
            logging: LoggingConfig(dir: logging.dir, level: logging.level),
            observability: ObservabilityConfig(
                serviceName: observability.service_name,
                otlpEndpoint: observability.otlp_endpoint,
                sampler: observability.sampler,
                samplerArg: observability.sampler_arg
            )
        )
    }
}

private struct RawServer: Decodable { let port: Int; let grpc_port: Int }
private struct RawDatabase: Decodable { let host: String; let port: Int; let name: String; let user: String; let ssl_mode: String; let max_connections: Int }
private struct RawNATS: Decodable { let url: String; let stream_name: String }
private struct RawOutbox: Decodable { let poll_interval: String; let batch_size: Int; let publish_timeout: String; let base_backoff: String; let max_backoff: String }
private struct RawAuth: Decodable { let jwks_url: String; let issuer: String; let audience: String; let jwks_cache_ttl: String; let jwks_min_refresh_interval: String; let jwks_http_timeout: String; let jwt_leeway: String }
private struct RawMaterials: Decodable { let seed_default_materials: Bool; let reservation_sweep_interval: String; let reservation_default_ttl: String }
private struct RawLogging: Decodable { let dir: String; let level: String }
private struct RawObservability: Decodable { let service_name: String; let otlp_endpoint: String; let sampler: String; let sampler_arg: Double }

private struct RawPartialConfig: Decodable {
    let server: PartialServer?
    let database: PartialDatabase?
    let nats: PartialNATS?
    let outbox: PartialOutbox?
    let auth: PartialAuth?
    let materials: PartialMaterials?
    let logging: PartialLogging?
    let observability: PartialObservability?

    func apply(to cfg: inout Config, source: String) throws {
        if let s = server {
            if let v = s.port { cfg.server.port = v }
            if let v = s.grpc_port { cfg.server.grpcPort = v }
        }
        if let d = database {
            if let v = d.host { cfg.database.host = v }
            if let v = d.port { cfg.database.port = v }
            if let v = d.name { cfg.database.name = v }
            if let v = d.user { cfg.database.user = v }
            if let v = d.ssl_mode { cfg.database.sslMode = v }
            if let v = d.max_connections { cfg.database.maxConnections = v }
        }
        if let n = nats {
            if let v = n.url { cfg.nats.url = v }
            if let v = n.stream_name { cfg.nats.streamName = v }
        }
        if let o = outbox {
            if let v = o.poll_interval { cfg.outbox.pollInterval = try parseYAMLDuration(v, field: "outbox.poll_interval", source: source) }
            if let v = o.batch_size { cfg.outbox.batchSize = v }
            if let v = o.publish_timeout { cfg.outbox.publishTimeout = try parseYAMLDuration(v, field: "outbox.publish_timeout", source: source) }
            if let v = o.base_backoff { cfg.outbox.baseBackoff = try parseYAMLDuration(v, field: "outbox.base_backoff", source: source) }
            if let v = o.max_backoff { cfg.outbox.maxBackoff = try parseYAMLDuration(v, field: "outbox.max_backoff", source: source) }
        }
        if let a = auth {
            if let v = a.jwks_url { cfg.auth.jwksURL = v }
            if let v = a.issuer { cfg.auth.issuer = v }
            if let v = a.audience { cfg.auth.audience = v }
            if let v = a.jwks_cache_ttl { cfg.auth.jwksCacheTTL = try parseYAMLDuration(v, field: "auth.jwks_cache_ttl", source: source) }
            if let v = a.jwks_min_refresh_interval { cfg.auth.jwksMinRefreshInterval = try parseYAMLDuration(v, field: "auth.jwks_min_refresh_interval", source: source) }
            if let v = a.jwks_http_timeout { cfg.auth.jwksHTTPTimeout = try parseYAMLDuration(v, field: "auth.jwks_http_timeout", source: source) }
            if let v = a.jwt_leeway { cfg.auth.jwtLeeway = try parseYAMLDuration(v, field: "auth.jwt_leeway", source: source) }
        }
        if let m = materials {
            if let v = m.seed_default_materials { cfg.materials.seedDefaultMaterials = v }
            if let v = m.reservation_sweep_interval { cfg.materials.reservationSweepInterval = try parseYAMLDuration(v, field: "materials.reservation_sweep_interval", source: source) }
            if let v = m.reservation_default_ttl { cfg.materials.reservationDefaultTTL = try parseYAMLDuration(v, field: "materials.reservation_default_ttl", source: source) }
        }
        if let l = logging {
            if let v = l.dir { cfg.logging.dir = v }
            if let v = l.level { cfg.logging.level = v }
        }
        if let obs = observability {
            if let v = obs.service_name { cfg.observability.serviceName = v }
            if let v = obs.otlp_endpoint { cfg.observability.otlpEndpoint = v }
            if let v = obs.sampler { cfg.observability.sampler = v }
            if let v = obs.sampler_arg { cfg.observability.samplerArg = v }
        }
    }
}

private struct PartialServer: Decodable { let port: Int?; let grpc_port: Int? }
private struct PartialDatabase: Decodable { let host: String?; let port: Int?; let name: String?; let user: String?; let ssl_mode: String?; let max_connections: Int? }
private struct PartialNATS: Decodable { let url: String?; let stream_name: String? }
private struct PartialOutbox: Decodable { let poll_interval: String?; let batch_size: Int?; let publish_timeout: String?; let base_backoff: String?; let max_backoff: String? }
private struct PartialAuth: Decodable { let jwks_url: String?; let issuer: String?; let audience: String?; let jwks_cache_ttl: String?; let jwks_min_refresh_interval: String?; let jwks_http_timeout: String?; let jwt_leeway: String? }
private struct PartialMaterials: Decodable { let seed_default_materials: Bool?; let reservation_sweep_interval: String?; let reservation_default_ttl: String? }
private struct PartialLogging: Decodable { let dir: String?; let level: String? }
private struct PartialObservability: Decodable { let service_name: String?; let otlp_endpoint: String?; let sampler: String?; let sampler_arg: Double? }

private func parseYAMLDuration(_ raw: String, field: String, source: String) throws -> TimeInterval {
    do {
        return try ConfigDuration.parseSeconds(raw)
    } catch {
        throw ConfigError.parseFailed("parse YAML '\(source)' (\(field)): \(error)")
    }
}
