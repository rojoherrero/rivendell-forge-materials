import Foundation

public struct Config: Sendable {
    public let port: Int
    public let grpcPort: Int
    public let databaseURL: String
    public let natsURL: String
    public let identityJwksURL: String
    public let jwtIssuer: String
    public let jwtAudience: String
    public let jwksCacheTTL: TimeInterval
    public let jwksMinRefreshInterval: TimeInterval
    public let materialsStreamName: String
    public let seedDefaultMaterials: Bool
    public let reservationSweepIntervalSeconds: Int
    public let logDir: String?

    public static func fromEnv(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Config {
        func str(_ key: String, _ fallback: String) -> String {
            if let v = env[key], !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return v.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return fallback
        }

        func intVal(_ key: String, _ fallback: Int) -> Int {
            env[key].flatMap(Int.init) ?? fallback
        }

        let seedRaw = (env["SEED_DEFAULT_MATERIALS"] ?? "false").lowercased()
        let seed = seedRaw == "true" || seedRaw == "1" || seedRaw == "yes"
        let logDir = env["LOG_DIR"].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        return Config(
            port: intVal("PORT", 8083),
            grpcPort: intVal("GRPC_PORT", 9093),
            databaseURL: str(
                "DATABASE_URL",
                "postgres://materials_user:materials_dev_pass@localhost:5432/rivendell_forge?sslmode=disable"
            ),
            natsURL: str("NATS_URL", "nats://localhost:4222"),
            identityJwksURL: str("IDENTITY_JWKS_URL", "http://localhost:8081/.well-known/jwks.json"),
            jwtIssuer: str("JWT_ISSUER", "rivendell-forge-identity"),
            jwtAudience: str("JWT_AUDIENCE", "rivendell-forge"),
            jwksCacheTTL: TimeInterval(intVal("JWKS_CACHE_TTL_SECS", 300)),
            jwksMinRefreshInterval: TimeInterval(intVal("JWKS_MIN_REFRESH_SECS", 10)),
            materialsStreamName: str("MATERIALS_STREAM_NAME", "FORGE_MATERIALS"),
            seedDefaultMaterials: seed,
            reservationSweepIntervalSeconds: max(1, intVal("RESERVATION_SWEEP_INTERVAL_SECS", 5)),
            logDir: logDir
        )
    }
}
