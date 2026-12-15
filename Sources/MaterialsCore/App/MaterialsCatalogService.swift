import Foundation

extension MaterialsService {
    // MARK: - Catalog Read & Metadata CRUD

    public func listMaterials(
        caller _: Claims,
        filter: ListMaterialsFilter
    ) async throws -> Page<Material> {
        let pagination = try normalizePagination(limit: filter.limit, offset: filter.offset)
        var finalFilter = filter
        finalFilter.limit = pagination.limit
        finalFilter.offset = pagination.offset

        return try await uow.withinTransaction { [finalFilter] tx in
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

        let validated = try validateCreateInput(input)
        let now = clock.now()
        let material = Material(
            id: UUID(),
            code: validated.code,
            name: validated.name,
            category: input.category,
            unit: input.unit,
            rarity: input.rarity,
            availableQty: input.initialQty,
            reservedQty: 0,
            lowStockThreshold: input.lowStockThreshold,
            notes: validated.notes,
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
                try await enqueueLowStockEvent(
                    tx: tx,
                    material: material,
                    now: now,
                    correlationID: correlationID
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
        try validateUpdateInput(input)

        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let locked = try await tx.findMaterialsForUpdate(ids: [id])
            guard var mat = locked.first else {
                throw DomainError.notFound("material not found")
            }

            if applyMaterialUpdates(input, to: &mat, now: now) {
                try await tx.updateMaterial(mat)
            }
            return mat
        }
    }

    // MARK: - Private Validation & Patch Helpers

    private func validateCreateInput(_ input: CreateMaterialInput) throws -> (code: String, name: String, notes: String) {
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
        return (code, name, notes)
    }

    private func validateUpdateInput(_ input: UpdateMaterialInput) throws {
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
    }

    private func applyMaterialUpdates(_ input: UpdateMaterialInput, to mat: inout Material, now: Date) -> Bool {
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
        }
        return changed
    }
}
