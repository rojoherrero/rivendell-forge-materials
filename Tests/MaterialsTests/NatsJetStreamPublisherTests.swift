import Foundation
import NIOCore
import Testing
@testable import MaterialsCore

@Suite("NATS JetStream Publisher & Wire Protocol")
struct NatsJetStreamPublisherTests {
    @Test func wireProtocolParsesURLsBuildsFramesAndValidatesReplies() throws {
        let parsed = try NatsWireProtocol.parseURL("nats://nats.local:4223")
        #expect(parsed.host == "nats.local")
        #expect(parsed.port == 4223)

        let defaultPort = try NatsWireProtocol.parseURL("nats://localhost")
        #expect(defaultPort.port == 4222)

        #expect(throws: DomainError.self) {
            _ = try NatsWireProtocol.parseURL("not a url")
        }

        var pubBuf = NatsWireProtocol.buildRequestFrame(
            subject: "forge.materials.v1.created",
            inbox: "_INBOX.1",
            sid: 7,
            headers: [],
            payload: Data("hello".utf8)
        )
        let pubStr = pubBuf.readString(length: pubBuf.readableBytes) ?? ""
        #expect(pubStr.contains("CONNECT "))
        #expect(pubStr.contains("SUB _INBOX.1 7\r\nUNSUB 7 1\r\n"))
        #expect(pubStr.contains("PUB forge.materials.v1.created _INBOX.1 5\r\nhello\r\n"))

        var hpubBuf = NatsWireProtocol.buildRequestFrame(
            subject: "forge.materials.v1.created",
            inbox: "_INBOX.2",
            sid: 8,
            headers: [("Nats-Msg-Id", "ev-1"), ("X-Correlation-Id", "corr-1")],
            payload: Data("abc".utf8)
        )
        let hpubStr = hpubBuf.readString(length: hpubBuf.readableBytes) ?? ""
        #expect(hpubStr.contains("HPUB forge.materials.v1.created _INBOX.2 "))
        #expect(hpubStr.contains("NATS/1.0\r\nNats-Msg-Id: ev-1\r\nX-Correlation-Id: corr-1\r\n\r\nabc\r\n"))

