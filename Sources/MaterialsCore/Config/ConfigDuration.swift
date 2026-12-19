import Foundation

/// Parses Go-style duration strings composed of `ms`, `s`, `m`, and `h` units
/// (e.g., `"250ms"`, `"5s"`, `"5m"`, `"1m30s"`, `"0s"`). Rejects empty,
/// negative, unknown-unit, or overflowing values.
public enum ConfigDuration {
    public static func parseSeconds(_ raw: String) throws -> TimeInterval {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConfigError.invalidValue("duration must not be empty")
        }
        guard !trimmed.hasPrefix("-") else {
            throw ConfigError.invalidValue("duration must not be negative: \(raw)")
        }

        let bytes = Array(trimmed.utf8)
        var idx = 0
        var totalMilliseconds: UInt64 = 0

        while idx < bytes.count {
            let numStart = idx
            while idx < bytes.count, bytes[idx] >= 48, bytes[idx] <= 57 {
                idx += 1
            }
            guard idx > numStart else {
                throw ConfigError.invalidValue("invalid duration \(raw): expected digits")
            }
            let numStr = String(decoding: bytes[numStart..<idx], as: UTF8.self)
            guard let value = UInt64(numStr) else {
                throw ConfigError.invalidValue("invalid duration \(raw): number out of range")
            }

            let unitStart = idx
            while idx < bytes.count,
                  (bytes[idx] >= 65 && bytes[idx] <= 90) || (bytes[idx] >= 97 && bytes[idx] <= 122)
            {
                idx += 1
            }
            let unit = String(decoding: bytes[unitStart..<idx], as: UTF8.self)
            let multiplier: UInt64
            switch unit {
            case "ms":
                multiplier = 1
            case "s":
                multiplier = 1_000
            case "m":
                multiplier = 60_000
            case "h":
                multiplier = 3_600_000
            default:
                throw ConfigError.invalidValue(
                    "invalid duration \(raw): unsupported unit '\(unit)' (use ms, s, m, or h)"
                )
            }

            let (partMS, mulOverflow) = value.multipliedReportingOverflow(by: multiplier)
            if mulOverflow {
                throw ConfigError.invalidValue("invalid duration \(raw): overflow")
            }
            let (nextTotal, addOverflow) = totalMilliseconds.addingReportingOverflow(partMS)
            if addOverflow {
                throw ConfigError.invalidValue("invalid duration \(raw): overflow")
            }
            totalMilliseconds = nextTotal
        }

        return TimeInterval(totalMilliseconds) / 1_000.0
    }

    public static func toSwiftDuration(_ seconds: TimeInterval) -> Duration {
        let ms = Int64((seconds * 1_000.0).rounded())
        return .milliseconds(ms)
    }
}
