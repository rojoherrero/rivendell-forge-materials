import Foundation
import Tracing

/// Deterministic in-memory W3C `Tracer` for isolated, parallel-safe Swift 6 unit tests via `withTracer(_:_:)`.
final class W3CTestTracer: Tracer, @unchecked Sendable {
    struct SpanContextData: Sendable, Equatable {
        let traceID: String
        let spanID: String
        let tracestate: String
    }

    struct RecordedSpan: Sendable {
        let operationName: String
        let kind: SpanKind
        let traceID: String
        let spanID: String
        let parentSpanID: String?
        let tracestate: String
        let attributes: SpanAttributes
        let status: SpanStatus?
        let errorDescriptions: [String]
    }

    private enum ContextKey: ServiceContextKey {
        typealias Value = SpanContextData
        static let nameOverride: String? = "w3c-test-span-context"
    }

    private let lock = NSLock()
    private var nextCounter: UInt64 = 1
    private var spans: [RecordedSpan] = []

    func finishedSpans() -> [RecordedSpan] {
        lock.withLock { spans }
    }

    func startSpan<Instant: TracerInstant>(
        _ operationName: String,
        context: @autoclosure () -> ServiceContext,
        ofKind kind: SpanKind,
        at instant: @autoclosure () -> Instant,
        function: String,
        file fileID: String,
        line: UInt
    ) -> TestSpan {
        let parentCtx = context()
        let parent = parentCtx[ContextKey.self]
        let (traceID, spanID) = lock.withLock { () -> (String, String) in
            let seq = nextCounter
            nextCounter += 1
            let tid = parent?.traceID ?? String(format: "%016llx%016llx", seq, seq &+ 0xABCD)
            let sid = String(format: "%016llx", seq &+ 0x1000)
            return (tid, sid)
        }
        let tracestate = parent?.tracestate ?? ""
        var childCtx = parentCtx
        childCtx[ContextKey.self] = SpanContextData(
            traceID: traceID,
            spanID: spanID,
            tracestate: tracestate
        )
        return TestSpan(
            operationName: operationName,
            kind: kind,
            context: childCtx,
            traceID: traceID,
            spanID: spanID,
            parentSpanID: parent?.spanID,
            tracestate: tracestate,
            onEnd: { [weak self] recorded in
                self?.lock.withLock {
                    self?.spans.append(recorded)
                }
            }
        )
    }

    func forceFlush() {}

    func inject<Carrier, Inject>(
        _ context: ServiceContext,
        into carrier: inout Carrier,
        using injector: Inject
    ) where Carrier == Inject.Carrier, Inject: Injector {
        guard let data = context[ContextKey.self] else { return }
        injector.inject("00-\(data.traceID)-\(data.spanID)-01", forKey: "traceparent", into: &carrier)
        if !data.tracestate.isEmpty {
            injector.inject(data.tracestate, forKey: "tracestate", into: &carrier)
        }
    }

    func extract<Carrier, Extract>(
        _ carrier: Carrier,
        into context: inout ServiceContext,
        using extractor: Extract
    ) where Carrier == Extract.Carrier, Extract: Extractor {
        guard let rawTP = extractor.extract(key: "traceparent", from: carrier) else { return }
        let parts = rawTP.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count == 4 else { return }
        let traceID = parts[1].lowercased()
        let spanID = parts[2].lowercased()
        guard traceID.count == 32, spanID.count == 16 else { return }
        let tracestate = extractor.extract(key: "tracestate", from: carrier)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        context[ContextKey.self] = SpanContextData(
            traceID: traceID,
            spanID: spanID,
            tracestate: tracestate
        )
    }

    final class TestSpan: Tracing.Span, @unchecked Sendable {
        private let lock = NSLock()
        private let kind: SpanKind
        private let traceID: String
        private let spanID: String
        private let parentSpanID: String?
        private let tracestate: String
        private let onEnd: @Sendable (RecordedSpan) -> Void

        public let context: ServiceContext
        public let isRecording: Bool = true

        private var _operationName: String
        private var _attributes: SpanAttributes = [:]
        private var _status: SpanStatus?
        private var _errors: [String] = []
        private var _ended = false

        init(
            operationName: String,
            kind: SpanKind,
            context: ServiceContext,
            traceID: String,
            spanID: String,
            parentSpanID: String?,
            tracestate: String,
            onEnd: @escaping @Sendable (RecordedSpan) -> Void
        ) {
            self._operationName = operationName
            self.kind = kind
            self.context = context
            self.traceID = traceID
            self.spanID = spanID
            self.parentSpanID = parentSpanID
            self.tracestate = tracestate
            self.onEnd = onEnd
        }

        public var operationName: String {
            get { lock.withLock { _operationName } }
            set { lock.withLock { _operationName = newValue } }
        }

        public var attributes: SpanAttributes {
            get { lock.withLock { _attributes } }
            set { lock.withLock { _attributes = newValue } }
        }

        public func setStatus(_ status: SpanStatus) {
            lock.withLock { _status = status }
        }

        public func addEvent(_ event: SpanEvent) {}

        public func recordError<Instant: TracerInstant>(
            _ error: any Error,
            attributes _: SpanAttributes,
            at _: @autoclosure () -> Instant
        ) {
            lock.withLock { _errors.append("\(error)") }
        }

        public func addLink(_ link: SpanLink) {}

        public func end<Instant: TracerInstant>(at _: @autoclosure () -> Instant) {
            let recorded: RecordedSpan? = lock.withLock {
                guard !_ended else { return nil }
                _ended = true
                return RecordedSpan(
                    operationName: _operationName,
                    kind: kind,
                    traceID: traceID,
                    spanID: spanID,
                    parentSpanID: parentSpanID,
                    tracestate: tracestate,
                    attributes: _attributes,
                    status: _status,
                    errorDescriptions: _errors
                )
            }
            if let recorded {
                onEnd(recorded)
            }
        }
    }
}
