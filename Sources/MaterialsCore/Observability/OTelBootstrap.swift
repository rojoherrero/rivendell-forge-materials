import Foundation
import Logging
import OTel
import ServiceLifecycle
import Tracing

/// Output of conditional OpenTelemetry bootstrap when `observability.otlp_endpoint` is non-empty.
public struct OTelBootstrapResult: Sendable {
    /// OTLP log handler factory to multiplex alongside `JSONDailyLogHandler`.
    public let logHandlerFactory: @Sendable (String) -> any LogHandler
    /// Background OTel tracing & logging lifecycle services to register in `ServiceGroup`.
    public let services: [any Service]

    public init(
        logHandlerFactory: @escaping @Sendable (String) -> any LogHandler,
        services: [any Service]
    ) {
        self.logHandlerFactory = logHandlerFactory
        self.services = services
    }
}

/// Conditional OpenTelemetry tracing + structured log export bootstrap for `rivendell-forge-materials` (ADR 0012).
/// Preserves `JSONDailyLogHandler` via `MultiplexLogHandler` and keeps `MetricsSystem` disabled.
public enum OTelBootstrap {
    /// Bootstraps `swift-otel` OTLP/HTTP + Protobuf tracing and log export ONLY when `config.isEnabled` is true.
    ///
    /// - When `config.otlpEndpoint` is empty, performs no bootstrap (leaving the default silent no-op tracer
    ///   and pure `JSONDailyLogHandler` active with zero background tasks or network traffic) and returns `nil`.
    /// - When `config.otlpEndpoint` is non-empty:
    ///   1. Uses a standalone `JSONDailyLogHandler` for OTel internal diagnostics to avoid any log export feedback loop.
    ///   2. Bootstraps `InstrumentationSystem` with `OTel.makeTracingBackend`.
    ///   3. Creates the OTLP log handler factory via `OTel.makeLoggingBackend` for multiplexing with `JSONDailyLogHandler`.
    ///   4. Returns both lifecycle services for `ServiceGroup` graceful shutdown & flush.
    public static func bootstrapIfEnabled(
        config: ObservabilityConfig,
        logLevel: Logger.Level = .info,
        diagnosticFileSink: DailyFileSink? = nil
    ) throws -> OTelBootstrapResult? {
        guard config.isEnabled else {
            return nil
        }

        let diagnosticLogger = Logger(label: "materials.otel") { label in
            JSONDailyLogHandler(label: label, fileSink: diagnosticFileSink, level: .warning)
        }
        let otelConfig = makeOTelConfiguration(
            from: config,
            logLevel: logLevel,
            diagnosticLogger: diagnosticLogger
        )

        // Construct BOTH exporters before bootstrapping InstrumentationSystem so each
        // exporter's internal AsyncHTTPClient snapshots NoOpTracer instead of self-tracing
        // its own OTLP POSTs to /v1/traces and /v1/logs.
        let tracingBackend = try OTel.makeTracingBackend(configuration: otelConfig)
        let loggingBackend = try OTel.makeLoggingBackend(configuration: otelConfig)
        InstrumentationSystem.bootstrap(tracingBackend.factory)

        return OTelBootstrapResult(
            logHandlerFactory: loggingBackend.factory,
            services: [tracingBackend.service, loggingBackend.service]
        )
    }

    /// Builds an `OTel.Configuration` for OTLP/HTTP + Protobuf traces (`/v1/traces`) and logs (`/v1/logs`),
    /// with metrics disabled.
    public static func makeOTelConfiguration(
        from config: ObservabilityConfig,
        logLevel: Logger.Level = .info,
        diagnosticLogger: Logger = Logger(label: "materials.otel")
    ) -> OTel.Configuration {
        var otel = OTel.Configuration.default
        otel.serviceName = config.serviceName
        otel.diagnosticLogger = .custom(diagnosticLogger)
        otel.diagnosticLogLevel = .warning
        otel.propagators = [.traceContext]

        // Metrics remain deferred (ADR 0012).
        otel.metrics.enabled = false

        // OTLP/HTTP + Protobuf structured log export alongside JSONDailyLogHandler.
        otel.logs.enabled = true
        otel.logs.level = makeLogLevel(logLevel)
        otel.logs.exporter = .otlp
        otel.logs.otlpExporter.protocol = .httpProtobuf
        otel.logs.otlpExporter.endpoint = logsEndpointURL(from: config.otlpEndpoint)

        // OTLP/HTTP + Protobuf distributed trace export.
        otel.traces.enabled = true
        otel.traces.exporter = .otlp
        otel.traces.otlpExporter.protocol = .httpProtobuf
        otel.traces.otlpExporter.endpoint = tracesEndpointURL(from: config.otlpEndpoint)
        otel.traces.sampler = makeSampler(name: config.sampler, arg: config.samplerArg)
        return otel
    }

    /// Normalizes a base OTLP/HTTP endpoint (e.g. `http://aspire-dashboard:18890`) to `<base>/v1/traces`,
    /// trimming trailing slashes and preserving endpoints that already terminate with `/v1/traces`.
    public static func tracesEndpointURL(from rawEndpoint: String) -> String {
        normalizeSignalEndpointURL(from: rawEndpoint, signalPath: "/v1/traces")
    }

    /// Normalizes a base OTLP/HTTP endpoint (e.g. `http://aspire-dashboard:18890`) to `<base>/v1/logs`,
    /// trimming trailing slashes and preserving endpoints that already terminate with `/v1/logs`.
    public static func logsEndpointURL(from rawEndpoint: String) -> String {
        normalizeSignalEndpointURL(from: rawEndpoint, signalPath: "/v1/logs")
    }

    private static func normalizeSignalEndpointURL(from rawEndpoint: String, signalPath: String) -> String {
        var trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }
        if trimmed.lowercased().hasSuffix(signalPath) {
            return trimmed
        }
        return "\(trimmed)\(signalPath)"
    }

    /// Maps `swift-log` `Logger.Level` to `OTel.Configuration.LogLevel`.
    public static func makeLogLevel(_ level: Logger.Level) -> OTel.Configuration.LogLevel {
        switch level {
        case .trace:
            return .trace
        case .debug:
            return .debug
        case .info, .notice:
            return .info
        case .warning:
            return .warning
        case .error, .critical:
            return .error
        }
    }

    /// Maps standard OTel sampler names (`OTEL_TRACES_SAMPLER` / `OTEL_TRACES_SAMPLER_ARG`)
    /// onto `swift-otel`'s `SamplerConfiguration`.
    public static func makeSampler(
        name: String,
        arg: Double
    ) -> OTel.Configuration.TracesConfiguration.SamplerConfiguration {
        let clamped = min(max(arg.isFinite ? arg : 1.0, 0.0), 1.0)
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "always_on":
            return .alwaysOn
        case "always_off":
            return .alwaysOff
        case "traceidratio":
            return .traceIDRatio(ratio: clamped) ?? .traceIDRatio
        case "parentbased_always_off":
            return .parentBasedAlwaysOff
        case "parentbased_traceidratio":
            return .parentBasedTraceIDRatio(ratio: clamped) ?? .parentBasedTraceIDRatio
        case "parentbased_always_on":
            return .parentBasedAlwaysOn
        default:
            return .parentBasedAlwaysOn
        }
    }
}
