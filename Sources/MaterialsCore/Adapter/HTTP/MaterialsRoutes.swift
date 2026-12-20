import Foundation
import Hummingbird
import Logging

public enum MaterialsHTTP {
    public static func buildRouter(
        service: MaterialsService,
        verifier: any TokenVerifier,
        readiness: any ReadinessChecker,
        logger: Logger = Logger(label: "materials.http")
    ) -> Router<MaterialsRequestContext> {
        let router = Router(context: MaterialsRequestContext.self)
        router.addMiddleware {
            HTTPTracingMiddleware()
            RequestIDAndLogMiddleware(logger: logger)
        }

        let handlers = MaterialsRouteHandlers(
            service: service,
            verifier: verifier,
            readiness: readiness,
            logger: logger
        )

        // System probes
        router.get("/healthz", use: handlers.healthz)
        router.get("/readyz", use: handlers.readyz)

        // Materials catalog & reservations (literal path registered before :material_id)
        router.get("/v1/materials", use: handlers.listMaterials)
        router.post("/v1/materials", use: handlers.createMaterial)
        router.get("/v1/materials/reservations", use: handlers.listReservations)
        router.get("/v1/materials/:material_id", use: handlers.getMaterial)
        router.patch("/v1/materials/:material_id", use: handlers.updateMaterial)
        router.post("/v1/materials/:material_id/adjustments", use: handlers.adjustStock)
        router.get("/v1/materials/:material_id/movements", use: handlers.listMovements)

        return router
    }
}

private struct MaterialsRouteHandlers: Sendable {
    let service: MaterialsService
    let verifier: any TokenVerifier
    let readiness: any ReadinessChecker
    let logger: Logger

    @Sendable
    func healthz(_: Request, _: MaterialsRequestContext) async -> Response {
        MaterialsHTTP.jsonResponse(status: .ok, body: HealthDTO(status: "ok"))
    }

    @Sendable
    func readyz(_: Request, ctx: MaterialsRequestContext) async -> Response {
        do {
            try await readiness.checkReady()
            return MaterialsHTTP.jsonResponse(status: .ok, body: HealthDTO(status: "ok"))
        } catch {
            logger.warning("readiness check failed", metadata: ["error": "\(error)", "request_id": "\(ctx.requestID)"])
            return MaterialsHTTP.jsonResponse(
                status: .serviceUnavailable,
                body: ErrorDTO(code: "service_unavailable", message: "dependencies are not ready", request_id: ctx.requestID)
            )
        }
    }

    @Sendable
    func listMaterials(_ request: Request, _: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let filter = try parseMaterialsFilter(request)
        let page = try await service.listMaterials(caller: claims, filter: filter)
        return MaterialsHTTP.jsonResponse(
            status: .ok,
            body: MaterialListDTO(items: page.items.map(MaterialDTO.init), total: page.total)
        )
    }

    @Sendable
    func createMaterial(_ request: Request, ctx: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let body: CreateMaterialDTO = try await MaterialsHTTP.decodeJSON(request: request)
        let created = try await service.createMaterial(
            caller: claims,
            input: CreateMaterialInput(
                code: body.code,
                name: body.name,
                category: body.category,
                unit: body.unit,
                rarity: body.rarity,
                initialQty: body.initial_qty ?? 0,
                lowStockThreshold: body.low_stock_threshold ?? 5,
                notes: body.notes ?? ""
            ),
            correlationID: ctx.requestID
        )
        return MaterialsHTTP.jsonResponse(status: .created, body: MaterialDTO(created))
    }

    @Sendable
    func listReservations(_ request: Request, _: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let filter = try parseReservationsFilter(request)
        let page = try await service.listReservations(caller: claims, filter: filter)
        return MaterialsHTTP.jsonResponse(
            status: .ok,
            body: ReservationListDTO(items: page.items.map(ReservationDTO.init), total: page.total)
        )
    }

    @Sendable
    func getMaterial(_ request: Request, ctx: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let id = try MaterialsHTTP.parseUUID(ctx.parameters.get("material_id"), field: "material_id")
        let mat = try await service.getMaterial(caller: claims, id: id)
        return MaterialsHTTP.jsonResponse(status: .ok, body: MaterialDTO(mat))
    }

