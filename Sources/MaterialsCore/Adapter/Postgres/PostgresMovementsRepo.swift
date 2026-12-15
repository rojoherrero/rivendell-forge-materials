import Foundation
import Logging
import PostgresNIO

extension PostgresMaterialsTx {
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
        guard total > 0 else {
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
}