        #expect(try NatsWireProtocol.parseMsgByteCount(line: "MSG _INBOX.1 1 12") == 12)
        #expect(throws: DomainError.self) {
            _ = try NatsWireProtocol.parseMsgByteCount(line: "MSG bad")
        }

        let hmsg = try NatsWireProtocol.parseHMsgLengths(line: "HMSG _INBOX.1 1 10 25")
        #expect(hmsg.headerLength == 10)
        #expect(hmsg.totalLength == 25)
        #expect(throws: DomainError.self) {
            _ = try NatsWireProtocol.parseHMsgLengths(line: "HMSG _INBOX.1 1 30 20")
        }

        // Stream create reply validation: ok, 10058 already exists, other error
        try NatsWireProtocol.validateStreamCreateReply(Data(#"{"config":{"name":"FORGE_MATERIALS"}}"#.utf8), streamName: "FORGE_MATERIALS")
        try NatsWireProtocol.validateStreamCreateReply(Data(#"{"error":{"err_code":10058,"description":"already exists"}}"#.utf8), streamName: "FORGE_MATERIALS")
        #expect(throws: DomainError.self) {
            try NatsWireProtocol.validateStreamCreateReply(Data(#"{"error":{"err_code":10059,"description":"storage full"}}"#.utf8), streamName: "FORGE_MATERIALS")
        }

        // PubAck validation: valid, invalid JSON, error object, missing stream
        try NatsWireProtocol.validatePubAck(Data(#"{"stream":"FORGE_MATERIALS","seq":1}"#.utf8), subject: "s")
        #expect(throws: DomainError.self) {
            try NatsWireProtocol.validatePubAck(Data("not-json".utf8), subject: "s")
        }
        #expect(throws: DomainError.self) {
            try NatsWireProtocol.validatePubAck(Data(#"{"error":{"description":"no space"}}"#.utf8), subject: "s")
        }
        #expect(throws: DomainError.self) {
            try NatsWireProtocol.validatePubAck(Data(#"{"seq":1}"#.utf8), subject: "s")
        }
    }

    @Test func publisherHandlesPingHMsgChunkedReadsEnsureStreamAndPublishRaw() async throws {
        let server = try await FakeNatsServer.start { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "INFO {\"server_id\":\"fake\"}\r\n"))
            let (inbox, captured) = try await FakeNatsServer.readUntilPublish(inbound: inbound)

            if captured.contains("$JS.API.STREAM.CREATE.") {
                // Send +OK, PING, then chunked MSG with 10058 (already exists)
                let body = #"{"error":{"err_code":10058,"description":"stream exists"}}"#
                try await outbound.write(ByteBuffer(string: "+OK\r\nPING\r\n"))
                try await outbound.write(ByteBuffer(string: "MSG \(inbox) 1 \(body.utf8.count)\r\n"))
                let bytes = Array(body.utf8)
                let mid = bytes.count / 2
                try await outbound.write(ByteBuffer(bytes: bytes[0..<mid]))
                try await outbound.write(ByteBuffer(bytes: bytes[mid..<bytes.count]))
                try await outbound.write(ByteBuffer(string: "\r\n"))
            } else if captured.contains("$JS.API.INFO") {
                let body = #"{"streams":1}"#
                try await outbound.write(ByteBuffer(string: "MSG \(inbox) 1 \(body.utf8.count)\r\n\(body)\r\n"))
            } else {
                // Reply with HMSG containing NATS/1.0 header + PubAck JSON
                let hdr = "NATS/1.0\r\nX-Test: 1\r\n\r\n"
                let body = #"{"stream":"FORGE_MATERIALS","seq":42}"#
                let total = hdr.utf8.count + body.utf8.count
                try await outbound.write(ByteBuffer(string: "HMSG \(inbox) 1 \(hdr.utf8.count) \(total)\r\n\(hdr)\(body)\r\n"))
            }
        }
        defer { Task { await server.stop() } }

        let publisher = try await NatsJetStreamPublisher.connect(url: "nats://127.0.0.1:\(server.port)")
        #expect(await publisher.isConnected())

        try await publisher.publishRaw(
            subject: "forge.materials.v1.created",
            eventID: UUID(),
            correlationID: "corr-nats-1",
            payload: Data("payload".utf8)
        )
        await publisher.close()
    }

    @Test func publisherReportsServerErrorsBadGreetingAndPrematureEOF() async throws {
        // -ERR reply
        let errServer = try await FakeNatsServer.start { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "INFO {}\r\n"))
            _ = try await FakeNatsServer.readUntilPublish(inbound: inbound)
            try await outbound.write(ByteBuffer(string: "-ERR 'Authorization Violation'\r\n"))
        }
        defer { Task { await errServer.stop() } }

        let errPub = NatsJetStreamPublisher(host: "127.0.0.1", port: errServer.port)
        await #expect(throws: DomainError.self) {
            try await errPub.publishRaw(subject: "s", eventID: UUID(), correlationID: "", payload: Data())
        }
        #expect(!(await errPub.isConnected()))

        // Missing INFO greeting
        let badGreetServer = try await FakeNatsServer.start { _, outbound in
            try await outbound.write(ByteBuffer(string: "HELLO\r\n"))
        }
        defer { Task { await badGreetServer.stop() } }

        let badGreetPub = NatsJetStreamPublisher(host: "127.0.0.1", port: badGreetServer.port)
        await #expect(throws: DomainError.self) {
            try await badGreetPub.ensureStream()
        }

        // Premature EOF before reply
        let eofServer = try await FakeNatsServer.start { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "INFO {}\r\n"))
            _ = try await FakeNatsServer.readUntilPublish(inbound: inbound)
        }
        defer { Task { await eofServer.stop() } }

        let eofPub = NatsJetStreamPublisher(host: "127.0.0.1", port: eofServer.port)
        await #expect(throws: DomainError.self) {
            try await eofPub.ensureStream()
        }

        // Premature EOF mid-payload during readExact
        let truncatedServer = try await FakeNatsServer.start { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "INFO {}\r\n"))
            let (inbox, _) = try await FakeNatsServer.readUntilPublish(inbound: inbound)
            try await outbound.write(ByteBuffer(string: "MSG \(inbox) 1 50\r\nshort"))
        }
        defer { Task { await truncatedServer.stop() } }

        let truncPub = NatsJetStreamPublisher(host: "127.0.0.1", port: truncatedServer.port)
        await #expect(throws: DomainError.self) {
            try await truncPub.ensureStream()
        }
    }
}
