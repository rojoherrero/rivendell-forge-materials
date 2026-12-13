import Foundation
import Logging
import NIOCore
import PostgresNIO

/// Non-blocking wakeup channel used to alert `OutboxRelay` immediately after a
/// transaction commits with one or more newly enqueued `outbox_events`.
public actor OutboxWakeup {
    private var continuation: AsyncStream<Void>.Continuation?
    private let stream: AsyncStream<Void>

    public init() {
        var cont: AsyncStream<Void>.Continuation?
        self.stream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { c in
            cont = c
        }
        self.continuation = cont
    }

    public func notify() {
        continuation?.yield(())
    }

    public func finish() {
        continuation?.finish()
    }

    public nonisolated func signals() -> AsyncStream<Void> {
        stream
    }
}

public struct PostgresUnitOfWork: UnitOfWork {
    private let client: PostgresClient
    private let wakeup: OutboxWakeup?
    private let logger: Logger

    public init(
        client: PostgresClient,
        wakeup: OutboxWakeup? = nil,
        logger: Logger = Logger(label: "materials.postgres")
    ) {
        self.client = client
        self.wakeup = wakeup
        self.logger = logger
    }

    public func withinTransaction<T: Sendable>(
        _ body: @Sendable (any MaterialsTx) async throws -> T
    ) async throws -> T {
        let tracker = EnqueueTracker()
        let result: T = try await client.withTransaction(logger: logger) { conn in
            let tx = PostgresMaterialsTx(conn: conn, logger: logger, tracker: tracker)
            return try await body(tx)
        }
        if await tracker.didEnqueue, let wakeup {
            await wakeup.notify()
        }
        return result
    }
}

private actor EnqueueTracker {
    var didEnqueue = false
    func markEnqueued() { didEnqueue = true }
}

private struct PostgresMaterialsTx: MaterialsTx {
    let conn: PostgresConnection
    let logger: Logger
    let tracker: EnqueueTracker

    func countMaterials() async throws -> Int64 {
        let rows = try await conn.query("SELECT COUNT(*) FROM materials", logger: logger)
        for try await count in rows.decode(Int64.self, context: .default) {
            return count
        }
        return 0
    }

    func listMaterials(filter: ListMaterialsFilter) async throws -> Page<Material> {
        var whereClauses: [String] = []
        var binds = PostgresBindings()

        if let cat = filter.category {
            binds.append(cat.rawValue)
            whereClauses.append("category = $\(binds.count)")
        }
        if let rarity = filter.rarity {
            binds.append(rarity.rawValue)
            whereClauses.append("rarity = $\(binds.count)")
        }
        if let lowStock = filter.lowStockOnly {
            if lowStock {
                whereClauses.append("available_qty <= low_stock_threshold")
            } else {
                whereClauses.append("available_qty > low_stock_threshold")
            }
        }

        let whereSQL = whereClauses.isEmpty ? "" : " WHERE " + whereClauses.joined(separator: " AND ")

        let countRows = try await conn.query(
            PostgresQuery(unsafeSQL: "SELECT COUNT(*) FROM materials" + whereSQL, binds: binds),
            logger: logger
        )
        var total: Int64 = 0
        for try await c in countRows.decode(Int64.self, context: .default) {
            total = c
        }
        if total == 0 {
            return Page(items: [], total: 0)
        }

        var listBinds = binds
        listBinds.append(Int64(filter.limit))
        let limitIdx = listBinds.count
        listBinds.append(Int64(filter.offset))
        let offsetIdx = listBinds.count

        let sql = """
            SELECT id, code, name, category, unit, rarity, available_qty, reserved_qty,
                   low_stock_threshold, notes, created_at, updated_at
            FROM materials
            \(whereSQL)
            ORDER BY name ASC, id ASC
            LIMIT $\(limitIdx) OFFSET $\(offsetIdx)
            """
        let rows = try await conn.query(PostgresQuery(unsafeSQL: sql, binds: listBinds), logger: logger)
        let items = try await decodeMaterials(rows)
        return Page(items: items, total: total)
    }

    func findMaterial(id: UUID) async throws -> Material? {
        let rows = try await conn.query(
            """
            SELECT id, code, name, category, unit, rarity, available_qty, reserved_qty,
                   low_stock_threshold, notes, created_at, updated_at
            FROM materials
            WHERE id = \(id)
            """,
            logger: logger
        )
        return try await decodeMaterials(rows).first
    }

    func findMaterialsForUpdate(ids: [UUID]) async throws -> [Material] {
        guard !ids.isEmpty else { return [] }
        let rows = try await conn.query(
            """
            SELECT id, code, name, category, unit, rarity, available_qty, reserved_qty,
                   low_stock_threshold, notes, created_at, updated_at
            FROM materials
            WHERE id = ANY(\(ids))
            ORDER BY id ASC
            FOR UPDATE
            """,
            logger: logger
        )
        return try await decodeMaterials(rows)
    }

