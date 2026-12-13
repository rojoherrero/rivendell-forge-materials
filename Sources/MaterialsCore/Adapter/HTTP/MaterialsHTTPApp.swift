import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

// MARK: - Request Context & Middleware

public struct MaterialsRequestContext: RequestContext {
    public var coreContext: CoreRequestContextStorage
    public var requestID: String = ""

    public init(source: Source) {
        self.coreContext = .init(source: source)
    }
}

public struct RequestIDAndLogMiddleware: RouterMiddleware {
    public typealias Context = MaterialsRequestContext
    private let logger: Logger

    public init(logger: Logger) {
        self.logger = logger
    }

    public func handle(
        _ request: Request,
        context: MaterialsRequestContext,
        next: (Request, MaterialsRequestContext) async throws -> Response
    ) async throws -> Response {
        let start = Date()
        var ctx = context
        let incoming = request.headers[HTTPField.Name("x-request-id")!]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reqID = (incoming?.isEmpty == false) ? incoming! : UUID().uuidString.lowercased()
        ctx.requestID = reqID

        var response: Response
        do {
            response = try await next(request, ctx)
        } catch let domainErr as DomainError {
            response = MaterialsHTTP.errorResponse(for: domainErr, requestID: reqID, logger: logger)
        } catch let httpErr as HTTPError {
            response = MaterialsHTTP.jsonResponse(
                status: httpErr.status,
                body: ErrorDTO(code: "http_error", message: httpErr.body ?? httpErr.description, request_id: reqID)
            )
        } catch {
            logger.error("unhandled http error", metadata: ["error": "\(error)", "request_id": "\(reqID)"])
            response = MaterialsHTTP.jsonResponse(
                status: .internalServerError,
                body: ErrorDTO(code: "internal_error", message: "internal server error", request_id: reqID)
            )
        }

        response.headers[HTTPField.Name("x-request-id")!] = reqID
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        logger.info(
            "http request",
            metadata: [
                "method": "\(request.method.rawValue)",
                "path": "\(request.uri.path)",
                "status": "\(response.status.code)",
                "duration_ms": "\(elapsedMs)",
                "request_id": "\(reqID)",
            ]
        )
        return response
    }
}

// MARK: - HTTP Router Builder

