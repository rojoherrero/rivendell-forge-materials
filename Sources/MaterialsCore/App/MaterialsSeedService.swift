import Foundation

extension MaterialsService {
    // MARK: - Dev Starter Catalog Seed

    private static let starterCatalog: [(String, String, MaterialCategory, MaterialUnit, MaterialRarity, Int64, Int64, String)] = [
        ("mithril_ingot", "Mithril Ingot", .metal, .ingot, .legendary, 12, 5, "True-silver forged from ancient veins of Khazad-dum."),
        ("star_iron_bar", "Star-Iron Bar", .metal, .bar, .rare, 30, 10, "Meteoric galvorn-grade ore suited for masterwork blades."),
        ("elven_silver", "Elven Silver", .metal, .ingot, .rare, 45, 15, "Refined Rivendell silver used for inlay, hilts, and rings."),
        ("mallorn_timber", "Mallorn Timber", .wood, .plank, .rare, 24, 8, "Golden-barked timber gifted from Lothlorien for bows and hafts."),
        ("noldorin_moonstone", "Noldorin Moonstone", .gem, .shard, .legendary, 6, 8, "Luminous gem shards prized for rune-inscribed artifacts."),
        ("ithildin_dust", "Ithildin Dust", .reagent, .gram, .rare, 80, 20, "Starlight-reactive powder for hidden elven inscriptions."),
    ]

    public func seedDefaultMaterialsIfEmpty() async throws -> Int {
        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let existing = try await tx.countMaterials()
            guard existing == 0 else { return 0 }

            for (code, name, cat, unit, rarity, qty, threshold, notes) in Self.starterCatalog {
                let mat = Material(
                    id: UUID(),
                    code: code,
                    name: name,
                    category: cat,
                    unit: unit,
                    rarity: rarity,
                    availableQty: qty,
                    reservedQty: 0,
                    lowStockThreshold: threshold,
                    notes: notes,
                    createdAt: now,
                    updatedAt: now
                )
                try await tx.insertMaterial(mat)
                if qty > 0 {
                    try await tx.insertMovement(
                        materialID: mat.id,
                        movementType: .restock,
                        deltaAvailable: qty,
                        deltaReserved: 0,
                        reservationID: nil,
                        actorID: nil,
                        reason: "initial_seed_catalog",
                        createdAt: now
                    )
                }
            }
            return Self.starterCatalog.count
        }
    }
}
