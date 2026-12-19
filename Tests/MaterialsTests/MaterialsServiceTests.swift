import Foundation
import Testing
@testable import MaterialsCore

@Suite("Materials Service")
struct MaterialsServiceTests {
    private func makeFixture() -> (MaterialsService, InMemoryMaterialsUoW, FakeClock) {
        let uow = InMemoryMaterialsUoW()
        let clock = FakeClock()
        return (MaterialsService(uow: uow, clock: clock), uow, clock)
    }

    @Test func seedDefaultMaterialsIsIdempotent() async throws {
        let (svc, uow, _) = makeFixture()

        let first = try await svc.seedDefaultMaterialsIfEmpty()
        #expect(first == 6)
        #expect(uow.snapshot().movements.count == 6)

        let second = try await svc.seedDefaultMaterialsIfEmpty()
        #expect(second == 0)
        #expect(uow.snapshot().materials.count == 6)
    }

    @Test func catalogCreateUpdateAndValidationGuards() async throws {
        let (svc, uow, clock) = makeFixture()
        let steward = makeClaims(roles: [.steward])
        let smith = makeClaims(roles: [.smith])

        // Non-manager rejected
        await #expect(throws: DomainError.forbidden("only steward or master_smith can create materials")) {
            _ = try await svc.createMaterial(
                caller: smith,
                input: CreateMaterialInput(code: "iron", name: "Iron", category: .metal, unit: .bar, rarity: .common),
                correlationID: "r1"
            )
        }

