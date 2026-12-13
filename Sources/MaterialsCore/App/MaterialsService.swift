import Foundation

public struct CreateMaterialInput: Sendable {
    public let code: String
    public let name: String
    public let category: MaterialCategory
    public let unit: MaterialUnit
    public let rarity: MaterialRarity
    public let initialQty: Int64
    public let lowStockThreshold: Int64
    public let notes: String

    public init(
        code: String,
        name: String,
        category: MaterialCategory,
        unit: MaterialUnit,
        rarity: MaterialRarity,
        initialQty: Int64 = 0,
        lowStockThreshold: Int64 = 5,
        notes: String = ""
    ) {
        self.code = code
        self.name = name
        self.category = category
        self.unit = unit
        self.rarity = rarity
        self.initialQty = initialQty
        self.lowStockThreshold = lowStockThreshold
        self.notes = notes
    }
}

public struct UpdateMaterialInput: Sendable {
    public let name: String?
    public let rarity: MaterialRarity?
    public let lowStockThreshold: Int64?
    public let notes: String?

    public init(
        name: String? = nil,
        rarity: MaterialRarity? = nil,
        lowStockThreshold: Int64? = nil,
        notes: String? = nil
    ) {
        self.name = name
        self.rarity = rarity
        self.lowStockThreshold = lowStockThreshold
        self.notes = notes
    }
}

public struct ReserveMaterialsOutput: Sendable, Equatable {
    public let reservation: Reservation
    public let alreadyExisted: Bool

    public init(reservation: Reservation, alreadyExisted: Bool) {
        self.reservation = reservation
        self.alreadyExisted = alreadyExisted
    }
}

public struct MaterialsService: Sendable {
    private let uow: any UnitOfWork
    private let clock: any Clock

    public init(uow: any UnitOfWork, clock: any Clock = SystemClock()) {
        self.uow = uow
        self.clock = clock
    }

    // MARK: - Dev Seed

    public func seedDefaultMaterialsIfEmpty() async throws -> Int {
        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let existing = try await tx.countMaterials()
            if existing > 0 {
                return 0
            }

            let defaults: [(String, String, MaterialCategory, MaterialUnit, MaterialRarity, Int64, Int64, String)] = [
                ("mithril_ingot", "Mithril Ingot", .metal, .ingot, .legendary, 12, 5, "True-silver forged from ancient veins of Khazad-dum."),
                ("star_iron_bar", "Star-Iron Bar", .metal, .bar, .rare, 30, 10, "Meteoric galvorn-grade ore suited for masterwork blades."),
                ("elven_silver", "Elven Silver", .metal, .ingot, .rare, 45, 15, "Refined Rivendell silver used for inlay, hilts, and rings."),
                ("mallorn_timber", "Mallorn Timber", .wood, .plank, .rare, 24, 8, "Golden-barked timber gifted from Lothlorien for bows and hafts."),
                ("noldorin_moonstone", "Noldorin Moonstone", .gem, .shard, .legendary, 6, 8, "Luminous gem shards prized for rune-inscribed artifacts."),
                ("ithildin_dust", "Ithildin Dust", .reagent, .gram, .rare, 80, 20, "Starlight-reactive powder for hidden elven inscriptions."),
            ]

            for (code, name, cat, unit, rarity, qty, threshold, notes) in defaults {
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
            return defaults.count
        }
    }

    // MARK: - REST Catalog & Audit Use Cases

    public func listMaterials(
        caller _: Claims,
        filter: ListMaterialsFilter
    ) async throws -> Page<Material> {
        var normalized = filter
        if normalized.limit == 0 {
            normalized.limit = 50
        }
        guard (1...100).contains(normalized.limit) else {
            throw DomainError.validation("limit must be between 1 and 100")
        }
        guard normalized.offset >= 0 else {
            throw DomainError.validation("offset must be greater than or equal to 0")
        }

        let finalFilter = normalized
        return try await uow.withinTransaction { tx in
            try await tx.listMaterials(filter: finalFilter)
        }
    }