    @Sendable
    func updateMaterial(_ request: Request, ctx: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let id = try MaterialsHTTP.parseUUID(ctx.parameters.get("material_id"), field: "material_id")
        let body: UpdateMaterialDTO = try await MaterialsHTTP.decodeJSON(request: request)
        guard body.name != nil || body.rarity != nil || body.low_stock_threshold != nil || body.notes != nil else {
            throw DomainError.validation("at least one updatable field must be provided")
        }
        let updated = try await service.updateMaterial(
            caller: claims,
            id: id,
            input: UpdateMaterialInput(
                name: body.name,
                rarity: body.rarity,
                lowStockThreshold: body.low_stock_threshold,
                notes: body.notes
            )
        )
        return MaterialsHTTP.jsonResponse(status: .ok, body: MaterialDTO(updated))
    }

    @Sendable
    func adjustStock(_ request: Request, ctx: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let id = try MaterialsHTTP.parseUUID(ctx.parameters.get("material_id"), field: "material_id")
        let body: AdjustStockDTO = try await MaterialsHTTP.decodeJSON(request: request)
        let updated = try await service.adjustStock(
            caller: claims,
            materialID: id,
            movementType: body.movement_type,
            delta: body.delta,
            reason: body.reason,
            correlationID: ctx.requestID
        )
        return MaterialsHTTP.jsonResponse(status: .ok, body: MaterialDTO(updated))
    }

    @Sendable
    func listMovements(_ request: Request, ctx: MaterialsRequestContext) async throws -> Response {
        let claims = try await MaterialsHTTP.authenticate(request: request, verifier: verifier)
        let id = try MaterialsHTTP.parseUUID(ctx.parameters.get("material_id"), field: "material_id")
        let limit = try MaterialsHTTP.parseIntParam(request, name: "limit", default: 50)
        let offset = try MaterialsHTTP.parseIntParam(request, name: "offset", default: 0)

        let page = try await service.listMovements(caller: claims, materialID: id, limit: limit, offset: offset)
        return MaterialsHTTP.jsonResponse(
            status: .ok,
            body: StockMovementListDTO(items: page.items.map(StockMovementDTO.init), total: page.total)
        )
    }

    // MARK: - Query Filter Parsers

    private func parseMaterialsFilter(_ request: Request) throws -> ListMaterialsFilter {
        let params = request.uri.queryParameters
        var filter = ListMaterialsFilter()
        if let rawCat = params["category"].map(String.init), !rawCat.isEmpty {
            guard let cat = MaterialCategory(rawValue: rawCat) else {
                throw DomainError.validation("invalid category: \(rawCat)")
            }
            filter.category = cat
        }
        if let rawRarity = params["rarity"].map(String.init), !rawRarity.isEmpty {
            guard let rarity = MaterialRarity(rawValue: rawRarity) else {
                throw DomainError.validation("invalid rarity: \(rawRarity)")
            }
            filter.rarity = rarity
        }
        if let rawLow = params["low_stock"].map(String.init), !rawLow.isEmpty {
            switch rawLow.lowercased() {
            case "true", "1": filter.lowStockOnly = true
            case "false", "0": filter.lowStockOnly = false
            default: throw DomainError.validation("invalid low_stock boolean: \(rawLow)")
            }
        }
        filter.limit = try MaterialsHTTP.parseIntParam(request, name: "limit", default: 50)
        filter.offset = try MaterialsHTTP.parseIntParam(request, name: "offset", default: 0)
        return filter
    }

    private func parseReservationsFilter(_ request: Request) throws -> ListReservationsFilter {
        let params = request.uri.queryParameters
        var filter = ListReservationsFilter()
        if let rawStatus = params["status"].map(String.init), !rawStatus.isEmpty {
            guard let st = ReservationStatus(rawValue: rawStatus) else {
                throw DomainError.validation("invalid status: \(rawStatus)")
            }
            filter.status = st
        }
        if let comm = params["commission_id"].map(String.init), !comm.isEmpty {
            filter.commissionID = comm
        }
        filter.limit = try MaterialsHTTP.parseIntParam(request, name: "limit", default: 50)
        filter.offset = try MaterialsHTTP.parseIntParam(request, name: "offset", default: 0)
        return filter
    }
}
