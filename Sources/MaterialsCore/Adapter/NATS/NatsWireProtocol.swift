import Foundation
import NIOCore

enum NatsWireProtocol {
    static let connectCommand =
        "CONNECT {\"verbose\":false,\"pedantic\":false,\"headers\":true,\"lang\":\"swift\",\"version\":\"1.0.0\",\"name\":\"rivendell-forge-materials\"}\r\n"

    static func parseURL(_ url: String) throws -> (host: String, port: Int) {
        guard let components = URLComponents(string: url),
              let host = components.host, !host.isEmpty
        else {
            throw DomainError.validation("invalid NATS_URL: \(url)")
        }
        return (host, components.port ?? 4222)
    }

    static func buildRequestFrame(
        subject: String,
        inbox: String,
        sid: Int,
        headers: [(String, String)],
        payload: Data
    ) -> ByteBuffer {
        var out = ByteBuffer()
        out.writeString(connectCommand)
        out.writeString("SUB \(inbox) \(sid)\r\nUNSUB \(sid) 1\r\n")

        if headers.isEmpty {
            out.writeString("PUB \(subject) \(inbox) \(payload.count)\r\n")
            out.writeBytes(payload)
            out.writeString("\r\n")
            return out
        }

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
        return out
    }

    static func parseMsgByteCount(line: String) throws -> Int {
        let parts = line.split(separator: " ")
        guard parts.count >= 4,
              let byteCountStr = parts.last,
              let byteCount = Int(byteCountStr),
              byteCount >= 0
        else {
            throw DomainError.unavailable("malformed NATS MSG header: \(line)")
        }
        return byteCount
    }

    static func parseHMsgLengths(line: String) throws -> (headerLength: Int, totalLength: Int) {
        let parts = line.split(separator: " ")
        guard parts.count >= 5,
              let hdrLen = Int(parts[parts.count - 2]),
              let totalLen = Int(parts[parts.count - 1]),
              hdrLen >= 0,
              totalLen >= hdrLen
        else {
            throw DomainError.unavailable("malformed NATS HMSG header: \(line)")
        }
        return (hdrLen, totalLen)
    }

    static func validateStreamCreateReply(_ reply: Data, streamName: String) throws {
        guard let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let errObj = obj["error"] as? [String: Any]
        else {
            return
        }
        let errCode = errObj["err_code"] as? Int ?? 0
        // 10058 = stream name already in use with matching config
        guard errCode == 10058 else {
            let desc = errObj["description"] as? String ?? "unknown JetStream stream create error"
            throw DomainError.unavailable("ensure stream \(streamName): \(desc)")
        }
    }

    static func validatePubAck(_ ackData: Data, subject: String) throws {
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
}
