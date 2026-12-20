import Crypto
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import NIOPosix
import OTel
import ServiceLifecycle
import Testing
import Tracing
@testable import MaterialsCore

@Suite("OpenTelemetry Observability & Propagation")
struct ObservabilityTests {
    // MARK: - Bootstrap & Config Mapping

    @Test func bootstrapNoOpModeAndOTelConfigurationMapping() throws {
        // Empty endpoint -> clean silent no-op (returns nil, zero network calls or OTel services)
        let disabledCfg = ObservabilityConfig.default
        let result = try OTelBootstrap.bootstrapIfEnabled(config: disabledCfg)
        #expect(result == nil)

        // Traces & Logs endpoint normalization (including trailing slashes & Aspire Dashboard base URL)
        #expect(OTelBootstrap.tracesEndpointURL(from: "") == "")
        #expect(OTelBootstrap.tracesEndpointURL(from: "///") == "")
        #expect(OTelBootstrap.tracesEndpointURL(from: "http://aspire-dashboard:18890") == "http://aspire-dashboard:18890/v1/traces")
        #expect(OTelBootstrap.tracesEndpointURL(from: "http://aspire-dashboard:18890///") == "http://aspire-dashboard:18890/v1/traces")
        #expect(OTelBootstrap.tracesEndpointURL(from: "http://aspire-dashboard:18890/v1/traces") == "http://aspire-dashboard:18890/v1/traces")

        #expect(OTelBootstrap.logsEndpointURL(from: "") == "")
        #expect(OTelBootstrap.logsEndpointURL(from: "///") == "")
        #expect(OTelBootstrap.logsEndpointURL(from: "http://aspire-dashboard:18890") == "http://aspire-dashboard:18890/v1/logs")
        #expect(OTelBootstrap.logsEndpointURL(from: "http://aspire-dashboard:18890/") == "http://aspire-dashboard:18890/v1/logs")
        #expect(OTelBootstrap.logsEndpointURL(from: "http://aspire-dashboard:18890/v1/logs") == "http://aspire-dashboard:18890/v1/logs")

        // OTel.Configuration enables OTLP/HTTP+Protobuf traces & logs, keeps metrics disabled
        let enabledCfg = ObservabilityConfig(
            serviceName: "rivendell-forge-materials",
            otlpEndpoint: "http://aspire-dashboard:18890/",
            sampler: "parentbased_traceidratio",
            samplerArg: 0.5
        )
        let otel = OTelBootstrap.makeOTelConfiguration(from: enabledCfg, logLevel: .debug)
        #expect(otel.serviceName == "rivendell-forge-materials")
        #expect(otel.logs.enabled)
        #expect(otel.logs.otlpExporter.protocol == .httpProtobuf)
        #expect(otel.logs.otlpExporter.endpoint == "http://aspire-dashboard:18890/v1/logs")
        #expect(!otel.metrics.enabled)
        #expect(otel.traces.enabled)
        #expect(otel.traces.otlpExporter.protocol == .httpProtobuf)
        #expect(otel.traces.otlpExporter.endpoint == "http://aspire-dashboard:18890/v1/traces")

        // Exercise all Logger.Level -> OTel LogLevel mappings
        for level in [Logger.Level.trace, .debug, .info, .notice, .warning, .error, .critical] {
            _ = OTelBootstrap.makeLogLevel(level)
        }

        // Exercise all 6 supported samplers + fallback
        for name in [
            "always_on",
            "always_off",
            "traceidratio",
            "parentbased_always_on",
            "parentbased_always_off",
            "parentbased_traceidratio",
            "unknown_fallback",
        ] {
            _ = OTelBootstrap.makeSampler(name: name, arg: 0.25)
        }

        // Exercise real OTel.makeLoggingBackend + MultiplexLogHandler composition alongside JSONDailyLogHandler
        var noNetCfg = otel
        noNetCfg.logs.exporter = .none
        let logBackend = try OTel.makeLoggingBackend(configuration: noNetCfg)
        let bootstrapRes = OTelBootstrapResult(
            logHandlerFactory: logBackend.factory,
            services: [logBackend.service]
        )
        #expect(bootstrapRes.services.count == 1)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("materials-mux-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let clock = FakeClock(Date(timeIntervalSince1970: 1_797_206_400))
        let sink = try DailyFileSink(dir: tmpDir.path, prefix: "materials", now: { clock.now() })
        defer { sink.close() }

        let spy = SpyLogHandlerBox()
        let mux = ForgeLogging.makeHandler(
            label: "materials.mux.test",
            fileSink: sink,
            level: .info,
            additionalHandlerFactory: { label in
                MultiplexLogHandler([
                    bootstrapRes.logHandlerFactory(label),
                    SpyLogHandler(box: spy),
                ])
            }
        )
        let testTracer = W3CTestTracer()
        withTracer(testTracer) {
            withSpan("mux-span") { _ in
                mux.log(
                    event: LogEvent(
                        level: .info,
                        message: "multiplexed log entry",
                        metadata: ["request_id": "req-mux-1"],
                        source: "Tests",
                        file: #file,
                        function: #function,
                        line: #line
                    )
                )
            }
        }
        sink.close()

        let jsonl = try String(
            contentsOf: tmpDir.appendingPathComponent("materials-2026-12-14.log"),
            encoding: .utf8
        )
        let span = try #require(testTracer.finishedSpans().first)
        #expect(jsonl.contains("\"msg\":\"multiplexed log entry\""))
        #expect(jsonl.contains("\"trace_id\":\"\(span.traceID)\""))
        #expect(jsonl.contains("\"span_id\":\"\(span.spanID)\""))
        #expect(spy.messages() == ["multiplexed log entry"])
    }

