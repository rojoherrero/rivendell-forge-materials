import Foundation
import NIOCore
import NIOPosix

public protocol RawEventPublisher: Sendable {
    func publishRaw(
        subject: String,
        eventID: UUID,
        correlationID: String,
        payload: Data
    ) async throws
}

/// Zero-C-dependency SwiftNIO NATS JetStream producer speaking the standard NATS 2.x
/// `HPUB`/`SUB`/`PING` wire protocol over TCP. Avoids pulling in `libsodium-devel` on Linux.
public actor NatsJetStreamPublisher: RawEventPublisher {
    private let host: String
    private let port: Int
    public let streamName: String
    private let eventLoopGroup: EventLoopGroup

    private var connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>?
    private var readBuffer = ByteBuffer()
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
        guard let components = URLComponents(string: url),
              let host = components.host, !host.isEmpty
        else {
            throw DomainError.validation("invalid NATS_URL: \(url)")
        }
        let port = components.port ?? 4222
        let publisher = NatsJetStreamPublisher(host: host, port: port, streamName: streamName)
        try await publisher.ensureStream()
        return publisher
    }

    public func close() async {
        if let conn = connection {
            try? await conn.channel.close()
            self.connection = nil
        }
    }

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
        if let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
           let errObj = obj["error"] as? [String: Any]
        {
            let errCode = errObj["err_code"] as? Int ?? 0
            // 10058 = stream name already in use with matching config
            if errCode != 10058 {
                let desc = errObj["description"] as? String ?? "unknown JetStream stream create error"
                throw DomainError.unavailable("ensure stream \(streamName): \(desc)")
            }
        }
    }

    public func publishRaw(
        subject: String,
        eventID: UUID,
        correlationID: String,
        payload: Data
    ) async throws {
        var headers: [(String, String)] = [
            ("Nats-Msg-Id", eventID.uuidString.lowercased()),
            ("X-Event-Type", subject),
        ]
        if !correlationID.isEmpty {
            headers.append(("X-Correlation-Id", correlationID))
        }

        let ackData = try await sendRequest(subject: subject, headers: headers, payload: payload)
        guard let ackObj = try? JSONSerialization.jsonObject(with: ackData) as? [String: Any] else {
            throw DomainError.unavailable("invalid JetStream PubAck for \(subject)")
        }
        if let errObj = ackObj["error"] as? [String: Any] {
            let desc = errObj["description"] as? String ?? "JetStream publish error"
            throw DomainError.unavailable("JetStream publish \(subject) failed: \(desc)")
        }
        guard ackObj["stream"] != nil else {
            throw DomainError.unavailable("unexpected JetStream ack response for \(subject)")
        }
    }

    // MARK: - NATS 2.x Wire Protocol (Short-Lived Request/Reply per Call or Reused Channel)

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

            // 1. Read server INFO greeting
            guard let infoLine = try await reader.readLine(), infoLine.hasPrefix("INFO ") else {
                throw DomainError.unavailable("expected NATS INFO greeting")
            }

            // 2. Send CONNECT + SUB inbox + UNSUB 1 + PUB/HPUB + PING
            let connectCmd = "CONNECT {\"verbose\":false,\"pedantic\":false,\"headers\":true,\"lang\":\"swift\",\"version\":\"1.0.0\",\"name\":\"rivendell-forge-materials\"}\r\n"
            let subCmd = "SUB \(inbox) \(sid)\r\nUNSUB \(sid) 1\r\n"

            var out = ByteBuffer()
            out.writeString(connectCmd)
            out.writeString(subCmd)

            if headers.isEmpty {
                out.writeString("PUB \(subject) \(inbox) \(payload.count)\r\n")
                out.writeBytes(payload)
                out.writeString("\r\n")
            } else {
                var hdrStr = "NATS/1.0\r\n"
                for (k, v) in headers {
                    hdrStr += "\(k): \(v)\r\n"
                }
                hdrStr += "\r\n"
                let hdrBytes = Data(hdrStr.utf8)
                let totalLen = hdrBytes.count + payload.count
                out.writeString("HPUB \(subject) \(inbox) \(hdrBytes.count) \(totalLen)\r\n")
                out.writeBytes(hdrBytes)
                out.writeBytes(payload)
                out.writeString("\r\n")
            }

            try await outbound.write(out)

            // 3. Read until MSG/HMSG arrives on inbox (answering PINGs if any)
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
                    // MSG <subject> <sid> [reply-to] <#bytes>
                    let parts = line.split(separator: " ")
                    guard let byteCountStr = parts.last, let byteCount = Int(byteCountStr) else {
                        throw DomainError.unavailable("malformed NATS MSG header: \(line)")
                    }
                    let body = try await reader.readExact(byteCount)
                    _ = try await reader.readExact(2) // trailing \r\n
                    return body
                }
                if line.hasPrefix("HMSG ") {
                    // HMSG <subject> <sid> [reply-to] <#hdr-bytes> <#total-bytes>
                    let parts = line.split(separator: " ")
                    guard parts.count >= 5,
                          let hdrLen = Int(parts[parts.count - 2]),
                          let totalLen = Int(parts[parts.count - 1]),
                          totalLen >= hdrLen
                    else {
                        throw DomainError.unavailable("malformed NATS HMSG header: \(line)")
                    }
                    let full = try await reader.readExact(totalLen)
                    _ = try await reader.readExact(2) // trailing \r\n
                    return full.subdata(in: hdrLen..<totalLen)
                }
            }
            throw DomainError.unavailable("NATS connection closed before receiving JetStream reply")
        }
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
