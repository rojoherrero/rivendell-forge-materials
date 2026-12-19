import Foundation

extension MaterialsService {
    // MARK: - Reservations Listing, Lookup & Availability

    public func listReservations(
        caller: Claims,
        filter: ListReservationsFilter
    ) async throws -> Page<Reservation> {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can view reservations")
        }
        let pagination = try normalizePagination(limit: filter.limit, offset: filter.offset)
        var finalFilter = filter
        finalFilter.limit = pagination.limit
        finalFilter.offset = pagination.offset

        return try await uow.withinTransaction { [finalFilter] tx in
            try await tx.listReservations(filter: finalFilter)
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
            let trimmedKey = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedKey.isEmpty else {
                throw DomainError.validation("either reservation_id or reservation_key is required")
            }
            guard let found = try await tx.findReservation(key: trimmedKey) else {
                throw DomainError.notFound("reservation not found")
            }
            return found
        }
    }

    public func checkAvailability(
        caller: Claims,
        items: [ReservationItem]
    ) async throws -> [MaterialAvailabilityResult] {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can check internal stock availability")
        }
        let merged = try mergeAndValidateItems(items)

        return try await uow.withinTransaction { tx in
            var results: [MaterialAvailabilityResult] = []
            results.reserveCapacity(merged.count)
            for item in merged {
                let mat = try await tx.findMaterial(id: item.materialID)
                let avail = mat?.availableQty ?? 0
                results.append(
                    MaterialAvailabilityResult(
                        materialID: item.materialID,
                        requestedQuantity: item.quantity,
                        availableQuantity: avail,
                        sufficient: mat != nil && avail >= item.quantity,
                        found: mat != nil
                    )
                )
            }
            return results
        }
    }

    // MARK: - Atomic Reservation Creation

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
        let effectiveTTL: Int64? = ttlSeconds ?? (defaultReservationTTLSeconds > 0 ? defaultReservationTTLSeconds : nil)
        let expiresAt: Date? = effectiveTTL.flatMap { $0 > 0 ? now.addingTimeInterval(TimeInterval($0)) : nil }

        return try await uow.withinTransaction { tx in
            if let existing = try await tx.findReservation(key: key) {
                return ReserveMaterialsOutput(reservation: existing, alreadyExisted: true)
            }

            let byID = try await lockMaterialsByID(tx: tx, ids: merged.map(\.materialID))
            try validateStockAvailability(items: merged, lockedByID: byID)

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

            let lowStockAlerts = try await deductMaterialsForReservation(
                tx: tx,
                reservation: reservation,
                lockedByID: byID,
                actorID: caller.identityID,
                now: now
            )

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
                try await enqueueLowStockEvent(tx: tx, material: mat, now: now, correlationID: correlationID)
            }

            return ReserveMaterialsOutput(reservation: reservation, alreadyExisted: false)
        }
    }

    // MARK: - Private Reservation Creation Helpers

    private func validateStockAvailability(
        items: [ReservationItem],
        lockedByID: [UUID: Material]
    ) throws {
        for item in items {
            guard let mat = lockedByID[item.materialID] else {
                throw DomainError.notFound("material \(item.materialID) not found")
            }
            guard mat.availableQty >= item.quantity else {
                throw DomainError.insufficientStock(
                    materialID: mat.id,
                    requested: item.quantity,
                    available: mat.availableQty
                )
            }
        }
    }

    private func deductMaterialsForReservation(
        tx: any MaterialsTx,
        reservation: Reservation,
        lockedByID: [UUID: Material],
        actorID: UUID,
        now: Date
    ) async throws -> [Material] {
        var lowStockAlerts: [Material] = []
        let movementReason = reservation.reason.isEmpty
            ? "commission:\(reservation.commissionID)"
            : reservation.reason

        for item in reservation.items {
            var mat = lockedByID[item.materialID]!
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
                actorID: actorID,
                reason: movementReason,
                createdAt: now
            )
            if !wasLow && mat.isLowStock {
                lowStockAlerts.append(mat)
            }
        }
        return lowStockAlerts
    }
}