    // MARK: - TracePropagation & DailyJSONLogHandler Correlation

    @Test func traceparentValidationAndLogHandlerEnrichment() async throws {
        // Invalid & all-zero traceparent values must be rejected (never emit all-zeros)
        #expect(TracePropagation.parseTraceparent("") == nil)
        #expect(TracePropagation.parseTraceparent("invalid") == nil)
        #expect(TracePropagation.parseTraceparent("00-00000000000000000000000000000000-1111111111111111-01") == nil)
        #expect(TracePropagation.parseTraceparent("00-0123456789abcdef0123456789abcdef-0000000000000000-01") == nil)
        #expect(TracePropagation.parseTraceparent("00-zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz-1111111111111111-01") == nil)

        let parsed = try #require(
            TracePropagation.parseTraceparent("00-4BF92F3577B34DA6A3CE929D0E0E4736-00F067AA0BA902B7-01")
        )
        #expect(parsed.traceID == "4bf92f3577b34da6a3ce929d0e0e4736")
        #expect(parsed.spanID == "00f067aa0ba902b7")

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("materials-otel-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let clock = FakeClock(Date(timeIntervalSince1970: 1_797_206_400)) // 2026-12-14T00:00:00Z
        let sink = try DailyFileSink(dir: tmpDir.path, prefix: "materials", now: { clock.now() })
        defer { sink.close() }

        let handler = JSONDailyLogHandler(label: "materials.otel.test", fileSink: sink, level: .info)

        // 1. No-op / outside span: omit trace_id & span_id
        handler.log(
            event: LogEvent(
                level: .info,
                message: "no-span-log",
                metadata: nil,
                source: "Tests",
                file: #file,
                function: #function,
                line: #line
            )
        )

        // 2. Inside W3CTestTracer active span: emit matching trace_id & span_id
        let testTracer = W3CTestTracer()
        withTracer(testTracer) {
            withSpan("log-correlation-span") { _ in
                handler.log(
                    event: LogEvent(
                        level: .info,
                        message: "with-test-tracer-span",
                        metadata: ["request_id": "req-log-1"],
                        source: "Tests",
                        file: #file,
                        function: #function,
                        line: #line
                    )
                )
            }
        }

        // 3. Inside real swift-otel OTelTracer (exporter = .none): emit via OTel metadata provider
        var otelCfg = OTelBootstrap.makeOTelConfiguration(
            from: ObservabilityConfig(
                serviceName: "materials-unit-test",
                otlpEndpoint: "http://127.0.0.1:4318",
                sampler: "always_on",
                samplerArg: 1.0
            )
        )
        otelCfg.traces.exporter = .none
        let otelBackend = try OTel.makeTracingBackend(configuration: otelCfg)
        withTracer(otelBackend.factory) {
            withSpan("real-otel-span") { _ in
                handler.log(
                    event: LogEvent(
                        level: .info,
                        message: "with-real-otel-span",
                        metadata: nil,
                        source: "Tests",
                        file: #file,
                        function: #function,
                        line: #line
                    )
                )
            }
        }

        sink.close()
        let content = try String(
            contentsOf: tmpDir.appendingPathComponent("materials-2026-12-14.log"),
            encoding: .utf8
        )
        let lines = content.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)

