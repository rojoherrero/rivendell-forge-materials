import AsyncHTTPClient
import Foundation
import GRPCCore
import HTTPTypes
import OTel
import Tracing

/// W3C Trace Context (`traceparent` / `tracestate`) extraction, injection, and log-correlation helpers.
public enum TracePropagation {
    private static let otelMetadataProvider = OTel.makeLoggingMetadataProvider()

    // MARK: - Context Extraction

    /// Extracts incoming W3C Trace Context headers from a Hummingbird / `HTTPTypes` header collection.
    public static func extractContext(from headers: HTTPFields) -> ServiceContext {
        var context = ServiceContext.topLevel
        InstrumentationSystem.instrument.extract(headers, into: &context, using: HTTPFieldsExtractor())
        return context
    }

    /// Extracts incoming W3C Trace Context metadata from a `grpc-swift-2` `Metadata` collection.
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    public static func extractContext(from metadata: Metadata) -> ServiceContext {
        var context = ServiceContext.topLevel
        InstrumentationSystem.instrument.extract(metadata, into: &context, using: GRPCMetadataExtractor())
        return context
    }

    /// Reconstructs a `ServiceContext` from persisted W3C `traceparent` / `tracestate` strings
    /// (for example, loaded from `outbox_events`).
    public static func extractContext(traceparent: String, tracestate: String) -> ServiceContext {
        var carrier: [String: String] = [:]
        let tp = traceparent.trimmingCharacters(in: .whitespacesAndNewlines)
        let ts = tracestate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tp.isEmpty {
            carrier["traceparent"] = tp
        }
        if !ts.isEmpty {
            carrier["tracestate"] = ts
        }
        guard !carrier.isEmpty else {
            return .topLevel
        }
        var context = ServiceContext.topLevel
        InstrumentationSystem.instrument.extract(carrier, into: &context, using: DictionaryExtractor())
        return context
    }

    // MARK: - Context Injection

    /// Captures the active W3C `traceparent` and `tracestate` values from `ServiceContext.current`
    /// (or empty strings when no active span exists or tracing is no-op).
    public static func currentW3CContext() -> (traceparent: String, tracestate: String) {
        injectW3CContext(from: ServiceContext.current)
    }

    /// Injects the given `ServiceContext` into W3C `traceparent` / `tracestate` strings.
    public static func injectW3CContext(from context: ServiceContext?) -> (traceparent: String, tracestate: String) {
        guard let context else {
            return ("", "")
        }
        var carrier: [String: String] = [:]
        InstrumentationSystem.instrument.inject(context, into: &carrier, using: DictionaryInjector())
        return (carrier["traceparent"] ?? "", carrier["tracestate"] ?? "")
    }

    /// Injects the active `ServiceContext.current` W3C headers onto an outbound `AsyncHTTPClient` request.
    public static func injectCurrentContext(into request: inout HTTPClientRequest) {
        guard let context = ServiceContext.current else { return }
        InstrumentationSystem.instrument.inject(context, into: &request, using: HTTPClientRequestInjector())
    }

    /// Builds lowercase NATS `HPUB` trace headers (`traceparent`, `tracestate`) from the active context,
    /// omitting any empty entries. Falls back to persisted row headers if the active tracer is no-op.
    public static func natsTraceHeaders(
        from context: ServiceContext? = ServiceContext.current,
        fallbackTraceparent: String = "",
        fallbackTracestate: String = ""
    ) -> [(String, String)] {
        var (tp, ts) = injectW3CContext(from: context)
        if tp.isEmpty {
            tp = fallbackTraceparent.trimmingCharacters(in: .whitespacesAndNewlines)
            if ts.isEmpty {
                ts = fallbackTracestate.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        var headers: [(String, String)] = []
        if !tp.isEmpty {
            headers.append(("traceparent", tp))
        }
        if !ts.isEmpty {
            headers.append(("tracestate", ts))
        }
        return headers
    }

    // MARK: - Log Correlation

    /// Returns validated lowercase hex `(traceID, spanID)` for the active span in `ServiceContext.current`,
    /// or `nil` when no valid active span exists (never returns all-zero placeholders).
    public static func currentTraceAndSpanIDs() -> (traceID: String, spanID: String)? {
        let otelMeta = otelMetadataProvider.get()
        if let rawTrace = otelMeta["trace_id"]?.description,
           let rawSpan = otelMeta["span_id"]?.description
        {
            let traceID = rawTrace.lowercased()
            let spanID = rawSpan.lowercased()
            if isValidTraceID(traceID) && isValidSpanID(spanID) {
                return (traceID, spanID)
            }
        }

        let (traceparent, _) = currentW3CContext()
        return parseTraceparent(traceparent)
    }

    /// Parses a W3C `traceparent` header (`00-<32-hex-trace-id>-<16-hex-span-id>-<2-hex-flags>`)
    /// into validated lowercase hex `(traceID, spanID)`.
    public static func parseTraceparent(_ raw: String) -> (traceID: String, spanID: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let traceID = parts[1].lowercased()
        let spanID = parts[2].lowercased()
        guard isValidTraceID(traceID), isValidSpanID(spanID) else {
            return nil
        }
        return (traceID, spanID)
    }

    public static func isValidTraceID(_ value: String) -> Bool {
        value.count == 32 && isLowercaseNonZeroHex(value)
    }

    public static func isValidSpanID(_ value: String) -> Bool {
        value.count == 16 && isLowercaseNonZeroHex(value)
    }

    private static func isLowercaseNonZeroHex(_ value: String) -> Bool {
        var anyNonZero = false
        for byte in value.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isHexLetter = byte >= 0x61 && byte <= 0x66
            guard isDigit || isHexLetter else { return false }
            if byte != 0x30 {
                anyNonZero = true
            }
        }
        return anyNonZero
    }
}

// MARK: - Carrier Adapters

private struct HTTPFieldsExtractor: Extractor {
    func extract(key: String, from carrier: HTTPFields) -> String? {
        guard let name = HTTPField.Name(key) else { return nil }
        return carrier[name]
    }
}

@available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
private struct GRPCMetadataExtractor: Extractor {
    func extract(key: String, from carrier: Metadata) -> String? {
        carrier[stringValues: key.lowercased()].first(where: { !$0.isEmpty })
    }
}

private struct DictionaryExtractor: Extractor {
    func extract(key: String, from carrier: [String: String]) -> String? {
        if let exact = carrier[key] {
            return exact
        }
        let lower = key.lowercased()
        if let lowerVal = carrier[lower] {
            return lowerVal
        }
        return carrier.first { $0.key.lowercased() == lower }?.value
    }
}

private struct DictionaryInjector: Injector {
    func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) {
        carrier[key.lowercased()] = value
    }
}

private struct HTTPClientRequestInjector: Injector {
    func inject(_ value: String, forKey key: String, into carrier: inout HTTPClientRequest) {
        carrier.headers.replaceOrAdd(name: key.lowercased(), value: value)
    }
}
