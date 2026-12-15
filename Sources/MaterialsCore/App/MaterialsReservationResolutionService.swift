import Foundation

extension MaterialsService {
    // MARK: - Reservation Consumption, Release & TTL Expiration

    public func consumeReservation(
        caller: Claims,
        reservationID: UUID,
        reason: String,
        correlationID: String
    ) async throws -> Reservation {
        guard caller.isForgeStaff else {
            throw DomainError.forbidden("only forge staff can consume reservations")
        }
        return try await resolveReservation(
            callerID: caller.identityID,
            reservationID: reservationID,
            targetStatus: .consumed,
            movementType: .consume,
            returnToAvailable: false,
            defaultReason: "consumed",
            reason: reason,
            correlationID: correlationID
        )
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
        return try await resolveReservation(
            callerID: caller.identityID,
            reservationID: reservationID,
            targetStatus: .released,
            movementType: .release,
            returnToAvailable: true,
            defaultReason: "released",
            reason: reason,
            correlationID: correlationID
        )
    }

    public func expireOverdueReservations(batchLimit: Int = 25) async throws -> Int {
        let now = clock.now()
        return try await uow.withinTransaction { tx in
            let overdue = try await tx.findExpiredReservationsForUpdate(now: now, limit: batchLimit)
            guard !overdue.isEmpty else { return 0 }

            var byID = try await lockMaterialsByID(
                tx: tx,
                ids: overdue.flatMap { $0.items.map(\.materialID) }
            )

            for res in overdue {
                try await applyResolutionToMaterials(
                    tx: tx,
                    reservation: res,
                    lockedByID: &byID,
                    movementType: .expire,
                    returnToAvailable: true,
                    actorID: nil,
                    reason: "reservation_expired",
                    allowMissingMaterial: true,
                    now: now
                )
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

    // MARK: - Private Resolution Helpers

    private func resolveReservation(
        callerID: UUID,
        reservationID: UUID,
        targetStatus: ReservationStatus,
        movementType: MovementType,
        returnToAvailable: Bool,
        defaultReason: String,
        reason: String,
        correlationID: String
    ) async throws -> Reservation {
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = clock.now()

        return try await uow.withinTransaction { tx in
            guard var res = try await tx.findReservationForUpdate(id: reservationID) else {
                throw DomainError.notFound("reservation not found")
            }
            if res.status == targetStatus {
                return res
            }
            guard res.status == .reserved else {
                let verb = targetStatus == .consumed ? "consume" : "release"
                throw DomainError.invalidReservationState(
                    "cannot \(verb) reservation in status '\(res.status.rawValue)'"
                )
            }

            var byID = try await lockMaterialsByID(tx: tx, ids: res.items.map(\.materialID))
            try await applyResolutionToMaterials(
                tx: tx,
                reservation: res,
                lockedByID: &byID,
                movementType: movementType,
                returnToAvailable: returnToAvailable,
                actorID: callerID,
                reason: trimmedReason.isEmpty ? defaultReason : trimmedReason,
                allowMissingMaterial: false,
                now: now
            )

            let finalReason = trimmedReason.isEmpty ? res.reason : trimmedReason
            try await tx.updateReservationStatus(
                id: res.id,
                status: targetStatus,
                reason: finalReason,
                updatedAt: now,
                resolvedAt: now
            )
            res.status = targetStatus
            res.reason = finalReason
            res.updatedAt = now
            res.resolvedAt = now

            let meta = EventMeta(occurredAt: now, correlationID: correlationID)
            let event: OutboundMaterialEvent = targetStatus == .consumed
                ? .consumed(meta: meta, reservationID: res.id, commissionID: res.commissionID, items: res.items, reason: finalReason)
                : .released(meta: meta, reservationID: res.id, commissionID: res.commissionID, items: res.items, reason: finalReason, expired: false)
            try await tx.enqueueEvent(event)
            return res
        }
    }

    private func applyResolutionToMaterials(
        tx: any MaterialsTx,
        reservation: Reservation,
        lockedByID: inout [UUID: Material],
        movementType: MovementType,
        returnToAvailable: Bool,
        actorID: UUID?,
        reason: String,
        allowMissingMaterial: Bool,
        now: Date
    ) async throws {
        for item in reservation.items {
            guard var mat = lockedByID[item.materialID] else {
                if allowMissingMaterial { continue }
                throw DomainError.internalError("reserved material \(item.materialID) missing")
            }
            mat.reservedQty = max(0, mat.reservedQty - item.quantity)
            if returnToAvailable {
                mat.availableQty += item.quantity
            }
            mat.updatedAt = now
            lockedByID[item.materialID] = mat
            try await tx.updateMaterial(mat)
            try await tx.insertMovement(
                materialID: mat.id,
                movementType: movementType,
                deltaAvailable: returnToAvailable ? item.quantity : 0,
                deltaReserved: -item.quantity,
                reservationID: reservation.id,
                actorID: actorID,
                reason: reason,
                createdAt: now
            )
        }
    }
}