        let rec0 = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(rec0["msg"] as? String == "no-span-log")
        #expect(rec0["trace_id"] == nil)
        #expect(rec0["span_id"] == nil)

        let rec1 = try #require(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        let recordedTestSpan = try #require(testTracer.finishedSpans().first)
        #expect(rec1["msg"] as? String == "with-test-tracer-span")
        #expect(rec1["trace_id"] as? String == recordedTestSpan.traceID)
        #expect(rec1["span_id"] as? String == recordedTestSpan.spanID)

        let rec2 = try #require(JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        #expect(rec2["msg"] as? String == "with-real-otel-span")
        let otelTraceID = try #require(rec2["trace_id"] as? String)
        let otelSpanID = try #require(rec2["span_id"] as? String)
        #expect(TracePropagation.isValidTraceID(otelTraceID))
        #expect(TracePropagation.isValidSpanID(otelSpanID))
    }

    // MARK: - HTTP Tracing Middleware

    @Test func httpMiddlewareSkipsProbesExtractsW3CAndMarks5xxErrors() async throws {
        let uow = InMemoryMaterialsUoW()
        let service = MaterialsService(uow: uow, clock: FakeClock())
        let verifier = StaticTokenVerifier([
            "smith-tok": makeClaims(email: "smith@rivendell.elf", roles: [.smith]),
        ])
        let router = MaterialsHTTP.buildRouter(
            service: service,
            verifier: verifier,
            readiness: StubReadinessChecker()
        )
        let app = Application(router: router)

        let tracer = W3CTestTracer()
        let upstreamTraceID = "4bf92f3577b34da6a3ce929d0e0e4736"
        let upstreamSpanID = "00f067aa0ba902b7"

        try await withTracer(tracer) {
            try await app.test(.router) { client in
                // /healthz & /readyz must NOT create spans
                try await client.execute(uri: "/healthz", method: .get) { res in
                    #expect(res.status == .ok)
                }
                try await client.execute(uri: "/readyz", method: .get) { res in
                    #expect(res.status == .ok)
                }
                #expect(tracer.finishedSpans().isEmpty)

                // Traced GET /v1/materials extracts W3C headers & tags forge.request_id
                try await client.execute(
                    uri: "/v1/materials",
                    method: .get,
                    headers: [
                        .authorization: "Bearer smith-tok",
                        HTTPField.Name("x-request-id")!: "req-otel-http-1",
                        HTTPField.Name("traceparent")!: "00-\(upstreamTraceID)-\(upstreamSpanID)-01",
                        HTTPField.Name("tracestate")!: "forge=rivendell",
                    ]
                ) { res in
                    #expect(res.status == .ok)
                    #expect(res.headers[HTTPField.Name("x-request-id")!] == "req-otel-http-1")
                }

                // 5xx response marks span status as error
                uow.setForcedError(DomainError.internalError("db failure"))
                try await client.execute(
                    uri: "/v1/materials",
                    method: .get,
                    headers: [.authorization: "Bearer smith-tok"]
                ) { res in
                    #expect(res.status == .internalServerError)
                }
            }
        }

        let spans = tracer.finishedSpans()
        #expect(spans.count == 2)

        let okSpan = spans[0]
        #expect(okSpan.operationName == "GET /v1/materials")
        #expect(okSpan.kind == .server)
        #expect(okSpan.traceID == upstreamTraceID)
        #expect(okSpan.parentSpanID == upstreamSpanID)
        #expect(okSpan.tracestate == "forge=rivendell")
        #expect(okSpan.attributes["http.request.method"]?.toSpanAttribute() == .string("GET"))
        #expect(okSpan.attributes["url.path"]?.toSpanAttribute() == .string("/v1/materials"))
        #expect(okSpan.attributes["http.response.status_code"]?.toSpanAttribute() == .int64(200))
        #expect(okSpan.attributes["forge.request_id"]?.toSpanAttribute() == .string("req-otel-http-1"))
        #expect(okSpan.status == nil)

        let errSpan = spans[1]
        #expect(errSpan.attributes["http.response.status_code"]?.toSpanAttribute() == .int64(500))
        #expect(errSpan.status?.code == .error)
    }

    @Test func httpMiddlewareRecordsUncaughtThrownError() async throws {
        struct BoomError: Error {}
        let router = Router(context: MaterialsRequestContext.self)
        router.addMiddleware {
            HTTPTracingMiddleware()
        }
        router.get("/boom") { _, _ -> Response in
            throw BoomError()
        }
        let app = Application(router: router)
        let tracer = W3CTestTracer()

        try await withTracer(tracer) {
            try await app.test(.router) { client in
                try await client.execute(uri: "/boom", method: .get) { _ in }
            }
        }

        let span = try #require(tracer.finishedSpans().first)
        #expect(span.status?.code == .error)
        #expect(!span.errorDescriptions.isEmpty)
    }

    // MARK: - gRPC Server Interceptor

    @Test func grpcInterceptorExtractsW3CAndMarksErrors() async throws {
        let interceptor = GRPCTracingInterceptor()
        let descriptor = MethodDescriptor(
            fullyQualifiedService: "forge.materials.v1.MaterialsService",
            method: "CheckAvailability"
        )
        let serverCtx = ServerContext(
            descriptor: descriptor,
            remotePeer: "in-process:1",
            localPeer: "in-process:0",
            cancellation: ServerContext.RPCCancellationHandle()
        )
        let upstreamTraceID = "0af7651916cd43dd8448eb211c80319c"
        let upstreamSpanID = "b7ad6b7169203331"

        var md = Metadata()
        md.addString("00-\(upstreamTraceID)-\(upstreamSpanID)-01", forKey: "traceparent")
        md.addString("vendor=forge", forKey: "tracestate")
        md.addString("grpc-req-42", forKey: "x-request-id")

        let tracer = W3CTestTracer()

        try await withTracer(tracer) {
            // 1. Successful RPC
            let okReq = StreamingServerRequest<String>(
                metadata: md,
                messages: RPCAsyncSequence(wrapping: AsyncThrowingStream { $0.finish() })
            )
            let okResp: StreamingServerResponse<String> = try await interceptor.intercept(
                request: okReq,
                context: serverCtx
            ) { _, _ in
                StreamingServerResponse(single: ServerResponse(message: "ok"))
            }
            if case .failure = okResp.accepted {
                Issue.record("expected accepted response")
            }

            // 2. Rejected response (.failure(RPCError))
            let rejReq = StreamingServerRequest<String>(
                metadata: md,
                messages: RPCAsyncSequence(wrapping: AsyncThrowingStream { $0.finish() })
            )
            _ = try await interceptor.intercept(
                request: rejReq,
                context: serverCtx
            ) { _, _ -> StreamingServerResponse<String> in
                StreamingServerResponse(of: String.self, error: RPCError(code: .permissionDenied, message: "denied"))
            }

            // 3. Thrown RPCError
            let errReq = StreamingServerRequest<String>(
                metadata: Metadata(),
                messages: RPCAsyncSequence(wrapping: AsyncThrowingStream { $0.finish() })
            )
            await #expect(throws: RPCError.self) {
                let _: StreamingServerResponse<String> = try await interceptor.intercept(
                    request: errReq,
                    context: serverCtx
                ) { _, _ in
                    throw RPCError(code: .internalError, message: "boom")
                }
            }
        }

        let spans = tracer.finishedSpans()
        #expect(spans.count == 3)

        let okSpan = spans[0]
        #expect(okSpan.operationName == "forge.materials.v1.MaterialsService/CheckAvailability")
        #expect(okSpan.kind == .server)
        #expect(okSpan.traceID == upstreamTraceID)
        #expect(okSpan.parentSpanID == upstreamSpanID)
        #expect(okSpan.tracestate == "vendor=forge")
        #expect(okSpan.attributes["rpc.system"]?.toSpanAttribute() == .string("grpc"))
        #expect(okSpan.attributes["rpc.service"]?.toSpanAttribute() == .string("forge.materials.v1.MaterialsService"))
        #expect(okSpan.attributes["rpc.method"]?.toSpanAttribute() == .string("CheckAvailability"))
        #expect(okSpan.attributes["forge.request_id"]?.toSpanAttribute() == .string("grpc-req-42"))
        #expect(okSpan.attributes["rpc.grpc.status_code"]?.toSpanAttribute() == .int64(0))
        #expect(okSpan.status == nil)

        #expect(spans[1].status?.code == .error)
        #expect(!spans[1].errorDescriptions.isEmpty)
        #expect(spans[2].status?.code == .error)
        #expect(spans[2].attributes["forge.request_id"] == nil)
    }

    // MARK: - Outbound JWKS W3C Header Injection

    @Test func jwksFetcherInjectsW3CHeadersOnOutboundRequest() async throws {
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = JwksTokenVerifier.base64URLEncode(priv.publicKey.rawRepresentation)
        let jwksBody = #"{"keys":[{"kty":"OKP","crv":"Ed25519","kid":"k1","x":"\#(pubB64)"}]}"#

        let capturedHeaders = CapturedStringBox()
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        let port = try #require(serverChannel.channel.localAddress?.port)

        let serverTask = Task {
            try await serverChannel.executeThenClose { inbound in
                for try await clientChannel in inbound {
                    try await clientChannel.executeThenClose { reqIn, respOut in
                        var collected = ""
                        for try await var chunk in reqIn {
                            collected += chunk.readString(length: chunk.readableBytes) ?? ""
                            if collected.contains("\r\n\r\n") {
                                break
                            }
                        }
                        capturedHeaders.set(collected)
                        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(jwksBody.utf8.count)\r\nConnection: close\r\n\r\n\(jwksBody)"
                        try await respOut.write(ByteBuffer(string: response))
                    }
                    break
                }
            }
        }
        defer { serverTask.cancel() }

        let verifier = JwksTokenVerifier(
            jwksURL: "http://127.0.0.1:\(port)/.well-known/jwks.json",
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge",
            httpTimeout: 2
        )

        let tracer = W3CTestTracer()
        let rootTraceID = "1234567890abcdef1234567890abcdef"
        let rootSpanID = "abcdef0123456789"
        try await withTracer(tracer) {
            let parentCtx = TracePropagation.extractContext(
                traceparent: "00-\(rootTraceID)-\(rootSpanID)-01",
                tracestate: "forge=jwks"
            )
            try await withSpan("inbound-request", context: parentCtx, ofKind: .server) { _ in
                try await verifier.refresh(force: true)
            }
        }
        _ = try? await serverTask.value

        let rawReq = capturedHeaders.get().lowercased()
        #expect(rawReq.contains("traceparent: 00-\(rootTraceID)-"))
        #expect(rawReq.contains("tracestate: forge=jwks"))

        let clientSpan = try #require(tracer.finishedSpans().first { $0.kind == .client })
        #expect(clientSpan.traceID == rootTraceID)
        #expect(clientSpan.attributes["http.response.status_code"]?.toSpanAttribute() == .int64(200))
    }

    // MARK: - Outbox Relay & NATS HPUB Propagation

    @Test func outboxRelayCreatesProducerSpanAndInjectsLowercaseNatsHeaders() async throws {
        let upstreamTraceID = "fedcba9876543210fedcba9876543210"
        let upstreamSpanID = "1122334455667788"
        let eventID = UUID()
        let rec = OutboxRecord(
            id: 10,
            eventID: eventID,
            subject: "forge.materials.v1.created",
            correlationID: "corr-outbox-1",
            payload: Data("payload".utf8),
            attempts: 0,
            traceparent: "00-\(upstreamTraceID)-\(upstreamSpanID)-01",
            tracestate: "forge=outbox"
        )

        let store = FakeOutboxStore(batches: [[rec]])
        let publisher = FakeRawPublisher()
        let relay = OutboxRelay(
            store: store,
            publisher: publisher,
            wakeup: OutboxWakeup(),
            clock: FakeClock()
        )

        let tracer = W3CTestTracer()
        let processed = try await withTracer(tracer) {
            try await relay.processBatch()
        }
        #expect(processed == 1)

        let producerSpan = try #require(tracer.finishedSpans().first)
        #expect(producerSpan.operationName == "forge.materials.v1.created publish")
        #expect(producerSpan.kind == .producer)
        #expect(producerSpan.traceID == upstreamTraceID)
        #expect(producerSpan.parentSpanID == upstreamSpanID)
        #expect(producerSpan.attributes["messaging.system"]?.toSpanAttribute() == .string("nats"))
        #expect(producerSpan.attributes["messaging.destination.name"]?.toSpanAttribute() == .string("forge.materials.v1.created"))
        #expect(producerSpan.attributes["messaging.message.id"]?.toSpanAttribute() == .string(eventID.uuidString.lowercased()))
        #expect(producerSpan.attributes["forge.correlation_id"]?.toSpanAttribute() == .string("corr-outbox-1"))

        let published = try #require(publisher.published().first)
        #expect(published.traceHeaders["traceparent"] == "00-\(upstreamTraceID)-\(producerSpan.spanID)-01")
        #expect(published.traceHeaders["tracestate"] == "forge=outbox")

        // Verify fallback in no-op mode preserves persisted traceparent & omits empty tracestate
        let fallbackHeaders = TracePropagation.natsTraceHeaders(
            from: nil,
            fallbackTraceparent: "00-\(upstreamTraceID)-\(upstreamSpanID)-01",
            fallbackTracestate: ""
        )
        #expect(fallbackHeaders.count == 1)
        #expect(fallbackHeaders[0].0 == "traceparent")
        #expect(fallbackHeaders[0].1 == "00-\(upstreamTraceID)-\(upstreamSpanID)-01")
    }

    @Test func natsPublisherEmitsLowercaseW3CHeadersInHPUBAndOmitsEmptyValues() async throws {
        let captured = CapturedStringBox()
        let server = try await FakeNatsServer.start { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "INFO {\"server_id\":\"fake\"}\r\n"))
            let (inbox, frame) = try await FakeNatsServer.readUntilPublish(inbound: inbound)
            captured.set(frame)
            let body = #"{"stream":"FORGE_MATERIALS","seq":1}"#
            try await outbound.write(ByteBuffer(string: "MSG \(inbox) 1 \(body.utf8.count)\r\n\(body)\r\n"))
        }
        defer { Task { await server.stop() } }

        let publisher = NatsJetStreamPublisher(host: "127.0.0.1", port: server.port)
        let eventID = UUID()
        let traceparent = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

        try await publisher.publishRaw(
            subject: "forge.materials.v1.created",
            eventID: eventID,
            correlationID: "corr-hpub-1",
            traceHeaders: [
                ("TraceParent", traceparent),
                ("tracestate", "   "),
            ],
            payload: Data("abc".utf8)
        )

        let frame = captured.get()
        #expect(frame.contains("HPUB forge.materials.v1.created "))
        #expect(frame.contains("Nats-Msg-Id: \(eventID.uuidString.lowercased())\r\n"))
        #expect(frame.contains("traceparent: \(traceparent)\r\n"))
        #expect(!frame.contains("tracestate:"))
    }
}

private final class CapturedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String = ""

    func set(_ newValue: String) {
        lock.withLock { value = newValue }
    }

    func get() -> String {
        lock.withLock { value }
    }
}

private final class SpyLogHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func append(_ message: String) {
        lock.withLock { recorded.append(message) }
    }

    func messages() -> [String] {
        lock.withLock { recorded }
    }
}

private struct SpyLogHandler: LogHandler, Sendable {
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]
    let box: SpyLogHandlerBox

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        box.append(event.message.description)
    }
}
