import Foundation
import Logging
import PostgresNIO

public enum PostgresConfigParser {
    public static func parse(
        databaseURL: String,
        maxConnections: Int? = nil,
        sslModeOverride: String? = nil
    ) throws -> PostgresClient.Configuration {
        guard let components = URLComponents(string: databaseURL),
              let host = components.host, !host.isEmpty
        else {
            throw DomainError.validation("invalid DATABASE_URL")
        }

        let port = components.port ?? 5432
        let username = components.user ?? "materials_user"
        let password = components.password
        let database = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !database.isEmpty else {
            throw DomainError.validation("DATABASE_URL missing database name")
        }

        let sslMode = sslModeOverride
            ?? components.queryItems?.first(where: { $0.name == "sslmode" })?.value
            ?? "disable"
        let tls = try parseTLS(sslMode: sslMode)

        var config = PostgresClient.Configuration(
            host: host,
            port: port,
            username: username,
            password: password,
            database: database,
            tls: tls
        )
        if let maxConnections, maxConnections > 0 {
            config.options.maximumConnections = maxConnections
        }
        return config
    }

    private static func parseTLS(sslMode: String) throws -> PostgresClient.Configuration.TLS {
        switch sslMode.lowercased() {
        case "disable":
            return .disable
        case "allow", "prefer":
            return .prefer(.makeClientConfiguration())
        case "require", "verify-ca", "verify-full":
            return .require(.makeClientConfiguration())
        default:
            throw DomainError.validation("invalid PostgreSQL sslmode '\(sslMode)'")
        }
    }
}

public enum PostgresMigrations {
    private static let statements: [(version: Int, name: String, sql: [String])] = [
        (
            version: 1,
            name: "0001_init_materials",
            sql: [
                """
                CREATE TABLE IF NOT EXISTS materials (
                    id                  UUID PRIMARY KEY,
                    code                TEXT NOT NULL UNIQUE,
                    name                TEXT NOT NULL,
                    category            TEXT NOT NULL CHECK (category IN ('metal', 'wood', 'gem', 'reagent')),
                    unit                TEXT NOT NULL CHECK (unit IN ('ingot', 'bar', 'plank', 'gram', 'shard')),
                    rarity              TEXT NOT NULL CHECK (rarity IN ('common', 'rare', 'legendary')),
                    available_qty       BIGINT NOT NULL CHECK (available_qty >= 0),
                    reserved_qty        BIGINT NOT NULL CHECK (reserved_qty >= 0),
                    low_stock_threshold BIGINT NOT NULL CHECK (low_stock_threshold >= 0),
                    notes               TEXT NOT NULL DEFAULT '',
                    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
                )
                """,
                """
                CREATE INDEX IF NOT EXISTS idx_materials_category_rarity
                    ON materials (category, rarity)
                """,
                """
                CREATE TABLE IF NOT EXISTS reservations (
                    id              UUID PRIMARY KEY,
                    reservation_key TEXT NOT NULL UNIQUE,
                    commission_id   TEXT NOT NULL,
                    status          TEXT NOT NULL CHECK (status IN ('reserved', 'consumed', 'released', 'expired')),
                    expires_at      TIMESTAMPTZ NULL,
                    reason          TEXT NOT NULL DEFAULT '',
                    created_by      UUID NULL,
                    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                    resolved_at     TIMESTAMPTZ NULL
                )
                """,
                """
                CREATE INDEX IF NOT EXISTS idx_reservations_status_expires
                    ON reservations (status, expires_at)
                    WHERE status = 'reserved'
                """,
                """
                CREATE INDEX IF NOT EXISTS idx_reservations_commission_id
                    ON reservations (commission_id)
                """,
                """
                CREATE TABLE IF NOT EXISTS reservation_items (
                    reservation_id UUID NOT NULL REFERENCES reservations(id) ON DELETE CASCADE,
                    material_id    UUID NOT NULL REFERENCES materials(id),
                    quantity       BIGINT NOT NULL CHECK (quantity > 0),
                    PRIMARY KEY (reservation_id, material_id)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS stock_movements (
                    id              BIGSERIAL PRIMARY KEY,
                    material_id     UUID NOT NULL REFERENCES materials(id) ON DELETE CASCADE,
                    movement_type   TEXT NOT NULL CHECK (movement_type IN ('restock', 'adjustment', 'reserve', 'release', 'consume', 'expire')),
                    delta_available BIGINT NOT NULL,
                    delta_reserved  BIGINT NOT NULL,
                    reservation_id  UUID NULL REFERENCES reservations(id) ON DELETE SET NULL,
                    actor_id        UUID NULL,
                    reason          TEXT NOT NULL DEFAULT '',
                    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
                )
                """,
                """
                CREATE INDEX IF NOT EXISTS idx_stock_movements_material_created
                    ON stock_movements (material_id, id DESC)
                """,
                """
                CREATE TABLE IF NOT EXISTS outbox_events (
                    id              BIGSERIAL PRIMARY KEY,
                    event_id        UUID NOT NULL UNIQUE,
                    subject         TEXT NOT NULL,
                    correlation_id  TEXT NOT NULL DEFAULT '',
                    payload         BYTEA NOT NULL,
                    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                    published_at    TIMESTAMPTZ NULL,
                    attempts        INTEGER NOT NULL DEFAULT 0,
                    last_error      TEXT NULL,
                    next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
                )
                """,
                """
                CREATE INDEX IF NOT EXISTS idx_outbox_events_pending
                    ON outbox_events (next_attempt_at, id)
                    WHERE published_at IS NULL
                """,
            ]
        ),
        (
            version: 2,
            name: "0002_outbox_trace_context",
            sql: [
                """
                ALTER TABLE outbox_events
                    ADD COLUMN IF NOT EXISTS traceparent TEXT NOT NULL DEFAULT '',
                    ADD COLUMN IF NOT EXISTS tracestate  TEXT NOT NULL DEFAULT ''
                """,
            ]
        ),
    ]

    public static func run(client: PostgresClient, logger: Logger) async throws {
        try await client.withTransaction(logger: logger) { conn in
            _ = try await conn.query(
                """
                CREATE TABLE IF NOT EXISTS schema_migrations (
                    version    INTEGER PRIMARY KEY,
                    name       TEXT NOT NULL,
                    applied_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
                )
                """,
                logger: logger
            )

            for migration in statements {
                let rows = try await conn.query(
                    "SELECT version FROM schema_migrations WHERE version = \(migration.version)",
                    logger: logger
                )
                var applied = false
                for try await _ in rows.decode(Int.self, context: .default) {
                    applied = true
                }
                if applied {
                    continue
                }

                for stmt in migration.sql {
                    _ = try await conn.query(PostgresQuery(unsafeSQL: stmt), logger: logger)
                }

                _ = try await conn.query(
                    "INSERT INTO schema_migrations (version, name) VALUES (\(migration.version), \(migration.name))",
                    logger: logger
                )
                logger.info("applied migration", metadata: ["version": "\(migration.version)", "name": "\(migration.name)"])
            }
        }
    }
}