    func insertMaterial(_ m: Material) async throws {
        do {
            _ = try await conn.query(
                """
                INSERT INTO materials (
                    id, code, name, category, unit, rarity,
                    available_qty, reserved_qty, low_stock_threshold,
                    notes, created_at, updated_at
                ) VALUES (
                    \(m.id), \(m.code), \(m.name), \(m.category.rawValue), \(m.unit.rawValue), \(m.rarity.rawValue),
                    \(m.availableQty), \(m.reservedQty), \(m.lowStockThreshold),
                    \(m.notes), \(m.createdAt), \(m.updatedAt)
                )
                """,
                logger: logger
            )
        } catch let pgErr as PSQLError where pgErr.serverInfo?[.sqlState] == "23505" {
            throw DomainError.conflict("material code '\(m.code)' already exists")
        }
    }

    func updateMaterial(_ m: Material) async throws {
        _ = try await conn.query(
            """
            UPDATE materials
            SET name = \(m.name),
                rarity = \(m.rarity.rawValue),
                available_qty = \(m.availableQty),
                reserved_qty = \(m.reservedQty),
                low_stock_threshold = \(m.lowStockThreshold),
                notes = \(m.notes),
                updated_at = \(m.updatedAt)
            WHERE id = \(m.id)
            """,
            logger: logger
        )
    }

    func insertMovement(
        materialID: UUID,
        movementType: MovementType,
        deltaAvailable: Int64,
        deltaReserved: Int64,
        reservationID: UUID?,
        actorID: UUID?,
        reason: String,
        createdAt: Date
    ) async throws {
        _ = try await conn.query(
            """
            INSERT INTO stock_movements (
                material_id, movement_type, delta_available, delta_reserved,
                reservation_id, actor_id, reason, created_at
            ) VALUES (
                \(materialID), \(movementType.rawValue), \(deltaAvailable), \(deltaReserved),
                \(reservationID), \(actorID), \(reason), \(createdAt)
            )
            """,
            logger: logger
        )
    }

    func listMovements(materialID: UUID, limit: Int, offset: Int) async throws -> Page<StockMovement> {
        let countRows = try await conn.query(
            "SELECT COUNT(*) FROM stock_movements WHERE material_id = \(materialID)",
            logger: logger
        )
        var total: Int64 = 0
        for try await c in countRows.decode(Int64.self, context: .default) {
            total = c
        }
        if total == 0 {
            return Page(items: [], total: 0)
        }

        let rows = try await conn.query(
            """
            SELECT id, material_id, movement_type, delta_available, delta_reserved,
                   reservation_id, actor_id, reason, created_at
            FROM stock_movements
            WHERE material_id = \(materialID)
            ORDER BY id DESC
            LIMIT \(Int64(limit)) OFFSET \(Int64(offset))
            """,
            logger: logger
        )
        var items: [StockMovement] = []
        for try await (id, matID, rawType, dAvail, dRes, resID, actID, reason, createdAt)
            in rows.decode((Int64, UUID, String, Int64, Int64, UUID?, UUID?, String, Date).self, context: .default)
        {
            guard let mt = MovementType(rawValue: rawType) else {
                throw DomainError.internalError("corrupt movement_type '\(rawType)'")
            }
            items.append(
                StockMovement(
                    id: id,
                    materialID: matID,
                    movementType: mt,
                    deltaAvailable: dAvail,
                    deltaReserved: dRes,
                    reservationID: resID,
                    actorID: actID,
                    reason: reason,
                    createdAt: createdAt
                )
            )
        }
        return Page(items: items, total: total)
    }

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
        if total == 0 {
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

    func enqueueEvent(_ event: OutboundMaterialEvent) async throws {
        let payload = try MaterialEventCodec.encode(event)
        let bytes = ByteBuffer(data: payload)
        let meta = event.meta
        _ = try await conn.query(
            """
            INSERT INTO outbox_events (
                event_id, subject, correlation_id, payload, created_at, next_attempt_at
            ) VALUES (
                \(meta.eventID), \(event.subject), \(meta.correlationID), \(bytes), \(meta.occurredAt), \(meta.occurredAt)
            )
            """,
            logger: logger
        )
        await tracker.markEnqueued()
    }

    // MARK: - Row Decoders

    private func decodeMaterials(_ rows: PostgresRowSequence) async throws -> [Material] {
        var out: [Material] = []
        for try await (id, code, name, rawCat, rawUnit, rawRarity, avail, res, thresh, notes, createdAt, updatedAt)
            in rows.decode(
                (UUID, String, String, String, String, String, Int64, Int64, Int64, String, Date, Date).self,
                context: .default
            )
        {
            guard let cat = MaterialCategory(rawValue: rawCat),
                  let unit = MaterialUnit(rawValue: rawUnit),
                  let rarity = MaterialRarity(rawValue: rawRarity)
            else {
                throw DomainError.internalError("corrupt material enum values in db for \(id)")
            }
            out.append(
                Material(
                    id: id,
                    code: code,
                    name: name,
                    category: cat,
                    unit: unit,
                    rarity: rarity,
                    availableQty: avail,
                    reservedQty: res,
                    lowStockThreshold: thresh,
                    notes: notes,
                    createdAt: createdAt,
                    updatedAt: updatedAt
                )
            )
        }
        return out
    }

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
        if rawList.isEmpty { return [] }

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
