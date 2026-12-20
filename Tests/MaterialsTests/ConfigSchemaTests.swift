import Foundation
import Logging
import Testing
@testable import MaterialsCore

@Suite("Config Schema, Duration & Redaction")
struct ConfigSchemaTests {
    @Test func durationParserSupportsGoUnitsAndRejectsInvalid() throws {
        #expect(try ConfigDuration.parseSeconds("0s") == 0)
        #expect(try ConfigDuration.parseSeconds("250ms") == 0.25)
        #expect(try ConfigDuration.parseSeconds("5s") == 5)
        #expect(try ConfigDuration.parseSeconds("5m") == 300)
        #expect(try ConfigDuration.parseSeconds("2h") == 7200)
        #expect(try ConfigDuration.parseSeconds("1m30s500ms") == 90.5)
        #expect(ConfigDuration.toSwiftDuration(0.25) == .milliseconds(250))

        for bad in ["", "   ", "-5s", "abc", "5d", "10", "999999999999999999999999h"] {
            #expect(throws: ConfigError.self) {
                _ = try ConfigDuration.parseSeconds(bad)
            }
        }
    }

    @Test func loggingConfigLevelAndDir() throws {
        let empty = LoggingConfig(dir: "   ", level: "INFO")
        #expect(empty.logDir == nil)

        let pairs: [(String, Logger.Level)] = [
            ("debug", .debug),
            ("INFO", .info),
            ("warn", .warning),
            ("warning", .warning),
            ("error", .error),
        ]
        for (raw, want) in pairs {
            let cfg = LoggingConfig(dir: "/var/log/forge", level: raw)
            #expect(cfg.logDir == "/var/log/forge")
            #expect(try cfg.logLevel() == want)
        }

        #expect(throws: ConfigError.self) {
            _ = try LoggingConfig(dir: "", level: "trace").logLevel()
        }
    }

    @Test func configDescriptionRedactsDatabaseCredentials() throws {
        let files = ["/etc/forge/default.yaml": try ConfigTestFixtures.repoDefaultYAML()]
        var cfg = try Config.load(
            options: ConfigTestFixtures.makeOptions(
                env: ["DATABASE_PASSWORD": "super-secret-materials-pass"],
                files: files
            )
        )

        let combined = "\(cfg.description)\n\(cfg.debugDescription)\n\(cfg.database.description)\n\(cfg.database.debugDescription)"
        #expect(!combined.contains("super-secret-materials-pass"))
        #expect(cfg.description.contains("[REDACTED]"))
        #expect(cfg.description.contains("otel=rivendell-forge-materials(endpoint=disabled,sampler=parentbased_always_on"))
        #expect(cfg.database.description.contains("[REDACTED]"))

        cfg.observability.otlpEndpoint = "http://jaeger:4318"
        #expect(cfg.description.contains("endpoint=http://jaeger:4318"))

        cfg.database.url = ""
        #expect(!cfg.database.description.contains("[REDACTED]"))

        // ConfigError description non-empty across all cases
        let errs: [ConfigError] = [
            .notFound("a"),
            .readFailed("b"),
            .parseFailed("c"),
            .unknownKey("d"),
            .invalidValue("e"),
            .missingSecret("f"),
        ]
        for err in errs {
            #expect(!err.description.isEmpty)
        }
    }
}
