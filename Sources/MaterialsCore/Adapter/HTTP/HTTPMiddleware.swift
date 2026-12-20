import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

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
        let reqID: String
        if !ctx.requestID.isEmpty {
            reqID = ctx.requestID
        } else {
            let incoming = request.headers[HTTPField.Name("x-request-id")!]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            reqID = (incoming?.isEmpty == false) ? incoming! : UUID().uuidString.lowercased()
            ctx.requestID = reqID
        }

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

extension MaterialsHTTP {
    static func authenticate(request: Request, verifier: any TokenVerifier) async throws -> Claims {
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

    static func parseUUID(_ raw: String?, field: String) throws -> UUID {
        guard let raw, let id = UUID(uuidString: raw) else {
            throw DomainError.validation("invalid \(field) UUID")
        }
        return id
    }

    static func parseIntParam(_ request: Request, name: String, default defaultValue: Int) throws -> Int {
        guard let raw = request.uri.queryParameters[Substring(name)].map(String.init), !raw.isEmpty else {
            return defaultValue
        }
        guard let value = Int(raw) else {
            throw DomainError.validation("\(name) must be an integer")
        }
        return value
    }

    static func decodeJSON<T: Decodable>(request: Request) async throws -> T {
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