        // Validation guards
        for badInput in [
            CreateMaterialInput(code: "x", name: "Short", category: .metal, unit: .bar, rarity: .common),
            CreateMaterialInput(code: "bad code!", name: "Bad", category: .metal, unit: .bar, rarity: .common),
            CreateMaterialInput(code: "ok_code", name: "   ", category: .metal, unit: .bar, rarity: .common),
            CreateMaterialInput(code: "ok_code", name: "Neg", category: .metal, unit: .bar, rarity: .common, initialQty: -1),
            CreateMaterialInput(code: "ok_code", name: "NegTh", category: .metal, unit: .bar, rarity: .common, lowStockThreshold: -1),
            CreateMaterialInput(code: "ok_code", name: "Notes", category: .metal, unit: .bar, rarity: .common, notes: String(repeating: "a", count: 501)),
        ] {
            await #expect(throws: DomainError.self) {
                _ = try await svc.createMaterial(caller: steward, input: badInput, correlationID: "val")
            }
        }

        // Zero-qty material emits created + lowStockDetected without restock movement
        let emptyMat = try await svc.createMaterial(
            caller: steward,
            input: CreateMaterialInput(
                code: "Mithril_Dust",
                name: "  Mithril Dust  ",
                category: .reagent,
                unit: .gram,
                rarity: .legendary,
                initialQty: 0,
                lowStockThreshold: 5,
                notes: "  rare  "
            ),
            correlationID: "c-empty"
        )
        #expect(emptyMat.code == "mithril_dust")
        #expect(emptyMat.name == "Mithril Dust")
        #expect(emptyMat.notes == "rare")
        #expect(emptyMat.isLowStock)
        #expect(uow.snapshot().movements.isEmpty)
        #expect(uow.snapshot().outbox.map(\.subject) == [
            "forge.materials.v1.created",
            "forge.materials.v1.low_stock_detected",
        ])

        // Update metadata (no-op vs actual change + validation + notFound + forbidden)
        let unchanged = try await svc.updateMaterial(
            caller: steward,
            id: emptyMat.id,
            input: UpdateMaterialInput(name: "Mithril Dust", rarity: .legendary, lowStockThreshold: 5, notes: "rare")
        )
        #expect(unchanged.updatedAt == emptyMat.updatedAt)

        clock.advance(seconds: 10)
        let updated = try await svc.updateMaterial(
            caller: steward,
            id: emptyMat.id,
            input: UpdateMaterialInput(name: "Starlight Dust", rarity: .rare, lowStockThreshold: 2, notes: "Vault B")
        )
        #expect(updated.name == "Starlight Dust")
        #expect(updated.rarity == .rare)
        #expect(updated.lowStockThreshold == 2)
        #expect(updated.notes == "Vault B")
        #expect(updated.updatedAt > emptyMat.updatedAt)

        await #expect(throws: DomainError.forbidden("only steward or master_smith can update materials")) {
            _ = try await svc.updateMaterial(caller: smith, id: emptyMat.id, input: UpdateMaterialInput(name: "Nope"))
        }
        await #expect(throws: DomainError.notFound("material not found")) {
            _ = try await svc.updateMaterial(caller: steward, id: UUID(), input: UpdateMaterialInput(name: "Missing"))
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.updateMaterial(caller: steward, id: emptyMat.id, input: UpdateMaterialInput(name: " "))
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.updateMaterial(caller: steward, id: emptyMat.id, input: UpdateMaterialInput(lowStockThreshold: -1))
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.updateMaterial(caller: steward, id: emptyMat.id, input: UpdateMaterialInput(notes: String(repeating: "z", count: 501)))
        }
    }

    @Test func listMaterialsGetMaterialAndPaginationValidation() async throws {
        let (svc, _, _) = makeFixture()
        _ = try await svc.seedDefaultMaterialsIfEmpty()
        let patron = makeClaims(roles: [.patron])

        let defaultLimit = try await svc.listMaterials(
            caller: patron,
            filter: ListMaterialsFilter(category: .metal, limit: 0, offset: 0)
        )
        #expect(defaultLimit.total == 3)

        await #expect(throws: DomainError.validation("limit must be between 1 and 100")) {
            _ = try await svc.listMaterials(caller: patron, filter: ListMaterialsFilter(limit: 101, offset: 0))
        }
        await #expect(throws: DomainError.validation("offset must be greater than or equal to 0")) {
            _ = try await svc.listMaterials(caller: patron, filter: ListMaterialsFilter(limit: 10, offset: -1))
        }
        await #expect(throws: DomainError.notFound("material not found")) {
            _ = try await svc.getMaterial(caller: patron, id: UUID())
        }
    }

    @Test func stockAdjustmentsAndMovementsValidationAndLowStockCrossing() async throws {
        let (svc, uow, _) = makeFixture()
        let steward = makeClaims(roles: [.steward])
        let smith = makeClaims(roles: [.smith])
        let patron = makeClaims(roles: [.patron])

        let mat = try await svc.createMaterial(
            caller: steward,
            input: CreateMaterialInput(
                code: "mithril_ingot",
                name: "Mithril Ingot",
                category: .metal,
                unit: .ingot,
                rarity: .legendary,
                initialQty: 10,
                lowStockThreshold: 5
            ),
            correlationID: "req-1"
        )

        // Validation & RBAC failures
        await #expect(throws: DomainError.forbidden("only steward or master_smith can adjust stock")) {
            _ = try await svc.adjustStock(caller: smith, materialID: mat.id, movementType: .restock, delta: 1, reason: "x", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.adjustStock(caller: steward, materialID: mat.id, movementType: .reserve, delta: 1, reason: "x", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.adjustStock(caller: steward, materialID: mat.id, movementType: .adjustment, delta: 0, reason: "x", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.adjustStock(caller: steward, materialID: mat.id, movementType: .restock, delta: -2, reason: "x", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.adjustStock(caller: steward, materialID: mat.id, movementType: .restock, delta: 2, reason: "  ", correlationID: "r")
        }
        await #expect(throws: DomainError.notFound("material not found")) {
            _ = try await svc.adjustStock(caller: steward, materialID: UUID(), movementType: .restock, delta: 2, reason: "ok", correlationID: "r")
        }
        await #expect(throws: DomainError.insufficientStock(materialID: mat.id, requested: 11, available: 10)) {
            _ = try await svc.adjustStock(caller: steward, materialID: mat.id, movementType: .adjustment, delta: -11, reason: "too much", correlationID: "r")
        }

        // Crossing threshold emits stockAdjusted + lowStockDetected
        let lowered = try await svc.adjustStock(
            caller: steward,
            materialID: mat.id,
            movementType: .adjustment,
            delta: -6,
            reason: "Audit recount",
            correlationID: "req-2"
        )
        #expect(lowered.availableQty == 4)
        #expect(lowered.isLowStock)
        #expect(uow.snapshot().outbox.map(\.subject) == [
            "forge.materials.v1.created",
            "forge.materials.v1.stock_adjusted",
            "forge.materials.v1.low_stock_detected",
        ])

        // Movements RBAC, notFound, and default limit=0
        await #expect(throws: DomainError.forbidden("only forge staff can view stock movement history")) {
            _ = try await svc.listMovements(caller: patron, materialID: mat.id)
        }
        await #expect(throws: DomainError.notFound("material not found")) {
            _ = try await svc.listMovements(caller: smith, materialID: UUID())
        }
        let movements = try await svc.listMovements(caller: smith, materialID: mat.id, limit: 0, offset: 0)
        #expect(movements.total == 2)
        #expect(movements.items[0].movementType == .adjustment)
    }

    @Test func availabilityCheckAndReservationLifecycleEdgeCases() async throws {
        let (svc, uow, clock) = makeFixture()
        let master = makeClaims(roles: [.masterSmith])
        let patron = makeClaims(roles: [.patron])

        let m1 = try await svc.createMaterial(
            caller: master,
            input: CreateMaterialInput(code: "mithril", name: "Mithril", category: .metal, unit: .ingot, rarity: .legendary, initialQty: 10, lowStockThreshold: 4),
            correlationID: "c1"
        )
        let m2 = try await svc.createMaterial(
            caller: master,
            input: CreateMaterialInput(code: "timber", name: "Mallorn", category: .wood, unit: .plank, rarity: .rare, initialQty: 3, lowStockThreshold: 1),
            correlationID: "c2"
        )
        let missingID = UUID()

        // checkAvailability merges duplicates and reports missing materials cleanly
        let avail = try await svc.checkAvailability(
            caller: master,
            items: [
                ReservationItem(materialID: m1.id, quantity: 3),
                ReservationItem(materialID: m1.id, quantity: 4),
                ReservationItem(materialID: missingID, quantity: 1),
            ]
        )
        #expect(avail.count == 2)
        #expect(avail[0].requestedQuantity == 7)
        #expect(avail[0].sufficient)
        #expect(avail[0].found)
        #expect(!avail[1].found)
        #expect(!avail[1].sufficient)

        await #expect(throws: DomainError.self) {
            _ = try await svc.checkAvailability(caller: patron, items: [ReservationItem(materialID: m1.id, quantity: 1)])
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.checkAvailability(caller: master, items: [])
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.checkAvailability(caller: master, items: [ReservationItem(materialID: m1.id, quantity: 0)])
        }

        // Validation guards on reserveMaterials
        await #expect(throws: DomainError.self) {
            _ = try await svc.reserveMaterials(caller: patron, reservationKey: "k", commissionID: "c", items: [ReservationItem(materialID: m1.id, quantity: 1)], ttlSeconds: nil, reason: "", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.reserveMaterials(caller: master, reservationKey: " ", commissionID: "c", items: [ReservationItem(materialID: m1.id, quantity: 1)], ttlSeconds: nil, reason: "", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.reserveMaterials(caller: master, reservationKey: "k", commissionID: " ", items: [ReservationItem(materialID: m1.id, quantity: 1)], ttlSeconds: nil, reason: "", correlationID: "r")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.reserveMaterials(caller: master, reservationKey: "k", commissionID: "c", items: [ReservationItem(materialID: m1.id, quantity: 1)], ttlSeconds: -5, reason: "", correlationID: "r")
        }
        await #expect(throws: DomainError.notFound("material \(missingID) not found")) {
            _ = try await svc.reserveMaterials(caller: master, reservationKey: "k-miss", commissionID: "c", items: [ReservationItem(materialID: missingID, quantity: 1)], ttlSeconds: nil, reason: "", correlationID: "r")
        }

        // All-or-nothing insufficient stock leaves m1 untouched
        await #expect(throws: DomainError.insufficientStock(materialID: m2.id, requested: 4, available: 3)) {
            _ = try await svc.reserveMaterials(
                caller: master,
                reservationKey: "k-fail",
                commissionID: "comm-fail",
                items: [
                    ReservationItem(materialID: m1.id, quantity: 4),
                    ReservationItem(materialID: m2.id, quantity: 4),
                ],
                ttlSeconds: 60,
                reason: "",
                correlationID: "c3"
            )
        }
        #expect((try await svc.getMaterial(caller: master, id: m1.id)).availableQty == 10)

        // Reserve crossing low-stock threshold + empty reason fallback
        let res1 = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "comm:101",
            commissionID: "comm-101",
            items: [ReservationItem(materialID: m1.id, quantity: 7)],
            ttlSeconds: 60,
            reason: "",
            correlationID: "c4"
        )
        #expect(!res1.alreadyExisted)
        #expect(uow.snapshot().outbox.contains { $0.subject == "forge.materials.v1.low_stock_detected" })

        // Idempotent retry
        let res1Dup = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "comm:101",
            commissionID: "comm-101",
            items: [ReservationItem(materialID: m1.id, quantity: 7)],
            ttlSeconds: 60,
            reason: "retry",
            correlationID: "c4"
        )
        #expect(res1Dup.alreadyExisted)
        #expect(res1Dup.reservation.id == res1.reservation.id)

        // List & Get reservation (by id, by key, validation, notFound, RBAC)
        let listed = try await svc.listReservations(caller: master, filter: ListReservationsFilter(status: .reserved, limit: 0, offset: 0))
        #expect(listed.total == 1)
        await #expect(throws: DomainError.self) {
            _ = try await svc.listReservations(caller: patron, filter: ListReservationsFilter())
        }
        #expect((try await svc.getReservation(caller: master, id: res1.reservation.id, key: nil)).id == res1.reservation.id)
        #expect((try await svc.getReservation(caller: master, id: nil, key: "comm:101")).id == res1.reservation.id)
        await #expect(throws: DomainError.self) {
            _ = try await svc.getReservation(caller: patron, id: res1.reservation.id, key: nil)
        }
        await #expect(throws: DomainError.notFound("reservation not found")) {
            _ = try await svc.getReservation(caller: master, id: UUID(), key: nil)
        }
        await #expect(throws: DomainError.notFound("reservation not found")) {
            _ = try await svc.getReservation(caller: master, id: nil, key: "unknown")
        }
        await #expect(throws: DomainError.validation("either reservation_id or reservation_key is required")) {
            _ = try await svc.getReservation(caller: master, id: nil, key: "  ")
        }

        // Consume + idempotent re-consume + release rejected after consume
        let consumed = try await svc.consumeReservation(caller: master, reservationID: res1.reservation.id, reason: "", correlationID: "c5")
        #expect(consumed.status == .consumed)
        let consumedAgain = try await svc.consumeReservation(caller: master, reservationID: res1.reservation.id, reason: "again", correlationID: "c5")
        #expect(consumedAgain.status == .consumed)
        await #expect(throws: DomainError.invalidReservationState("cannot release reservation in status 'consumed'")) {
            _ = try await svc.releaseReservation(caller: master, reservationID: res1.reservation.id, reason: "late", correlationID: "c6")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.consumeReservation(caller: patron, reservationID: res1.reservation.id, reason: "", correlationID: "c6")
        }
        await #expect(throws: DomainError.notFound("reservation not found")) {
            _ = try await svc.consumeReservation(caller: master, reservationID: UUID(), reason: "", correlationID: "c6")
        }

        // Release + idempotent re-release + consume rejected after release
        let res2 = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "comm:202",
            commissionID: "comm-202",
            items: [ReservationItem(materialID: m2.id, quantity: 2)],
            ttlSeconds: nil,
            reason: "hold",
            correlationID: "c7"
        )
        let released = try await svc.releaseReservation(caller: master, reservationID: res2.reservation.id, reason: "cancelled", correlationID: "c8")
        #expect(released.status == .released)
        let releasedAgain = try await svc.releaseReservation(caller: master, reservationID: res2.reservation.id, reason: "", correlationID: "c8")
        #expect(releasedAgain.status == .released)
        await #expect(throws: DomainError.invalidReservationState("cannot consume reservation in status 'released'")) {
            _ = try await svc.consumeReservation(caller: master, reservationID: res2.reservation.id, reason: "too late", correlationID: "c9")
        }
        await #expect(throws: DomainError.self) {
            _ = try await svc.releaseReservation(caller: patron, reservationID: res2.reservation.id, reason: "", correlationID: "c9")
        }

        // Expiration: none overdue -> 0, then advance past TTL -> 1 expired & stock restored
        #expect(try await svc.expireOverdueReservations() == 0)
        let res3 = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "comm:303",
            commissionID: "comm-303",
            items: [ReservationItem(materialID: m2.id, quantity: 2)],
            ttlSeconds: 30,
            reason: "temp",
            correlationID: "c10"
        )
        clock.advance(seconds: 31)
        #expect(try await svc.expireOverdueReservations() == 1)
        #expect((try await svc.getMaterial(caller: master, id: m2.id)).availableQty == 3)
        #expect((try await svc.getReservation(caller: master, id: res3.reservation.id, key: nil)).status == .expired)

        // Missing reserved material error branch during consume
        let res4 = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "comm:404",
            commissionID: "comm-404",
            items: [ReservationItem(materialID: m2.id, quantity: 1)],
            ttlSeconds: nil,
            reason: "hold",
            correlationID: "c11"
        )
        uow.mutateState { $0.materials.removeValue(forKey: m2.id) }
        await #expect(throws: DomainError.internalError("reserved material \(m2.id) missing")) {
            _ = try await svc.consumeReservation(caller: master, reservationID: res4.reservation.id, reason: "x", correlationID: "c12")
        }
    }

    @Test func defaultReservationTTLAppliesOnlyWhenCallerOmitsTTL() async throws {
        let uow = InMemoryMaterialsUoW()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = FakeClock(now)
        let svc = MaterialsService(uow: uow, clock: clock, defaultReservationTTLSeconds: 900)
        let master = makeClaims(roles: [.masterSmith])

        let mat = try await svc.createMaterial(
            caller: makeClaims(roles: [.steward]),
            input: CreateMaterialInput(code: "iron", name: "Iron", category: .metal, unit: .ingot, rarity: .common, initialQty: 10, lowStockThreshold: 1),
            correlationID: "ttl-1"
        )

        let defaulted = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "ttl-default",
            commissionID: "c-ttl",
            items: [ReservationItem(materialID: mat.id, quantity: 2)],
            ttlSeconds: nil,
            reason: "auto ttl",
            correlationID: "ttl-2"
        )
        #expect(defaulted.reservation.expiresAt == now.addingTimeInterval(900))

        let explicitNoExpiry = try await svc.reserveMaterials(
            caller: master,
            reservationKey: "ttl-zero",
            commissionID: "c-ttl",
            items: [ReservationItem(materialID: mat.id, quantity: 2)],
            ttlSeconds: 0,
            reason: "explicit none",
            correlationID: "ttl-3"
        )
        #expect(explicitNoExpiry.reservation.expiresAt == nil)
    }
}
