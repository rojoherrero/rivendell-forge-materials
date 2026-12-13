import Foundation
import Logging
import NIOCore
import PostgresNIO
import ServiceLifecycle

public struct OutboxRecord: Sendable, Equatable {
    public let id: Int64
    public let eventID: UUID
    public let subject: String
    public let correlationID: String
    public let payload: Data
    public let attempts: Int32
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
                SELECT id, event_id, subject, correlation_id, payload, attempts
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
            for try await (id, eventID, subject, corr, payloadBuf, attempts)
                in rows.decode((Int64, UUID, String, String, ByteBuffer, Int32).self, context: .default)
            {
                records.append(
                    OutboxRecord(
                        id: id,
                        eventID: eventID,
                        subject: subject,
                        correlationID: corr,
                        payload: Data(buffer: payloadBuf),
                        attempts: attempts
                    )
                )
            }
            if records.isEmpty {
                return 0
            }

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

public struct OutboxRelay: Service, Sendable {
    private let store: any OutboxBatchStore
    private let publisher: any RawEventPublisher
    private let wakeup: OutboxWakeup
    private let pollInterval: Duration
    private let batchSize: Int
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
        logger: Logger = Logger(label: "materials.outbox.relay")
    ) {
        self.init(
            store: PostgresOutboxStore(client: client, logger: logger),
            publisher: publisher,
            wakeup: wakeup,
            pollInterval: pollInterval,
            batchSize: batchSize,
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
                    try await publisher.publishRaw(
                        subject: rec.subject,
                        eventID: rec.eventID,
                        correlationID: rec.correlationID,
                        payload: rec.payload
                    )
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
}
