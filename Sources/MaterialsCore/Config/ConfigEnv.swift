import Foundation

enum ConfigEnv {
    static func applyOverrides(
        onto cfg: inout Config,
        getenv: @Sendable (String) -> String?
    ) throws {
        if let v = nonEmpty(getenv, "DATABASE_URL") { cfg.database.url = v }
        if let v = nonEmpty(getenv, "DATABASE_HOST") { cfg.database.host = v }
        if let v = nonEmpty(getenv, "DATABASE_NAME") { cfg.database.name = v }
        if let v = nonEmpty(getenv, "DATABASE_USER") { cfg.database.user = v }
        if let v = nonEmpty(getenv, "DATABASE_SSL_MODE") { cfg.database.sslMode = v }
        if let v = nonEmpty(getenv, "DATABASE_PASSWORD") { cfg.database.password = v }

        if let v = nonEmpty(getenv, "NATS_URL") { cfg.nats.url = v }
        if let v = nonEmpty(getenv, "MATERIALS_STREAM_NAME") { cfg.nats.streamName = v }

        if let v = nonEmpty(getenv, "IDENTITY_JWKS_URL") { cfg.auth.jwksURL = v }
        if let v = nonEmpty(getenv, "JWT_ISSUER") { cfg.auth.issuer = v }
        if let v = nonEmpty(getenv, "JWT_AUDIENCE") { cfg.auth.audience = v }

        if let v = nonEmpty(getenv, "LOG_DIR") { cfg.logging.dir = v }
        if let v = nonEmpty(getenv, "LOG_LEVEL") { cfg.logging.level = v }

        if let v = nonEmpty(getenv, "OTEL_SERVICE_NAME") { cfg.observability.serviceName = v }
        if let v = nonEmpty(getenv, "OTEL_EXPORTER_OTLP_ENDPOINT") { cfg.observability.otlpEndpoint = v }
        if let v = nonEmpty(getenv, "OTEL_TRACES_SAMPLER") { cfg.observability.sampler = v }
        try overrideDouble(getenv, key: "OTEL_TRACES_SAMPLER_ARG", dst: &cfg.observability.samplerArg)

        try overrideInt(getenv, key: "PORT", dst: &cfg.server.port)
        try overrideInt(getenv, key: "GRPC_PORT", dst: &cfg.server.grpcPort)
        try overrideInt(getenv, key: "DATABASE_PORT", dst: &cfg.database.port)
        try overrideInt(getenv, key: "DATABASE_MAX_CONNECTIONS", dst: &cfg.database.maxConnections)

        try overrideDuration(getenv, key: "JWKS_CACHE_TTL", dst: &cfg.auth.jwksCacheTTL)
        try overrideDuration(getenv, key: "JWKS_MIN_REFRESH_INTERVAL", dst: &cfg.auth.jwksMinRefreshInterval)
        try overrideDuration(getenv, key: "JWKS_HTTP_TIMEOUT", dst: &cfg.auth.jwksHTTPTimeout)
        try overrideDuration(getenv, key: "JWT_LEEWAY", dst: &cfg.auth.jwtLeeway)

        try overrideBool(getenv, key: "SEED_DEFAULT_MATERIALS", dst: &cfg.materials.seedDefaultMaterials)
        try overrideDuration(getenv, key: "RESERVATION_SWEEP_INTERVAL", dst: &cfg.materials.reservationSweepInterval)
        try overrideDuration(getenv, key: "RESERVATION_DEFAULT_TTL", dst: &cfg.materials.reservationDefaultTTL)
    }

    static func applySecretFiles(
        onto cfg: inout Config,
        options: ConfigLoadOptions
    ) throws {
        guard let path = nonEmpty(options.getenv, "DATABASE_PASSWORD_FILE") else {
            return
        }
        let secret = try readSecretFile(envName: "DATABASE_PASSWORD_FILE", path: path, readFile: options.readFile)
        cfg.database.password = secret
    }

    static func overrideInt(
        _ getenv: @Sendable (String) -> String?,
        key: String,
        dst: inout Int
    ) throws {
        guard let raw = nonEmpty(getenv, key) else { return }
        guard let parsed = Int(raw) else {
            throw ConfigError.invalidValue("invalid \(key) '\(raw)': expected integer")
        }
        dst = parsed
    }

    static func nonEmpty(_ getenv: @Sendable (String) -> String?, _ key: String) -> String? {
        guard let raw = getenv(key) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func overrideDouble(
        _ getenv: @Sendable (String) -> String?,
        key: String,
        dst: inout Double
    ) throws {
        guard let raw = nonEmpty(getenv, key) else { return }
        guard let parsed = Double(raw), parsed.isFinite else {
            throw ConfigError.invalidValue("invalid \(key) '\(raw)': expected finite number")
        }
        dst = parsed
    }

    private static func overrideDuration(
        _ getenv: @Sendable (String) -> String?,
        key: String,
        dst: inout TimeInterval
    ) throws {
        guard let raw = nonEmpty(getenv, key) else { return }
        do {
            dst = try ConfigDuration.parseSeconds(raw)
        } catch {
            throw ConfigError.invalidValue("invalid \(key) '\(raw)': \(error)")
        }
    }

    private static func overrideBool(
        _ getenv: @Sendable (String) -> String?,
        key: String,
        dst: inout Bool
    ) throws {
        guard let raw = nonEmpty(getenv, key) else { return }
        switch raw.lowercased() {
        case "true", "1", "yes":
            dst = true
        case "false", "0", "no":
            dst = false
        default:
            throw ConfigError.invalidValue("invalid \(key) '\(raw)': expected boolean (true/false)")
        }
    }

    private static func readSecretFile(
        envName: String,
        path: String,
        readFile: @Sendable (String) throws -> String
    ) throws -> String {
        let raw: String
        do {
            raw = try readFile(path)
        } catch {
            throw ConfigError.readFailed("read \(envName) ('\(path)'): \(error)")
        }
        let secret = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else {
            throw ConfigError.missingSecret("\(envName) ('\(path)') is empty")
        }
        return secret
    }
}
