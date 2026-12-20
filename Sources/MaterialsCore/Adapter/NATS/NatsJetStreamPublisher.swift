import Foundation
import NIOCore
import NIOPosix

public protocol RawEventPublisher: Sendable {
    func publishRaw(
        subject: String,
        eventID: UUID,
        correlationID: String,
        traceHeaders: [(String, String)],
        payload: Data
    ) async throws
}

public extension RawEventPublisher {
    func publishRaw(
        subject: String,
        eventID: UUID,
        correlationID: String,
        payload: Data
    ) async throws {
        try await publishRaw(
            subject: subject,
            eventID: eventID,
            correlationID: correlationID,
            traceHeaders: [],
            payload: payload
        )
    }
}

/// Zero-C-dependency SwiftNIO NATS JetStream producer speaking the standard NATS 2.x
/// `HPUB`/`SUB`/`PING` wire protocol over TCP. Avoids pulling in `libsodium-devel` on Linux.
public actor NatsJetStreamPublisher: RawEventPublisher {
    private let host: String
    private let port: Int
    public let streamName: String
    private let eventLoopGroup: EventLoopGroup
    private var nextSID: Int = 1

    public init(
        host: String,
        port: Int,
        streamName: String = "FORGE_MATERIALS",
        eventLoopGroup: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) {
        self.host = host
        self.port = port
        self.streamName = streamName
        self.eventLoopGroup = eventLoopGroup
    }

    public static func connect(url: String, streamName: String = "FORGE_MATERIALS") async throws -> NatsJetStreamPublisher {
        let (host, port) = try NatsWireProtocol.parseURL(url)
        let publisher = NatsJetStreamPublisher(host: host, port: port, streamName: streamName)
        try await publisher.ensureStream()
        return publisher
    }

    public func close() async {}

    public func isConnected() async -> Bool {
        do {
            let reply = try await sendRequest(subject: "$JS.API.INFO", headers: [], payload: Data())
            return !reply.isEmpty
        } catch {
            return false
        }
    }

    public func ensureStream() async throws {
        let reqBody: [String: Any] = [
            "name": streamName,
            "subjects": ["forge.materials.v1.>"],
            "storage": "file",
        ]
        let payload = try JSONSerialization.data(withJSONObject: reqBody)
        let reply = try await sendRequest(
            subject: "$JS.API.STREAM.CREATE.\(streamName)",
            headers: [],
            payload: payload
        )
        try NatsWireProtocol.validateStreamCreateReply(reply, streamName: streamName)
    }

    public func publishRaw(
        subject: String,
        eventID: UUID,
        correlationID: String,
        traceHeaders: [(String, String)],
        payload: Data
    ) async throws {
        var headers: [(String, String)] = [
            ("Nats-Msg-Id", eventID.uuidString.lowercased()),
            ("X-Event-Type", subject),
        ]
        if !correlationID.isEmpty {
            headers.append(("X-Correlation-Id", correlationID))
        }
        for (rawKey, rawValue) in traceHeaders {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !value.isEmpty {
                headers.append((key, value))
            }
        }

        let ackData = try await sendRequest(subject: subject, headers: headers, payload: payload)
        try NatsWireProtocol.validatePubAck(ackData, subject: subject)
    }

    // MARK: - NATS 2.x Wire Protocol (Short-Lived Request/Reply)

    private func sendRequest(
        subject: String,
        headers: [(String, String)],
        payload: Data
    ) async throws -> Data {
        let sid = nextSID
        nextSID += 1
        let inbox = "_INBOX.materials.\(UUID().uuidString.lowercased())"

        let channel = try await ClientBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(5))
            .connect(host: host, port: port) { ch in
                ch.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: ch)
                }
            }

        return try await channel.executeThenClose { inbound, outbound in
            var reader = NatsLineReader(iterator: inbound.makeAsyncIterator())

            guard let infoLine = try await reader.readLine(), infoLine.hasPrefix("INFO ") else {
                throw DomainError.unavailable("expected NATS INFO greeting")
            }

            let out = NatsWireProtocol.buildRequestFrame(
                subject: subject,
                inbox: inbox,
                sid: sid,
                headers: headers,
                payload: payload
            )
            try await outbound.write(out)

            return try await Self.readReply(reader: &reader, outbound: outbound)
        }
    }

    private static func readReply(
        reader: inout NatsLineReader,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    ) async throws -> Data {
        while let line = try await reader.readLine() {
            if line == "PING" {
                var pong = ByteBuffer()
                pong.writeString("PONG\r\n")
                try await outbound.write(pong)
                continue
            }
            if line == "+OK" || line == "PONG" || line.hasPrefix("INFO ") {
                continue
            }
            if line.hasPrefix("-ERR ") {
                throw DomainError.unavailable("NATS server error: \(line)")
            }
            if line.hasPrefix("MSG ") {
                let byteCount = try NatsWireProtocol.parseMsgByteCount(line: line)
                let body = try await reader.readExact(byteCount)
                _ = try await reader.readExact(2) // trailing \r\n
                return body
            }
            if line.hasPrefix("HMSG ") {
                let (hdrLen, totalLen) = try NatsWireProtocol.parseHMsgLengths(line: line)
                let full = try await reader.readExact(totalLen)
                _ = try await reader.readExact(2) // trailing \r\n
                return full.subdata(in: hdrLen..<totalLen)
            }
        }
        throw DomainError.unavailable("NATS connection closed before receiving JetStream reply")
    }
}

private struct NatsLineReader {
    var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    var buffer = ByteBuffer()

    mutating func readLine() async throws -> String? {
        while true {
            let readable = buffer.readableBytesView
            if readable.count >= 2 {
                var idx = readable.startIndex
                let end = readable.index(before: readable.endIndex)
                while idx < end {
                    if readable[idx] == 0x0D && readable[readable.index(after: idx)] == 0x0A {
                        let lineLen = readable.distance(from: readable.startIndex, to: idx)
                        let str = buffer.readString(length: lineLen) ?? ""
                        buffer.moveReaderIndex(forwardBy: 2)
                        return str
                    }
                    idx = readable.index(after: idx)
                }
            }
            guard var next = try await iterator.next() else {
                return nil
            }
            buffer.writeBuffer(&next)
        }
    }

    mutating func readExact(_ count: Int) async throws -> Data {
        while buffer.readableBytes < count {
            guard var next = try await iterator.next() else {
                throw DomainError.unavailable("unexpected EOF reading NATS payload")
            }
            buffer.writeBuffer(&next)
        }
        guard let bytes = buffer.readBytes(length: count) else {
            throw DomainError.unavailable("failed to read \(count) bytes from NATS buffer")
        }
        return Data(bytes)
    }
}
