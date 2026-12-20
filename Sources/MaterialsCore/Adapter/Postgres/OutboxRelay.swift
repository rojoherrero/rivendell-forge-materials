import Foundation
import Logging
import PostgresNIO
import ServiceLifecycle
import Tracing

public struct OutboxRelay: Service, Sendable {
    private let store: any OutboxBatchStore
    private let publisher: any RawEventPublisher
    private let wakeup: OutboxWakeup
    private let pollInterval: Duration
    private let batchSize: Int
    private let publishTimeout: Duration
    private let baseBackoffSeconds: Double
    private let maxBackoffSeconds: Double
    private let clock: any Clock
    private let logger: Logger

    public init(
        client: PostgresClient,
        publisher: any RawEventPublisher,
        wakeup: OutboxWakeup,
        pollInterval: Duration = .milliseconds(250),
        batchSize: Int = 50,
        publishTimeout: Duration = .seconds(5),
        baseBackoffSeconds: Double = 1,
        maxBackoffSeconds: Double = 30,
        logger: Logger = Logger(label: "materials.outbox.relay")
    ) {
        self.init(
            store: PostgresOutboxStore(client: client, logger: logger),
            publisher: publisher,
            wakeup: wakeup,
            pollInterval: pollInterval,
            batchSize: batchSize,
            publishTimeout: publishTimeout,
            baseBackoffSeconds: baseBackoffSeconds,
            maxBackoffSeconds: maxBackoffSeconds,
            clock: SystemClock(),
            logger: logger
        )
    }

    public init(
        store: any OutboxBatchStore,
        publisher: any RawEventPublisher,
        wakeup: OutboxWakeup,
        pollInterval: Duration = .milliseconds(250),
        batchSize: Int = 50,
        publishTimeout: Duration = .seconds(5),
        baseBackoffSeconds: Double = 1,
        maxBackoffSeconds: Double = 30,
        clock: any Clock = SystemClock(),
        logger: Logger = Logger(label: "materials.outbox.relay")
    ) {
        self.store = store
        self.publisher = publisher
        self.wakeup = wakeup
        self.pollInterval = pollInterval
        self.batchSize = batchSize
        self.publishTimeout = publishTimeout
        self.baseBackoffSeconds = baseBackoffSeconds
        self.maxBackoffSeconds = maxBackoffSeconds
        self.clock = clock
        self.logger = logger
    }

    public func run() async throws {
        await drain()

        await cancelWhenGracefulShutdown {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in wakeup.signals() {
                        if Task.isCancelled { break }
                        await self.drain()
                    }
                }
                group.addTask {
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(for: self.pollInterval)
                        } catch {
                            break
                        }
                        if Task.isCancelled { break }
                        await self.drain()
                    }
                }
                await group.waitForAll()
            }
        }
        await wakeup.finish()
        logger.info("outbox relay stopped gracefully")
    }

    public func drain() async {
        while !Task.isCancelled {
            do {
                let processed = try await processBatch()
                if processed < batchSize {
                    return
                }
            } catch {
                if !Task.isCancelled {
                    logger.error("outbox relay batch error", metadata: ["error": "\(error)"])
                }
                return
            }
        }
    }

    @discardableResult
    public func processBatch() async throws -> Int {
        let now = clock.now()
        return try await store.withPendingBatch(now: now, limit: batchSize) { batch in
            for rec in batch.records {
                do {
                    try await publishWithTimeout(rec)
                    try await batch.markPublished(id: rec.id, publishedAt: clock.now())
                } catch {
                    let backoff = Self.backoffSeconds(
                        attempts: rec.attempts,
                        base: baseBackoffSeconds,
                        max: maxBackoffSeconds
                    )
                    let nextAttempt = clock.now().addingTimeInterval(backoff)
                    logger.warning(
                        "failed to publish outbox event; scheduled retry",
                        metadata: [
                            "outbox_id": "\(rec.id)",
                            "event_id": "\(rec.eventID)",
                            "subject": "\(rec.subject)",
                            "attempts": "\(rec.attempts + 1)",
                            "error": "\(error)",
                        ]
                    )
                    try await batch.markFailed(
                        id: rec.id,
                        lastError: "\(error)",
                        nextAttemptAt: nextAttempt
                    )
                }
            }
        }
    }

    public static func backoffSeconds(attempts: Int32, base: Double = 1, max: Double = 30) -> Double {
        let shift = Swift.min(Swift.max(Int(attempts), 0), 10)
        return Swift.min(base * Double(1 << shift), max)
    }

    private func publishWithTimeout(_ rec: OutboxRecord) async throws {
        let timeout = self.publishTimeout
        let pub = self.publisher
        let parentContext = TracePropagation.extractContext(
            traceparent: rec.traceparent,
            tracestate: rec.tracestate
        )
        try await withSpan("\(rec.subject) publish", context: parentContext, ofKind: .producer) { span in
            span.attributes["messaging.system"] = "nats"
            span.attributes["messaging.destination.name"] = rec.subject
            span.attributes["messaging.message.id"] = rec.eventID.uuidString.lowercased()
            if !rec.correlationID.isEmpty {
                span.attributes["forge.correlation_id"] = rec.correlationID
            }

            let traceHeaders = TracePropagation.natsTraceHeaders(
                from: span.context,
                fallbackTraceparent: rec.traceparent,
                fallbackTracestate: rec.tracestate
            )

            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await pub.publishRaw(
                            subject: rec.subject,
                            eventID: rec.eventID,
                            correlationID: rec.correlationID,
                            traceHeaders: traceHeaders,
                            payload: rec.payload
                        )
                    }
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        throw DomainError.unavailable("outbox publish timed out after \(timeout)")
                    }
                    defer { group.cancelAll() }
                    try await group.next()
                }
            } catch {
                span.recordError(error)
                span.setStatus(SpanStatus(code: .error, message: "\(error)"))
                throw error
            }
        }
    }
}