    public func getMaterial(caller _: Claims, id: UUID) async throws -> Material {
        try await uow.withinTransaction { tx in
            guard let mat = try await tx.findMaterial(id: id) else {
                throw DomainError.notFound("material not found")
            }
            return mat
        }
    }

    public func createMaterial(
        caller: Claims,
        input: CreateMaterialInput,
        correlationID: String
    ) async throws -> Material {
        guard caller.canManageCatalog else {
            throw DomainError.forbidden("only steward or master_smith can create materials")
        }

        let code = input.code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard code.count >= 2, code.count <= 64,
              code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else {
            throw DomainError.validation("code must be 2..64 lowercase alphanumeric, '_' or '-' characters")
        }

        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120 else {
            throw DomainError.validation("name must be between 1 and 120 characters")
        }
        guard input.initialQty >= 0 else {
            throw DomainError.validation("initial_qty must be >= 0")
        }
        guard input.lowStockThreshold >= 0 else {
            throw DomainError.validation("low_stock_threshold must be >= 0")
        }
        let notes = input.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard notes.count <= 500 else {
            throw DomainError.validation("notes must be at most 500 characters")
        }

        let now = clock.now()
        let material = Material(
            id: UUID(),
            code: code,
            name: name,
            category: input.category,
            unit: input.unit,
            rarity: input.rarity,
            availableQty: input.initialQty,
            reservedQty: 0,
            lowStockThreshold: input.lowStockThreshold,
            notes: notes,
            createdAt: now,
            updatedAt: now
        )

        return try await uow.withinTransaction { tx in
            try await tx.insertMaterial(material)
            if material.availableQty > 0 {
                try await tx.insertMovement(
                    materialID: material.id,
                    movementType: .restock,
                    deltaAvailable: material.availableQty,
                    deltaReserved: 0,
                    reservationID: nil,
                    actorID: caller.identityID,
                    reason: "initial_stock",
                    createdAt: now
                )
            }
            try await tx.enqueueEvent(
                .created(
                    meta: EventMeta(occurredAt: now, correlationID: correlationID),
                    material: material
                )
            )
            if material.isLowStock {
                try await tx.enqueueEvent(
                    .lowStockDetected(
                        meta: EventMeta(occurredAt: now, correlationID: correlationID),
                        materialID: material.id,
                        code: material.code,
                        name: material.name,
                        availableQuantity: material.availableQty,
                        lowStockThreshold: material.lowStockThreshold
                    )
                )
            }
            return material
        }
    }

    public func updateMaterial(
        caller: Claims,
        id: UUID,
        input: UpdateMaterialInput
    ) async throws -> Material {
        guard caller.canManageCatalog else {
            throw DomainError.forbidden("only steward or master_smith can update materials")
        }

        if let name = input.name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 120 else {
                throw DomainError.validation("name must be between 1 and 120 characters")
            }
        }
        if let threshold = input.lowStockThreshold, threshold < 0 {
            throw DomainError.validation("low_stock_threshold must be >= 0")
        }
        if let notes = input.notes, notes.count > 500 {
            throw DomainError.validation("notes must be at most 500 characters")
        }

        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let locked = try await tx.findMaterialsForUpdate(ids: [id])
            guard var mat = locked.first else {
                throw DomainError.notFound("material not found")
            }

            var changed = false
            if let name = input.name?.trimmingCharacters(in: .whitespacesAndNewlines), mat.name != name {
                mat.name = name
                changed = true
            }
            if let rarity = input.rarity, mat.rarity != rarity {
                mat.rarity = rarity
                changed = true
            }
            if let threshold = input.lowStockThreshold, mat.lowStockThreshold != threshold {
                mat.lowStockThreshold = threshold
                changed = true
            }
            if let notes = input.notes?.trimmingCharacters(in: .whitespacesAndNewlines), mat.notes != notes {
                mat.notes = notes
                changed = true
            }

