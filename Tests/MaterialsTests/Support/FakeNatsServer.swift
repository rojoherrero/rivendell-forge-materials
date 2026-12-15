import Foundation
import NIOCore
import NIOPosix

/// Minimal in-process SwiftNIO TCP server that speaks NATS 2.x wire framing on `127.0.0.1:0`
/// for fast, deterministic unit tests of `NatsJetStreamPublisher` and `NatsLineReader`.
final class FakeNatsServer: @unchecked Sendable {
    typealias ConnectionHandler = @Sendable (
        NIOAsyncChannelInboundStream<ByteBuffer>,
        NIOAsyncChannelOutboundWriter<ByteBuffer>
    ) async throws -> Void

    let port: Int
    private let serverTask: Task<Void, Never>
    private let channel: NIOAsyncChannel<NIOAsyncChannel<ByteBuffer, ByteBuffer>, Never>

    private init(
        port: Int,
        channel: NIOAsyncChannel<NIOAsyncChannel<ByteBuffer, ByteBuffer>, Never>,
        serverTask: Task<Void, Never>
    ) {
        self.port = port
        self.channel = channel
        self.serverTask = serverTask
    }

    static func start(
        handler: @escaping ConnectionHandler
    ) async throws -> FakeNatsServer {
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0) { childChannel in
                childChannel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: childChannel)
                }
            }

        guard let port = serverChannel.channel.localAddress?.port else {
            throw NSError(domain: "FakeNatsServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "no local port"])
        }

        let task = Task<Void, Never> {
            _ = try? await serverChannel.executeThenClose { inbound, _ in
                for try await clientChannel in inbound {
                    _ = try? await clientChannel.executeThenClose { clientInbound, clientOutbound in
                        try? await handler(clientInbound, clientOutbound)
                    }
                }
            }
        }
        return FakeNatsServer(port: port, channel: serverChannel, serverTask: task)
    }

    func stop() async {
        serverTask.cancel()
        try? await channel.channel.close()
    }

    /// Reads bytes from the client until a `SUB <inbox> <sid>` line appears and returns `(inbox, rawRequest)`.
    static func readUntilPublish(
        inbound: NIOAsyncChannelInboundStream<ByteBuffer>
    ) async throws -> (inbox: String, captured: String) {
        var accumulated = ""
        for try await var buf in inbound {
            if let chunk = buf.readString(length: buf.readableBytes) {
                accumulated += chunk
            }
            if accumulated.contains("PUB ") || accumulated.contains("HPUB ") {
                let inbox = accumulated
                    .split(separator: "\r\n")
                    .first(where: { $0.hasPrefix("SUB ") })?
                    .split(separator: " ")
                    .dropFirst()
                    .first
                    .map(String.init) ?? "_INBOX.unknown"
                return (inbox, accumulated)
            }
        }
        return ("_INBOX.unknown", accumulated)
    }
}
