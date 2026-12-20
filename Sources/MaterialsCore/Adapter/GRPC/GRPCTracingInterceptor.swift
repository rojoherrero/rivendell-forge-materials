import Foundation
import GRPCCore
import Tracing

/// `grpc-swift-2` server interceptor creating OpenTelemetry `SERVER` spans for internal RPCs on `:9093`.
///
/// - Extracts W3C `traceparent` / `tracestate` from incoming gRPC metadata.
/// - Names the span `<rpc.service>/<rpc.method>` with `rpc.system=grpc`, `rpc.service`, `rpc.method`,
///   and `forge.request_id` (when `x-request-id` metadata is present).
/// - Marks span status as `.error` on thrown errors or rejected `RPCError` responses.
@available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
public struct GRPCTracingInterceptor: ServerInterceptor {
    public init() {}

    public func intercept<Input: Sendable, Output: Sendable>(
        request: StreamingServerRequest<Input>,
        context: ServerContext,
        next: @Sendable (
            _ request: StreamingServerRequest<Input>,
            _ context: ServerContext
        ) async throws -> StreamingServerResponse<Output>
    ) async throws -> StreamingServerResponse<Output> {
        let parentContext = TracePropagation.extractContext(from: request.metadata)
        let rpcService = context.descriptor.service.fullyQualifiedService
        let rpcMethod = context.descriptor.method
        let spanName = "\(rpcService)/\(rpcMethod)"
        let requestID = request.metadata[stringValues: "x-request-id"]
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return try await withSpan(spanName, context: parentContext, ofKind: .server) { span in
            span.attributes["rpc.system"] = "grpc"
            span.attributes["rpc.service"] = rpcService
            span.attributes["rpc.method"] = rpcMethod
            if let requestID {
                span.attributes["forge.request_id"] = requestID
            }

            do {
                let response = try await next(request, context)
                if case .failure(let rpcError) = response.accepted {
                    span.attributes["rpc.grpc.status_code"] = rpcError.code.rawValue
                    span.recordError(rpcError)
                    span.setStatus(SpanStatus(code: .error, message: rpcError.message))
                } else {
                    span.attributes["rpc.grpc.status_code"] = 0
                }
                return response
            } catch {
                if let rpcError = error as? RPCError {
                    span.attributes["rpc.grpc.status_code"] = rpcError.code.rawValue
                }
                span.recordError(error)
                span.setStatus(SpanStatus(code: .error, message: "\(error)"))
                throw error
            }
        }
    }
}
