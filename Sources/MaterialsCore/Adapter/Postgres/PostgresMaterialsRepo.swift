import Foundation
import Logging
import PostgresNIO

extension PostgresMaterialsTx {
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
            whereClauses.append(
                lowStock ? "available_qty <= low_stock_threshold" : "available_qty > low_stock_threshold"
            )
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
        guard total > 0 else {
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

    // MARK: - Row Decoder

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
}
