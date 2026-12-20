import Foundation
import Logging
import NIOCore
import PostgresNIO

/// Non-blocking wakeup channel used to alert `OutboxRelay` immediately after a
/// transaction commits with one or more newly enqueued `outbox_events`.
public actor OutboxWakeup {
    private var continuation: AsyncStream<Void>.Continuation?
    private let stream: AsyncStream<Void>

    public init() {
        var cont: AsyncStream<Void>.Continuation?
        self.stream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { c in
            cont = c
        }
        self.continuation = cont
    }

    public func notify() {
        continuation?.yield(())
    }

    public func finish() {
        continuation?.finish()
    }

    public nonisolated func signals() -> AsyncStream<Void> {
        stream
    }
}

public struct PostgresUnitOfWork: UnitOfWork {
    private let client: PostgresClient
    private let wakeup: OutboxWakeup?
    private let logger: Logger

    public init(
        client: PostgresClient,
        wakeup: OutboxWakeup? = nil,
        logger: Logger = Logger(label: "materials.postgres")
    ) {
        self.client = client
        self.wakeup = wakeup
        self.logger = logger
    }

    public func withinTransaction<T: Sendable>(
        _ body: @Sendable (any MaterialsTx) async throws -> T
    ) async throws -> T {
        let tracker = EnqueueTracker()
        let result: T = try await client.withTransaction(logger: logger) { conn in
            let tx = PostgresMaterialsTx(conn: conn, logger: logger, tracker: tracker)
            return try await body(tx)
        }
        if await tracker.didEnqueue, let wakeup {
            await wakeup.notify()
        }
        return result
    }
}

actor EnqueueTracker {
    var didEnqueue = false
    func markEnqueued() { didEnqueue = true }
}

struct PostgresMaterialsTx: MaterialsTx {
    let conn: PostgresConnection
    let logger: Logger
    let tracker: EnqueueTracker

    func enqueueEvent(_ event: OutboundMaterialEvent) async throws {
        let payload = try MaterialEventCodec.encode(event)
        let bytes = ByteBuffer(data: payload)
        let meta = event.meta
        let (traceparent, tracestate) = TracePropagation.currentW3CContext()
        _ = try await conn.query(
            """
            INSERT INTO outbox_events (
                event_id, subject, correlation_id, payload, created_at, next_attempt_at, traceparent, tracestate
            ) VALUES (
                \(meta.eventID), \(event.subject), \(meta.correlationID), \(bytes), \(meta.occurredAt), \(meta.occurredAt), \(traceparent), \(tracestate)
            )
            """,
            logger: logger
        )
        await tracker.markEnqueued()
    }
}
