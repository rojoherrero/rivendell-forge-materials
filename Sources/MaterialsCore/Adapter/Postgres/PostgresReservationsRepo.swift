import Foundation
import Logging
import PostgresNIO

extension PostgresMaterialsTx {
    func findReservation(id: UUID) async throws -> Reservation? {
        let rows = try await conn.query(
            """
            SELECT id, reservation_key, commission_id, status, expires_at, reason,
                   created_by, created_at, updated_at, resolved_at
            FROM reservations
            WHERE id = \(id)
            """,
            logger: logger
        )
        return try await decodeReservations(rows).first
    }

    func findReservation(key: String) async throws -> Reservation? {
        let rows = try await conn.query(
            """
            SELECT id, reservation_key, commission_id, status, expires_at, reason,
                   created_by, created_at, updated_at, resolved_at
            FROM reservations
            WHERE reservation_key = \(key)
            """,
            logger: logger
        )
        return try await decodeReservations(rows).first
    }

    func findReservationForUpdate(id: UUID) async throws -> Reservation? {
        let rows = try await conn.query(
            """
            SELECT id, reservation_key, commission_id, status, expires_at, reason,
                   created_by, created_at, updated_at, resolved_at
            FROM reservations
            WHERE id = \(id)
            FOR UPDATE
            """,
            logger: logger
        )
        return try await decodeReservations(rows).first
    }

    func listReservations(filter: ListReservationsFilter) async throws -> Page<Reservation> {
        var whereClauses: [String] = []
        var binds = PostgresBindings()

        if let st = filter.status {
            binds.append(st.rawValue)
            whereClauses.append("status = $\(binds.count)")
        }
        if let cid = filter.commissionID, !cid.isEmpty {
            binds.append(cid)
            whereClauses.append("commission_id = $\(binds.count)")
        }

        let whereSQL = whereClauses.isEmpty ? "" : " WHERE " + whereClauses.joined(separator: " AND ")

        let countRows = try await conn.query(
            PostgresQuery(unsafeSQL: "SELECT COUNT(*) FROM reservations" + whereSQL, binds: binds),
            logger: logger
        )
        var total: Int64 = 0
        for try await c in countRows.decode(Int64.self, context: .default) {
            total = c
        }
        guard total > 0 else {
            return Page(items: [], total: 0)
        }

        var listBinds = binds
        listBinds.append(Int64(filter.limit))
        let limitIdx = listBinds.count
        listBinds.append(Int64(filter.offset))
        let offsetIdx = listBinds.count

        let sql = """
            SELECT id, reservation_key, commission_id, status, expires_at, reason,
                   created_by, created_at, updated_at, resolved_at
            FROM reservations
            \(whereSQL)
            ORDER BY created_at DESC, id DESC
            LIMIT $\(limitIdx) OFFSET $\(offsetIdx)
            """
        let rows = try await conn.query(PostgresQuery(unsafeSQL: sql, binds: listBinds), logger: logger)
        let items = try await decodeReservations(rows)
        return Page(items: items, total: total)
    }

    func insertReservation(_ r: Reservation) async throws {
        do {
            _ = try await conn.query(
                """
                INSERT INTO reservations (
                    id, reservation_key, commission_id, status, expires_at,
                    reason, created_by, created_at, updated_at, resolved_at
                ) VALUES (
                    \(r.id), \(r.reservationKey), \(r.commissionID), \(r.status.rawValue), \(r.expiresAt),
                    \(r.reason), \(r.createdBy), \(r.createdAt), \(r.updatedAt), \(r.resolvedAt)
                )
                """,
                logger: logger
            )
        } catch let pgErr as PSQLError where pgErr.serverInfo?[.sqlState] == "23505" {
            throw DomainError.conflict("reservation_key '\(r.reservationKey)' already exists")
        }

        for item in r.items {
            _ = try await conn.query(
                """
                INSERT INTO reservation_items (reservation_id, material_id, quantity)
                VALUES (\(r.id), \(item.materialID), \(item.quantity))
                """,
                logger: logger
            )
        }
    }

    func updateReservationStatus(
        id: UUID,
        status: ReservationStatus,
        reason: String,
        updatedAt: Date,
        resolvedAt: Date
    ) async throws {
        _ = try await conn.query(
            """
            UPDATE reservations
            SET status = \(status.rawValue),
                reason = \(reason),
                updated_at = \(updatedAt),
                resolved_at = \(resolvedAt)
            WHERE id = \(id)
            """,
            logger: logger
        )
    }

    func findExpiredReservationsForUpdate(now: Date, limit: Int) async throws -> [Reservation] {
        let rows = try await conn.query(
            """
            SELECT id, reservation_key, commission_id, status, expires_at, reason,
                   created_by, created_at, updated_at, resolved_at
            FROM reservations
            WHERE status = 'reserved'
              AND expires_at IS NOT NULL
              AND expires_at <= \(now)
            ORDER BY expires_at ASC, id ASC
            LIMIT \(Int64(limit))
            FOR UPDATE SKIP LOCKED
            """,
            logger: logger
        )
        return try await decodeReservations(rows)
    }

    // MARK: - Row Decoder

    private func decodeReservations(_ rows: PostgresRowSequence) async throws -> [Reservation] {
        struct RawRes {
            let id: UUID
            let key: String
            let commissionID: String
            let status: ReservationStatus
            let expiresAt: Date?
            let reason: String
            let createdBy: UUID?
            let createdAt: Date
            let updatedAt: Date
            let resolvedAt: Date?
        }

        var rawList: [RawRes] = []
        for try await (id, key, commID, rawStatus, expiresAt, reason, createdBy, createdAt, updatedAt, resolvedAt)
            in rows.decode(
                (UUID, String, String, String, Date?, String, UUID?, Date, Date, Date?).self,
                context: .default
            )
        {
            guard let status = ReservationStatus(rawValue: rawStatus) else {
                throw DomainError.internalError("corrupt reservation status '\(rawStatus)'")
            }
            rawList.append(
                RawRes(
                    id: id,
                    key: key,
                    commissionID: commID,
                    status: status,
                    expiresAt: expiresAt,
                    reason: reason,
                    createdBy: createdBy,
                    createdAt: createdAt,
                    updatedAt: updatedAt,
                    resolvedAt: resolvedAt
                )
            )
        }
        guard !rawList.isEmpty else { return [] }

        let ids = rawList.map(\.id)
        let itemRows = try await conn.query(
            """
            SELECT reservation_id, material_id, quantity
            FROM reservation_items
            WHERE reservation_id = ANY(\(ids))
            ORDER BY material_id ASC
            """,
            logger: logger
        )
        var itemsByRes: [UUID: [ReservationItem]] = [:]
        for try await (resID, matID, qty) in itemRows.decode((UUID, UUID, Int64).self, context: .default) {
            itemsByRes[resID, default: []].append(ReservationItem(materialID: matID, quantity: qty))
        }

        return rawList.map { r in
            Reservation(
                id: r.id,
                reservationKey: r.key,
                commissionID: r.commissionID,
                status: r.status,
                items: itemsByRes[r.id] ?? [],
                expiresAt: r.expiresAt,
                reason: r.reason,
                createdBy: r.createdBy,
                createdAt: r.createdAt,
                updatedAt: r.updatedAt,
                resolvedAt: r.resolvedAt
            )
        }
    }
}