public enum MaterialsHTTP {
    public static func buildRouter(
        service: MaterialsService,
        verifier: any TokenVerifier,
        readiness: any ReadinessChecker,
        logger: Logger = Logger(label: "materials.http")
    ) -> Router<MaterialsRequestContext> {
        let router = Router(context: MaterialsRequestContext.self)
        router.addMiddleware {
            RequestIDAndLogMiddleware(logger: logger)
        }

        // System probes
        router.get("/healthz") { _, _ in
            jsonResponse(status: .ok, body: HealthDTO(status: "ok"))
        }

        router.get("/readyz") { _, ctx in
            do {
                try await readiness.checkReady()
                return jsonResponse(status: .ok, body: HealthDTO(status: "ok"))
            } catch {
                logger.warning("readiness check failed", metadata: ["error": "\(error)", "request_id": "\(ctx.requestID)"])
                return jsonResponse(
                    status: .serviceUnavailable,
                    body: ErrorDTO(code: "service_unavailable", message: "dependencies are not ready", request_id: ctx.requestID)
                )
            }
        }

        // Materials catalog
        router.get("/v1/materials") { request, _ in
            let claims = try await authenticate(request: request, verifier: verifier)
            let params = request.uri.queryParameters

            var filter = ListMaterialsFilter()
            if let rawCat = params["category"].map(String.init), !rawCat.isEmpty {
                guard let cat = MaterialCategory(rawValue: rawCat) else {
                    throw DomainError.validation("invalid category: \(rawCat)")
                }
                filter.category = cat
            }
            if let rawRarity = params["rarity"].map(String.init), !rawRarity.isEmpty {
                guard let r = MaterialRarity(rawValue: rawRarity) else {
                    throw DomainError.validation("invalid rarity: \(rawRarity)")
                }
                filter.rarity = r
            }
            if let rawLow = params["low_stock"].map(String.init), !rawLow.isEmpty {
                switch rawLow.lowercased() {
                case "true", "1": filter.lowStockOnly = true
                case "false", "0": filter.lowStockOnly = false
                default: throw DomainError.validation("invalid low_stock boolean: \(rawLow)")
                }
            }
            if let rawLimit = params["limit"].map(String.init), !rawLimit.isEmpty {
                guard let limit = Int(rawLimit) else {
                    throw DomainError.validation("limit must be an integer")
                }
                filter.limit = limit
            }
            if let rawOffset = params["offset"].map(String.init), !rawOffset.isEmpty {
                guard let offset = Int(rawOffset) else {
                    throw DomainError.validation("offset must be an integer")
                }
                filter.offset = offset
            }

            let page = try await service.listMaterials(caller: claims, filter: filter)
            return jsonResponse(
                status: .ok,
                body: MaterialListDTO(items: page.items.map(MaterialDTO.init), total: page.total)
            )
        }

        router.post("/v1/materials") { request, ctx in
            let claims = try await authenticate(request: request, verifier: verifier)
            let body: CreateMaterialDTO = try await decodeJSON(request: request)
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
            return jsonResponse(status: .created, body: MaterialDTO(created))
        }

        // Reservations listing (registered before :material_id so literal path wins)
        router.get("/v1/materials/reservations") { request, _ in
            let claims = try await authenticate(request: request, verifier: verifier)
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
            if let rawLimit = params["limit"].map(String.init), !rawLimit.isEmpty {
                guard let limit = Int(rawLimit) else {
                    throw DomainError.validation("limit must be an integer")
                }
                filter.limit = limit
            }
            if let rawOffset = params["offset"].map(String.init), !rawOffset.isEmpty {
                guard let offset = Int(rawOffset) else {
                    throw DomainError.validation("offset must be an integer")
                }
                filter.offset = offset
            }

            let page = try await service.listReservations(caller: claims, filter: filter)
            return jsonResponse(
                status: .ok,
                body: ReservationListDTO(items: page.items.map(ReservationDTO.init), total: page.total)
            )
        }

        router.get("/v1/materials/:material_id") { request, ctx in
            let claims = try await authenticate(request: request, verifier: verifier)
            let id = try parseUUID(ctx.parameters.get("material_id"), field: "material_id")
            let mat = try await service.getMaterial(caller: claims, id: id)
            return jsonResponse(status: .ok, body: MaterialDTO(mat))
        }

        router.patch("/v1/materials/:material_id") { request, ctx in
            let claims = try await authenticate(request: request, verifier: verifier)
            let id = try parseUUID(ctx.parameters.get("material_id"), field: "material_id")
            let body: UpdateMaterialDTO = try await decodeJSON(request: request)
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
            return jsonResponse(status: .ok, body: MaterialDTO(updated))
        }

        router.post("/v1/materials/:material_id/adjustments") { request, ctx in
            let claims = try await authenticate(request: request, verifier: verifier)
            let id = try parseUUID(ctx.parameters.get("material_id"), field: "material_id")
            let body: AdjustStockDTO = try await decodeJSON(request: request)
            let updated = try await service.adjustStock(
                caller: claims,
                materialID: id,
                movementType: body.movement_type,
                delta: body.delta,
                reason: body.reason,
                correlationID: ctx.requestID
            )
            return jsonResponse(status: .ok, body: MaterialDTO(updated))
        }

        router.get("/v1/materials/:material_id/movements") { request, ctx in
            let claims = try await authenticate(request: request, verifier: verifier)
            let id = try parseUUID(ctx.parameters.get("material_id"), field: "material_id")
            let params = request.uri.queryParameters

            var limit = 50
            var offset = 0
            if let rawLimit = params["limit"].map(String.init), !rawLimit.isEmpty {
                guard let v = Int(rawLimit) else {
                    throw DomainError.validation("limit must be an integer")
                }
                limit = v
            }
            if let rawOffset = params["offset"].map(String.init), !rawOffset.isEmpty {
                guard let v = Int(rawOffset) else {
                    throw DomainError.validation("offset must be an integer")
                }
                offset = v
            }

            let page = try await service.listMovements(caller: claims, materialID: id, limit: limit, offset: offset)
            return jsonResponse(
                status: .ok,
                body: StockMovementListDTO(items: page.items.map(StockMovementDTO.init), total: page.total)
            )
        }

        return router
    }

    // MARK: - Helpers

    private static func authenticate(request: Request, verifier: any TokenVerifier) async throws -> Claims {
        guard let authz = request.headers[.authorization],
              authz.hasPrefix("Bearer ")
        else {
            throw DomainError.unauthorized("missing bearer authorization header")
        }
        let token = String(authz.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw DomainError.unauthorized("empty bearer token")
        }
        return try await verifier.verify(token: token)
    }

    private static func parseUUID(_ raw: String?, field: String) throws -> UUID {
        guard let raw, let id = UUID(uuidString: raw) else {
            throw DomainError.validation("invalid \(field) UUID")
        }
        return id
    }

    private static func decodeJSON<T: Decodable>(request: Request) async throws -> T {
        let buffer = try await request.body.collect(upTo: 1024 * 1024)
        let data = Data(buffer: buffer)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw DomainError.validation("invalid JSON request body: \(error.localizedDescription)")
        }
    }

    static func jsonResponse<T: Encodable>(status: HTTPResponse.Status, body: T) -> Response {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(body)) ?? Data("{}".utf8)
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        return Response(
            status: status,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(data: data))
        )
    }

    static func errorResponse(for error: DomainError, requestID: String, logger: Logger) -> Response {
        switch error {
        case .validation(let msg):
            return jsonResponse(status: .badRequest, body: ErrorDTO(code: "bad_request", message: msg, request_id: requestID))
        case .unauthorized:
            return jsonResponse(status: .unauthorized, body: ErrorDTO(code: "unauthorized", message: "authentication required or token invalid", request_id: requestID))
        case .forbidden(let msg):
            return jsonResponse(status: .forbidden, body: ErrorDTO(code: "forbidden", message: msg, request_id: requestID))
        case .notFound(let msg):
            return jsonResponse(status: .notFound, body: ErrorDTO(code: "not_found", message: msg, request_id: requestID))
        case .conflict(let msg), .invalidReservationState(let msg):
            return jsonResponse(status: .conflict, body: ErrorDTO(code: "conflict", message: msg, request_id: requestID))
        case .insufficientStock:
            return jsonResponse(status: .conflict, body: ErrorDTO(code: "conflict", message: error.description, request_id: requestID))
        case .unavailable(let msg):
            return jsonResponse(status: .serviceUnavailable, body: ErrorDTO(code: "service_unavailable", message: msg, request_id: requestID))
        case .internalError(let msg):
            logger.error("internal error", metadata: ["error": "\(msg)", "request_id": "\(requestID)"])
            return jsonResponse(status: .internalServerError, body: ErrorDTO(code: "internal_error", message: "internal server error", request_id: requestID))
        }
    }
}

