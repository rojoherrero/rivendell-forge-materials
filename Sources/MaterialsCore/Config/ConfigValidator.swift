import Foundation

enum ConfigValidator {
    static let validSSLModes: Set<String> = [
        "disable",
        "allow",
        "prefer",
        "require",
        "verify-ca",
        "verify-full",
    ]

    static let validOTelSamplers: Set<String> = [
        "always_on",
        "always_off",
        "traceidratio",
        "parentbased_always_on",
        "parentbased_always_off",
        "parentbased_traceidratio",
    ]

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func finalizeAndValidate(_ cfg: inout Config) throws {
        try validateServer(cfg.server)
        try finalizeAndValidateDatabase(&cfg.database)
        try validateNATS(cfg.nats)
        try validateOutbox(cfg.outbox)
        try validateAuth(cfg.auth)
        try validateMaterials(cfg.materials)
        _ = try cfg.logging.logLevel()
        try validateObservability(&cfg.observability)
    }

    static func validatePort(_ name: String, _ port: Int) throws {
        guard (1...65535).contains(port) else {
            throw ConfigError.invalidValue("\(name) must be between 1 and 65535, got \(port)")
        }
    }

    private static func validatePositive(_ name: String, _ seconds: TimeInterval) throws {
        guard seconds > 0 else {
            throw ConfigError.invalidValue("\(name) must be > 0, got \(seconds)s")
        }
    }

    private static func validateNonEmpty(_ name: String, _ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigError.invalidValue("\(name) is required")
        }
    }

    private static func validateServer(_ s: ServerConfig) throws {
        try validatePort("server.port", s.port)
        try validatePort("server.grpc_port", s.grpcPort)
        guard s.port != s.grpcPort else {
            throw ConfigError.invalidValue("server.port and server.grpc_port must be distinct (both \(s.port))")
        }
    }

    private static func finalizeAndValidateDatabase(_ db: inout DatabaseConfig) throws {
        guard db.maxConnections > 0 else {
            throw ConfigError.invalidValue("database.max_connections must be > 0, got \(db.maxConnections)")
        }

        let explicitURL = db.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitURL.isEmpty {
            guard let components = URLComponents(string: explicitURL),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "postgres" || scheme == "postgresql",
                  let host = components.host, !host.isEmpty
            else {
                throw ConfigError.invalidValue(
                    "DATABASE_URL must be a valid postgres:// or postgresql:// URI with host"
                )
            }
            if let sslItem = components.queryItems?.first(where: { $0.name == "sslmode" }),
               let sslVal = sslItem.value, !validSSLModes.contains(sslVal)
            {
                throw ConfigError.invalidValue("invalid sslmode '\(sslVal)' in DATABASE_URL")
            }
            db.url = explicitURL
            return
        }

        try validateNonEmpty("database.host", db.host)
        try validatePort("database.port", db.port)
        try validateNonEmpty("database.name", db.name)
        try validateNonEmpty("database.user", db.user)
        guard validSSLModes.contains(db.sslMode) else {
            throw ConfigError.invalidValue("invalid database.ssl_mode '\(db.sslMode)'")
        }

        let trimmedPassword = db.password?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedPassword.isEmpty else {
            throw ConfigError.missingSecret(
                "database password is required (set DATABASE_PASSWORD_FILE, DATABASE_PASSWORD, or DATABASE_URL)"
            )
        }

        db.url = try buildPostgresURL(
            host: db.host,
            port: db.port,
            name: db.name,
            user: db.user,
            password: trimmedPassword,
            sslMode: db.sslMode
        )
    }

    static func buildPostgresURL(
        host: String,
        port: Int,
        name: String,
        user: String,
        password: String,
        sslMode: String
    ) throws -> String {
        guard let encodedUser = user.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved),
              let encodedPassword = password.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved),
              let encodedName = name.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved)
        else {
            throw ConfigError.invalidValue("failed to percent-encode PostgreSQL credentials")
        }

        var components = URLComponents()
        components.scheme = "postgres"
        components.percentEncodedUser = encodedUser
        components.percentEncodedPassword = encodedPassword
        components.host = host
        components.port = port
        components.percentEncodedPath = "/\(encodedName)"
        components.queryItems = [URLQueryItem(name: "sslmode", value: sslMode)]

        guard let result = components.string else {
            throw ConfigError.invalidValue("failed to assemble PostgreSQL URI")
        }
        return result
    }

    private static func validateNATS(_ n: NATSConfig) throws {
        try validateNonEmpty("nats.url", n.url)
        try validateNonEmpty("nats.stream_name", n.streamName)
    }

    private static func validateOutbox(_ o: OutboxConfig) throws {
        try validatePositive("outbox.poll_interval", o.pollInterval)
        guard o.batchSize > 0 else {
            throw ConfigError.invalidValue("outbox.batch_size must be > 0, got \(o.batchSize)")
        }
        try validatePositive("outbox.publish_timeout", o.publishTimeout)
        try validatePositive("outbox.base_backoff", o.baseBackoff)
        try validatePositive("outbox.max_backoff", o.maxBackoff)
        guard o.baseBackoff <= o.maxBackoff else {
            throw ConfigError.invalidValue(
                "outbox.base_backoff (\(o.baseBackoff)s) must not exceed outbox.max_backoff (\(o.maxBackoff)s)"
            )
        }
    }

    private static func validateAuth(_ a: AuthConfig) throws {
        try validateNonEmpty("auth.jwks_url", a.jwksURL)
        guard let parsed = URLComponents(string: a.jwksURL),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty
        else {
            throw ConfigError.invalidValue("auth.jwks_url must be a valid http:// or https:// URI")
        }
        try validateNonEmpty("auth.issuer", a.issuer)
        try validateNonEmpty("auth.audience", a.audience)
        try validatePositive("auth.jwks_cache_ttl", a.jwksCacheTTL)
        try validatePositive("auth.jwks_min_refresh_interval", a.jwksMinRefreshInterval)
        try validatePositive("auth.jwks_http_timeout", a.jwksHTTPTimeout)
        try validatePositive("auth.jwt_leeway", a.jwtLeeway)
    }

    private static func validateMaterials(_ m: MaterialsConfig) throws {
        try validatePositive("materials.reservation_sweep_interval", m.reservationSweepInterval)
        guard m.reservationDefaultTTL >= 0 else {
            throw ConfigError.invalidValue(
                "materials.reservation_default_ttl must be >= 0, got \(m.reservationDefaultTTL)s"
            )
        }
    }

    private static func validateObservability(_ obs: inout ObservabilityConfig) throws {
        obs.serviceName = obs.serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateNonEmpty("observability.service_name", obs.serviceName)

        obs.otlpEndpoint = obs.otlpEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !obs.otlpEndpoint.isEmpty {
            guard let parsed = URLComponents(string: obs.otlpEndpoint),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsed.host, !host.isEmpty
            else {
                throw ConfigError.invalidValue(
                    "observability.otlp_endpoint must be a valid http:// or https:// URI"
                )
            }
        }

        obs.sampler = obs.sampler.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard validOTelSamplers.contains(obs.sampler) else {
            throw ConfigError.invalidValue(
                "invalid observability.sampler '\(obs.sampler)' (expected one of: \(validOTelSamplers.sorted().joined(separator: ", ")))"
            )
        }

        guard obs.samplerArg.isFinite, (0.0...1.0).contains(obs.samplerArg) else {
            throw ConfigError.invalidValue(
                "observability.sampler_arg must be between 0.0 and 1.0, got \(obs.samplerArg)"
            )
        }
    }
}
