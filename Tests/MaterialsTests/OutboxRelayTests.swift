import Foundation
import PostgresNIO
import ServiceLifecycle
import Testing
@testable import MaterialsCore

@Suite("Outbox Relay & Wakeup")
struct OutboxRelayTests {
    @Test func backoffIsExponentialAndCapped() {
        #expect(OutboxRelay.backoffSeconds(attempts: 0) == 1)
        #expect(OutboxRelay.backoffSeconds(attempts: 1) == 2)
        #expect(OutboxRelay.backoffSeconds(attempts: 2) == 4)
        #expect(OutboxRelay.backoffSeconds(attempts: 3) == 8)
        #expect(OutboxRelay.backoffSeconds(attempts: 4) == 16)
        #expect(OutboxRelay.backoffSeconds(attempts: 5) == 30)
        #expect(OutboxRelay.backoffSeconds(attempts: 20) == 30)
    }

    @Test func processBatchPublishesSuccessesAndSchedulesBackoffOnFailure() async throws {
        let clock = FakeClock(Date(timeIntervalSince1970: 1_797_180_000))
        let recOK = OutboxRecord(
            id: 1,
            eventID: UUID(),
            subject: "forge.materials.v1.created",
            correlationID: "c1",
            payload: Data("ok".utf8),
            attempts: 0
        )
        let recFail = OutboxRecord(
            id: 2,
            eventID: UUID(),
            subject: "forge.materials.v1.reserved",
            correlationID: "c2",
            payload: Data("fail".utf8),
            attempts: 2
        )

        let store = FakeOutboxStore(batches: [[recOK, recFail]])
        let publisher = FakeRawPublisher()
        publisher.setFail(subjects: ["forge.materials.v1.reserved"], error: DomainError.unavailable("nats down"))

        let relay = OutboxRelay(
            store: store,
            publisher: publisher,
            wakeup: OutboxWakeup(),
            pollInterval: .seconds(10),
            batchSize: 10,
            clock: clock
        )

        let processed = try await relay.processBatch()
        #expect(processed == 2)
        #expect(store.published() == [1])
        #expect(publisher.published().count == 1)

        let failed = store.failed()
        #expect(failed.count == 1)
        #expect(failed[0].id == 2)
        // attempts=2 -> backoff = 4s
        #expect(failed[0].nextAttemptAt == clock.now().addingTimeInterval(4))
    }

    @Test func drainPaginatesFullBatchesAndHandlesStoreErrors() async {
        let clock = FakeClock()
        let r1 = OutboxRecord(id: 1, eventID: UUID(), subject: "s1", correlationID: "", payload: Data(), attempts: 0)
        let r2 = OutboxRecord(id: 2, eventID: UUID(), subject: "s2", correlationID: "", payload: Data(), attempts: 0)
        let r3 = OutboxRecord(id: 3, eventID: UUID(), subject: "s3", correlationID: "", payload: Data(), attempts: 0)

        let store = FakeOutboxStore(batches: [[r1, r2], [r3]])
        let publisher = FakeRawPublisher()
        let relay = OutboxRelay(
            store: store,
            publisher: publisher,
            wakeup: OutboxWakeup(),
            batchSize: 2,
            clock: clock
        )

        await relay.drain()
        #expect(store.published() == [1, 2, 3])

        // Error store logs and exits drain cleanly without throwing
        let failingStore = FakeOutboxStore(storeError: DomainError.unavailable("db err"))
        let errRelay = OutboxRelay(store: failingStore, publisher: publisher, wakeup: OutboxWakeup(), clock: clock)
        await errRelay.drain()
    }

    @Test func relayRunRespondsToWakeupAndStopsOnGracefulShutdown() async throws {
        let wakeup = OutboxWakeup()
        let store = FakeOutboxStore()
        let publisher = FakeRawPublisher()
        let relay = OutboxRelay(
            store: store,
            publisher: publisher,
            wakeup: wakeup,
            pollInterval: .seconds(10),
            batchSize: 10,
            clock: FakeClock()
        )

        let group = ServiceGroup(services: [relay], logger: .init(label: "test.relay"))
        let runTask = Task { try await group.run() }

        let rec = OutboxRecord(id: 99, eventID: UUID(), subject: "forge.materials.v1.created", correlationID: "w1", payload: Data(), attempts: 0)
        store.enqueueBatch([rec])
        await wakeup.notify()
        try await Task.sleep(for: .milliseconds(60))

        await group.triggerGracefulShutdown()
        try await runTask.value
        #expect(store.published() == [99])

        // Exercise PostgresClient convenience initializers without opening a live socket
        let pgCfg = try PostgresConfigParser.parse(databaseURL: "postgres://u:p@127.0.0.1:5432/forge")
        let pgClient = PostgresClient(configuration: pgCfg)
        _ = PostgresUnitOfWork(client: pgClient, wakeup: wakeup)
        _ = OutboxRelay(client: pgClient, publisher: publisher, wakeup: wakeup)
    }

    @Test func relaySchedulesRetryOnPublishTimeout() async throws {
        struct SlowPublisher: RawEventPublisher {
            func publishRaw(
                subject: String,
                eventID: UUID,
                correlationID: String,
                traceHeaders: [(String, String)],
                payload: Data
            ) async throws {
                try await Task.sleep(for: .seconds(2))
            }
        }

        let store = FakeOutboxStore()
        let rec = OutboxRecord(id: 77, eventID: UUID(), subject: "forge.materials.v1.created", correlationID: "t1", payload: Data(), attempts: 0)
        store.enqueueBatch([rec])

        let relay = OutboxRelay(
            store: store,
            publisher: SlowPublisher(),
            wakeup: OutboxWakeup(),
            publishTimeout: .milliseconds(30),
            clock: FakeClock()
        )
        let processed = try await relay.processBatch()
        #expect(processed == 1)
        #expect(store.failed().count == 1)
        #expect(store.failed()[0].lastError.contains("timed out"))
    }
}
