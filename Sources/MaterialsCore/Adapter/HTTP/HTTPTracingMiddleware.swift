import Foundation
import HTTPTypes
import Hummingbird
import Tracing

/// Hummingbird 2 middleware creating OpenTelemetry `SERVER` spans for inbound HTTP requests.
///
/// - Extracts incoming W3C `traceparent` / `tracestate` headers.
/// - Skips `/healthz` and `/readyz` health probes to avoid periodic noise in Jaeger.
/// - Populates `ctx.requestID` before starting the span so `forge.request_id` matches `X-Request-Id`
///   and downstream handlers/access logs run inside the active span.
/// - Marks the span status as `.error` on `5xx` responses or thrown errors.
public struct HTTPTracingMiddleware: RouterMiddleware {
    public typealias Context = MaterialsRequestContext

    private static let excludedProbePaths: Set<String> = ["/healthz", "/readyz"]

    public init() {}

    public func handle(
        _ request: Request,
        context: MaterialsRequestContext,
        next: (Request, MaterialsRequestContext) async throws -> Response
    ) async throws -> Response {
        var ctx = context
        if ctx.requestID.isEmpty {
            let incoming = request.headers[HTTPField.Name("x-request-id")!]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            ctx.requestID = (incoming?.isEmpty == false) ? incoming! : UUID().uuidString.lowercased()
        }

        let path = request.uri.path
        if Self.excludedProbePaths.contains(path) {
            return try await next(request, ctx)
        }

        let parentContext = TracePropagation.extractContext(from: request.headers)
        let method = request.method.rawValue
        let spanName = "\(method) \(path)"

        return try await withSpan(spanName, context: parentContext, ofKind: .server) { span in
            span.attributes["http.request.method"] = method
            span.attributes["url.path"] = path
            span.attributes["forge.request_id"] = ctx.requestID

            do {
                let response = try await next(request, ctx)
                let statusCode = response.status.code
                span.attributes["http.response.status_code"] = statusCode
                if statusCode >= 500 {
                    span.setStatus(SpanStatus(code: .error, message: "HTTP \(statusCode)"))
                }
                return response
            } catch {
                span.recordError(error)
                span.setStatus(SpanStatus(code: .error, message: "\(error)"))
                throw error
            }
        }
    }
}