            if changed {
                mat.updatedAt = now
                try await tx.updateMaterial(mat)
            }
            return mat
        }
    }

    public func adjustStock(
        caller: Claims,
        materialID: UUID,
        movementType: MovementType,
        delta: Int64,
        reason: String,
        correlationID: String
    ) async throws -> Material {
        guard caller.canManageCatalog else {
            throw DomainError.forbidden("only steward or master_smith can adjust stock")
        }
        guard movementType == .restock || movementType == .adjustment else {
            throw DomainError.validation("movement_type must be 'restock' or 'adjustment'")
        }
        guard delta != 0 else {
            throw DomainError.validation("delta must not be 0")
        }
        if movementType == .restock && delta < 0 {
            throw DomainError.validation("restock delta must be positive")
        }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReason.isEmpty, trimmedReason.count <= 256 else {
            throw DomainError.validation("reason must be between 1 and 256 characters")
        }

        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let locked = try await tx.findMaterialsForUpdate(ids: [materialID])
            guard var mat = locked.first else {
                throw DomainError.notFound("material not found")
            }

            let wasLow = mat.isLowStock
            let nextAvailable = mat.availableQty + delta
            if nextAvailable < 0 {
                throw DomainError.insufficientStock(
                    materialID: mat.id,
                    requested: -delta,
                    available: mat.availableQty
                )
            }

            mat.availableQty = nextAvailable
            mat.updatedAt = now
            try await tx.updateMaterial(mat)
            try await tx.insertMovement(
                materialID: mat.id,
                movementType: movementType,
                deltaAvailable: delta,
                deltaReserved: 0,
                reservationID: nil,
                actorID: caller.identityID,
                reason: trimmedReason,
                createdAt: now
            )
            try await tx.enqueueEvent(
                .stockAdjusted(
                    meta: EventMeta(occurredAt: now, correlationID: correlationID),
                    materialID: mat.id,
                    code: mat.code,
                    movementType: movementType,
                    deltaAvailable: delta,
                    availableAfter: mat.availableQty,
                    reason: trimmedReason
                )
            )
            if !wasLow && mat.isLowStock {
                try await tx.enqueueEvent(
                    .lowStockDetected(
                        meta: EventMeta(occurredAt: now, correlationID: correlationID),
                        materialID: mat.id,
                        code: mat.code,
                        name: mat.name,
                        availableQuantity: mat.availableQty,
                        lowStockThreshold: mat.lowStockThreshold
                    )
                )
            }
            return mat
        }
    }

    public func listMovements(
        caller: Claims,
        materialID: UUID,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> Page<StockMovement> {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can view stock movement history")
        }
        let finalLimit = limit == 0 ? 50 : limit
        guard (1...100).contains(finalLimit) else {
            throw DomainError.validation("limit must be between 1 and 100")
        }
        guard offset >= 0 else {
            throw DomainError.validation("offset must be >= 0")
        }

        return try await uow.withinTransaction { tx in
            guard try await tx.findMaterial(id: materialID) != nil else {
                throw DomainError.notFound("material not found")
            }
            return try await tx.listMovements(materialID: materialID, limit: finalLimit, offset: offset)
        }
    }

    public func listReservations(
        caller: Claims,
        filter: ListReservationsFilter
    ) async throws -> Page<Reservation> {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can view reservations")
        }
        var normalized = filter
        if normalized.limit == 0 {
            normalized.limit = 50
        }
        guard (1...100).contains(normalized.limit) else {
            throw DomainError.validation("limit must be between 1 and 100")
        }
        guard normalized.offset >= 0 else {
            throw DomainError.validation("offset must be >= 0")
        }
        let finalFilter = normalized
        return try await uow.withinTransaction { tx in
            try await tx.listReservations(filter: finalFilter)
        }
    }

    // MARK: - Internal gRPC Stock Check & Atomic Reservations

    public func checkAvailability(
        caller: Claims,
        items: [ReservationItem]
    ) async throws -> [MaterialAvailabilityResult] {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can check internal stock availability")
        }
        guard !items.isEmpty else {
            throw DomainError.validation("at least one material item is required")
        }
        let merged = try mergeAndValidateItems(items)

        return try await uow.withinTransaction { tx in
            var results: [MaterialAvailabilityResult] = []
            results.reserveCapacity(merged.count)
            for item in merged {
                if let mat = try await tx.findMaterial(id: item.materialID) {
                    results.append(
                        MaterialAvailabilityResult(
                            materialID: item.materialID,
                            requestedQuantity: item.quantity,
                            availableQuantity: mat.availableQty,
                            sufficient: mat.availableQty >= item.quantity,
                            found: true
                        )
                    )
                } else {
                    results.append(
                        MaterialAvailabilityResult(
                            materialID: item.materialID,
                            requestedQuantity: item.quantity,
                            availableQuantity: 0,
                            sufficient: false,
                            found: false
                        )
                    )
                }
            }
            return results
        }
    }

    public func reserveMaterials(
        caller: Claims,
        reservationKey: String,
        commissionID: String,
        items: [ReservationItem],
        ttlSeconds: Int64?,
        reason: String,
        correlationID: String
    ) async throws -> ReserveMaterialsOutput {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can reserve materials")
        }
        let key = reservationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 128 else {
            throw DomainError.validation("reservation_key must be between 1 and 128 characters")
        }
        let commID = commissionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commID.isEmpty, commID.count <= 128 else {
            throw DomainError.validation("commission_id must be between 1 and 128 characters")
        }
        if let ttl = ttlSeconds, ttl < 0 {
            throw DomainError.validation("ttl_seconds must be >= 0")
        }
        let merged = try mergeAndValidateItems(items)
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = clock.now()
        let expiresAt: Date? = (ttlSeconds ?? 0) > 0 ? now.addingTimeInterval(TimeInterval(ttlSeconds!)) : nil

        return try await uow.withinTransaction { tx in
            // Idempotency check on reservation_key
            if let existing = try await tx.findReservation(key: key) {
                return ReserveMaterialsOutput(reservation: existing, alreadyExisted: true)
            }

            // Lock all materials in deterministic ascending UUID order to avoid deadlocks.
            let sortedIDs = merged.map(\.materialID).sorted { $0.uuidString < $1.uuidString }
            let locked = try await tx.findMaterialsForUpdate(ids: sortedIDs)
            var byID = Dictionary(uniqueKeysWithValues: locked.map { ($0.id, $0) })

            // All-or-nothing validation pass
            for item in merged {
                guard let mat = byID[item.materialID] else {
                    throw DomainError.notFound("material \(item.materialID) not found")
                }
                if mat.availableQty < item.quantity {
                    throw DomainError.insufficientStock(
                        materialID: mat.id,
                        requested: item.quantity,
                        available: mat.availableQty
                    )
                }
            }

            let reservation = Reservation(
                id: UUID(),
                reservationKey: key,
                commissionID: commID,
                status: .reserved,
                items: merged,
                expiresAt: expiresAt,
                reason: trimmedReason,
                createdBy: caller.identityID,
                createdAt: now,
                updatedAt: now,
                resolvedAt: nil
            )
            try await tx.insertReservation(reservation)

            var lowStockAlerts: [Material] = []
            for item in merged {
                var mat = byID[item.materialID]!
                let wasLow = mat.isLowStock
                mat.availableQty -= item.quantity
                mat.reservedQty += item.quantity
                mat.updatedAt = now
                try await tx.updateMaterial(mat)
                try await tx.insertMovement(
                    materialID: mat.id,
                    movementType: .reserve,
                    deltaAvailable: -item.quantity,
                    deltaReserved: item.quantity,
                    reservationID: reservation.id,
                    actorID: caller.identityID,
                    reason: trimmedReason.isEmpty ? "commission:\(commID)" : trimmedReason,
                    createdAt: now
                )
                if !wasLow && mat.isLowStock {
                    lowStockAlerts.append(mat)
                }
            }

            try await tx.enqueueEvent(
                .reserved(
                    meta: EventMeta(occurredAt: now, correlationID: correlationID),
                    reservationID: reservation.id,
                    reservationKey: reservation.reservationKey,
                    commissionID: reservation.commissionID,
                    items: reservation.items
                )
            )
            for mat in lowStockAlerts {
                try await tx.enqueueEvent(
                    .lowStockDetected(
                        meta: EventMeta(occurredAt: now, correlationID: correlationID),
                        materialID: mat.id,
                        code: mat.code,
                        name: mat.name,
                        availableQuantity: mat.availableQty,
                        lowStockThreshold: mat.lowStockThreshold
                    )
                )
            }

            return ReserveMaterialsOutput(reservation: reservation, alreadyExisted: false)
        }
    }

    public func consumeReservation(
        caller: Claims,
        reservationID: UUID,
        reason: String,
        correlationID: String
    ) async throws -> Reservation {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can consume reservations")
        }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = clock.now()

        return try await uow.withinTransaction { tx in
            guard var res = try await tx.findReservationForUpdate(id: reservationID) else {
                throw DomainError.notFound("reservation not found")
            }
            if res.status == .consumed {
                return res
            }
            guard res.status == .reserved else {
                throw DomainError.invalidReservationState(
                    "cannot consume reservation in status '\(res.status.rawValue)'"
                )
            }

            let sortedIDs = res.items.map(\.materialID).sorted { $0.uuidString < $1.uuidString }
            let locked = try await tx.findMaterialsForUpdate(ids: sortedIDs)
            var byID = Dictionary(uniqueKeysWithValues: locked.map { ($0.id, $0) })

            for item in res.items {
                guard var mat = byID[item.materialID] else {
                    throw DomainError.internalError("reserved material \(item.materialID) missing")
                }
                mat.reservedQty = max(0, mat.reservedQty - item.quantity)
                mat.updatedAt = now
                byID[item.materialID] = mat
                try await tx.updateMaterial(mat)
                try await tx.insertMovement(
                    materialID: mat.id,
                    movementType: .consume,
                    deltaAvailable: 0,
                    deltaReserved: -item.quantity,
                    reservationID: res.id,
                    actorID: caller.identityID,
                    reason: trimmedReason.isEmpty ? "consumed" : trimmedReason,
                    createdAt: now
                )
            }

            let finalReason = trimmedReason.isEmpty ? res.reason : trimmedReason
            try await tx.updateReservationStatus(
                id: res.id,
                status: .consumed,
                reason: finalReason,
                updatedAt: now,
                resolvedAt: now
            )
            res.status = .consumed
            res.reason = finalReason
            res.updatedAt = now
            res.resolvedAt = now

            try await tx.enqueueEvent(
                .consumed(
                    meta: EventMeta(occurredAt: now, correlationID: correlationID),
                    reservationID: res.id,
                    commissionID: res.commissionID,
                    items: res.items,
                    reason: finalReason
                )
            )
            return res
        }
    }

    public func releaseReservation(
        caller: Claims,
        reservationID: UUID,
        reason: String,
        correlationID: String
    ) async throws -> Reservation {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can release reservations")
        }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = clock.now()

        return try await uow.withinTransaction { tx in
            guard var res = try await tx.findReservationForUpdate(id: reservationID) else {
                throw DomainError.notFound("reservation not found")
            }
            if res.status == .released {
                return res
            }
            guard res.status == .reserved else {
                throw DomainError.invalidReservationState(
                    "cannot release reservation in status '\(res.status.rawValue)'"
                )
            }

            let sortedIDs = res.items.map(\.materialID).sorted { $0.uuidString < $1.uuidString }
            let locked = try await tx.findMaterialsForUpdate(ids: sortedIDs)
            var byID = Dictionary(uniqueKeysWithValues: locked.map { ($0.id, $0) })

            for item in res.items {
                guard var mat = byID[item.materialID] else {
                    throw DomainError.internalError("reserved material \(item.materialID) missing")
                }
                mat.reservedQty = max(0, mat.reservedQty - item.quantity)
                mat.availableQty += item.quantity
                mat.updatedAt = now
                byID[item.materialID] = mat
                try await tx.updateMaterial(mat)
                try await tx.insertMovement(
                    materialID: mat.id,
                    movementType: .release,
                    deltaAvailable: item.quantity,
                    deltaReserved: -item.quantity,
                    reservationID: res.id,
                    actorID: caller.identityID,
                    reason: trimmedReason.isEmpty ? "released" : trimmedReason,
                    createdAt: now
                )
            }

            let finalReason = trimmedReason.isEmpty ? res.reason : trimmedReason
            try await tx.updateReservationStatus(
                id: res.id,
                status: .released,
                reason: finalReason,
                updatedAt: now,
                resolvedAt: now
            )
            res.status = .released
            res.reason = finalReason
            res.updatedAt = now
            res.resolvedAt = now

            try await tx.enqueueEvent(
                .released(
                    meta: EventMeta(occurredAt: now, correlationID: correlationID),
                    reservationID: res.id,
                    commissionID: res.commissionID,
                    items: res.items,
                    reason: finalReason,
                    expired: false
                )
            )
            return res
        }
    }

    public func getReservation(
        caller: Claims,
        id: UUID?,
        key: String?
    ) async throws -> Reservation {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can view reservations")
        }
        return try await uow.withinTransaction { tx in
            if let id {
                guard let found = try await tx.findReservation(id: id) else {
                    throw DomainError.notFound("reservation not found")
                }
                return found
            }
            if let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let found = try await tx.findReservation(key: key.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw DomainError.notFound("reservation not found")
                }
                return found
            }
            throw DomainError.validation("either reservation_id or reservation_key is required")
        }
    }

    // MARK: - TTL Sweeper Use Case

    public func expireOverdueReservations(batchLimit: Int = 25) async throws -> Int {
        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let overdue = try await tx.findExpiredReservationsForUpdate(now: now, limit: batchLimit)
            if overdue.isEmpty {
                return 0
            }

            let allIDs = Set(overdue.flatMap { $0.items.map(\.materialID) })
                .sorted { $0.uuidString < $1.uuidString }
            let locked = try await tx.findMaterialsForUpdate(ids: allIDs)
            var byID = Dictionary(uniqueKeysWithValues: locked.map { ($0.id, $0) })

            for res in overdue {
                for item in res.items {
                    guard var mat = byID[item.materialID] else { continue }
                    mat.reservedQty = max(0, mat.reservedQty - item.quantity)
                    mat.availableQty += item.quantity
                    mat.updatedAt = now
                    byID[item.materialID] = mat
                    try await tx.updateMaterial(mat)
                    try await tx.insertMovement(
                        materialID: mat.id,
                        movementType: .expire,
                        deltaAvailable: item.quantity,
                        deltaReserved: -item.quantity,
                        reservationID: res.id,
                        actorID: nil,
                        reason: "reservation_expired",
                        createdAt: now
                    )
                }

                try await tx.updateReservationStatus(
                    id: res.id,
                    status: .expired,
                    reason: "reservation_expired",
                    updatedAt: now,
                    resolvedAt: now
                )
                try await tx.enqueueEvent(
                    .released(
                        meta: EventMeta(occurredAt: now, correlationID: "ttl-sweeper"),
                        reservationID: res.id,
                        commissionID: res.commissionID,
                        items: res.items,
                        reason: "reservation_expired",
                        expired: true
                    )
                )
            }
            return overdue.count
        }
    }

    private func mergeAndValidateItems(_ items: [ReservationItem]) throws -> [ReservationItem] {
        guard !items.isEmpty else {
            throw DomainError.validation("at least one material item is required")
        }
        var totals: [UUID: Int64] = [:]
        var order: [UUID] = []
        for item in items {
            guard item.quantity > 0 else {
                throw DomainError.validation("quantity for material \(item.materialID) must be > 0")
            }
            if totals[item.materialID] == nil {
                order.append(item.materialID)
            }
            totals[item.materialID, default: 0] += item.quantity
        }
        return order.map { ReservationItem(materialID: $0, quantity: totals[$0]!) }
    }
}
