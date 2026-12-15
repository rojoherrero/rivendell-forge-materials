import Foundation

extension MaterialsService {
    // MARK: - Stock Adjustments & Movement Audit Ledger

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
        let trimmedReason = try validateAdjustStockInput(
            movementType: movementType,
            delta: delta,
            reason: reason
        )

        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let locked = try await tx.findMaterialsForUpdate(ids: [materialID])
            guard var mat = locked.first else {
                throw DomainError.notFound("material not found")
            }

            let wasLow = mat.isLowStock
            let nextAvailable = mat.availableQty + delta
            guard nextAvailable >= 0 else {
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
                try await enqueueLowStockEvent(
                    tx: tx,
                    material: mat,
                    now: now,
                    correlationID: correlationID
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
        let pagination = try normalizePagination(limit: limit, offset: offset)

        return try await uow.withinTransaction { tx in
            guard try await tx.findMaterial(id: materialID) != nil else {
                throw DomainError.notFound("material not found")
            }
            return try await tx.listMovements(
                materialID: materialID,
                limit: pagination.limit,
                offset: pagination.offset
            )
        }
    }

    // MARK: - Private Validation Helper

    private func validateAdjustStockInput(
        movementType: MovementType,
        delta: Int64,
        reason: String
    ) throws -> String {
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
        return trimmedReason
    }
}