// MARK: - DTOs (aligned with openapi/materials-v1.yaml)

private struct HealthDTO: Encodable {
    let status: String
}

private struct ErrorDTO: Encodable {
    let code: String
    let message: String
    let request_id: String
}

private struct MaterialDTO: Encodable {
    let id: String
    let code: String
    let name: String
    let category: MaterialCategory
    let unit: MaterialUnit
    let rarity: MaterialRarity
    let available_qty: Int64
    let reserved_qty: Int64
    let low_stock_threshold: Int64
    let low_stock: Bool
    let notes: String
    let created_at: String
    let updated_at: String

    init(_ m: Material) {
        self.id = m.id.uuidString.lowercased()
        self.code = m.code
        self.name = m.name
        self.category = m.category
        self.unit = m.unit
        self.rarity = m.rarity
        self.available_qty = m.availableQty
        self.reserved_qty = m.reservedQty
        self.low_stock_threshold = m.lowStockThreshold
        self.low_stock = m.isLowStock
        self.notes = m.notes
        self.created_at = ISO8601DateFormatter.utcFractional.string(from: m.createdAt)
        self.updated_at = ISO8601DateFormatter.utcFractional.string(from: m.updatedAt)
    }
}

private struct MaterialListDTO: Encodable {
    let items: [MaterialDTO]
    let total: Int64
}

private struct CreateMaterialDTO: Decodable {
    let code: String
    let name: String
    let category: MaterialCategory
    let unit: MaterialUnit
    let rarity: MaterialRarity
    let initial_qty: Int64?
    let low_stock_threshold: Int64?
    let notes: String?
}

private struct UpdateMaterialDTO: Decodable {
    let name: String?
    let rarity: MaterialRarity?
    let low_stock_threshold: Int64?
    let notes: String?
}

private struct AdjustStockDTO: Decodable {
    let movement_type: MovementType
    let delta: Int64
    let reason: String
}

private struct StockMovementDTO: Encodable {
    let id: Int64
    let material_id: String
    let movement_type: MovementType
    let delta_available: Int64
    let delta_reserved: Int64
    let reservation_id: String?
    let actor_id: String?
    let reason: String
    let created_at: String

    init(_ m: StockMovement) {
        self.id = m.id
        self.material_id = m.materialID.uuidString.lowercased()
        self.movement_type = m.movementType
        self.delta_available = m.deltaAvailable
        self.delta_reserved = m.deltaReserved
        self.reservation_id = m.reservationID?.uuidString.lowercased()
        self.actor_id = m.actorID?.uuidString.lowercased()
        self.reason = m.reason
        self.created_at = ISO8601DateFormatter.utcFractional.string(from: m.createdAt)
    }
}

private struct StockMovementListDTO: Encodable {
    let items: [StockMovementDTO]
    let total: Int64
}

private struct ReservationItemDTO: Encodable {
    let material_id: String
    let quantity: Int64

    init(_ item: ReservationItem) {
        self.material_id = item.materialID.uuidString.lowercased()
        self.quantity = item.quantity
    }
}

private struct ReservationDTO: Encodable {
    let id: String
    let reservation_key: String
    let commission_id: String
    let status: ReservationStatus
    let items: [ReservationItemDTO]
    let expires_at: String?
    let reason: String
    let created_by: String?
    let created_at: String
    let updated_at: String
    let resolved_at: String?

    init(_ r: Reservation) {
        self.id = r.id.uuidString.lowercased()
        self.reservation_key = r.reservationKey
        self.commission_id = r.commissionID
        self.status = r.status
        self.items = r.items.map(ReservationItemDTO.init)
        self.expires_at = r.expiresAt.map { ISO8601DateFormatter.utcFractional.string(from: $0) }
        self.reason = r.reason
        self.created_by = r.createdBy?.uuidString.lowercased()
        self.created_at = ISO8601DateFormatter.utcFractional.string(from: r.createdAt)
        self.updated_at = ISO8601DateFormatter.utcFractional.string(from: r.updatedAt)
        self.resolved_at = r.resolvedAt.map { ISO8601DateFormatter.utcFractional.string(from: $0) }
    }
}

private struct ReservationListDTO: Encodable {
    let items: [ReservationDTO]
    let total: Int64
}
