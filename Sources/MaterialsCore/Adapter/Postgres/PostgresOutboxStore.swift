import Foundation
import Logging
import NIOCore
import PostgresNIO

public struct OutboxRecord: Sendable, Equatable {
    public let id: Int64
    public let eventID: UUID
    public let subject: String
    public let correlationID: String
    public let payload: Data
    public let attempts: Int32
    public let traceparent: String
    public let tracestate: String

    public init(
        id: Int64,
        eventID: UUID,
        subject: String,
        correlationID: String,
        payload: Data,
        attempts: Int32,
        traceparent: String = "",
        tracestate: String = ""
    ) {
        self.id = id
        self.eventID = eventID
        self.subject = subject
        self.correlationID = correlationID
        self.payload = payload
        self.attempts = attempts
        self.traceparent = traceparent
        self.tracestate = tracestate
    }
}

public protocol OutboxBatchHandle: Sendable {
    var records: [OutboxRecord] { get }
    func markPublished(id: Int64, publishedAt: Date) async throws
    func markFailed(id: Int64, lastError: String, nextAttemptAt: Date) async throws
}

public protocol OutboxBatchStore: Sendable {
    func withPendingBatch(
        now: Date,
        limit: Int,
        body: @Sendable (any OutboxBatchHandle) async throws -> Void
    ) async throws -> Int
}

public struct PostgresOutboxStore: OutboxBatchStore {
    private let client: PostgresClient
    private let logger: Logger

    public init(client: PostgresClient, logger: Logger = Logger(label: "materials.outbox")) {
        self.client = client
        self.logger = logger
    }

    public func withPendingBatch(
        now: Date,
        limit: Int,
        body: @Sendable (any OutboxBatchHandle) async throws -> Void
    ) async throws -> Int {
        try await client.withTransaction(logger: logger) { conn in
            let rows = try await conn.query(
                """
                SELECT id, event_id, subject, correlation_id, payload, attempts, traceparent, tracestate
                FROM outbox_events
                WHERE published_at IS NULL
                  AND next_attempt_at <= \(now)
                ORDER BY id ASC
                LIMIT \(Int64(limit))
                FOR UPDATE SKIP LOCKED
                """,
                logger: logger
            )

            var records: [OutboxRecord] = []
            for try await (id, eventID, subject, corr, payloadBuf, attempts, traceparent, tracestate)
                in rows.decode((Int64, UUID, String, String, ByteBuffer, Int32, String, String).self, context: .default)
            {
                records.append(
                    OutboxRecord(
                        id: id,
                        eventID: eventID,
                        subject: subject,
                        correlationID: corr,
                        payload: Data(buffer: payloadBuf),
                        attempts: attempts,
                        traceparent: traceparent,
                        tracestate: tracestate
                    )
                )
            }
            guard !records.isEmpty else { return 0 }

            let handle = PostgresOutboxBatchHandle(conn: conn, logger: logger, records: records)
            try await body(handle)
            return records.count
        }
    }
}

private struct PostgresOutboxBatchHandle: OutboxBatchHandle {
    let conn: PostgresConnection
    let logger: Logger
    let records: [OutboxRecord]

    func markPublished(id: Int64, publishedAt: Date) async throws {
        _ = try await conn.query(
            """
            UPDATE outbox_events
            SET published_at = \(publishedAt),
                last_error = NULL
            WHERE id = \(id)
            """,
            logger: logger
        )
    }

    func markFailed(id: Int64, lastError: String, nextAttemptAt: Date) async throws {
        _ = try await conn.query(
            """
            UPDATE outbox_events
            SET attempts = attempts + 1,
                last_error = \(lastError),
                next_attempt_at = \(nextAttemptAt)
            WHERE id = \(id)
            """,
            logger: logger
        )
    }
}
