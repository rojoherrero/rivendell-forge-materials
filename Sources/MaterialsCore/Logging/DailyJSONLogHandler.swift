import Foundation
import Logging

/// Concurrency-safe UTC daily-rolling file sink (`<dir>/<prefix>-YYYY-MM-DD.log`).
public final class DailyFileSink: @unchecked Sendable {
    private let dirURL: URL
    private let prefix: String
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    private var currentDate: String = ""
    private var handle: FileHandle?

    public init(
        dir: String,
        prefix: String = "materials",
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.dirURL = URL(fileURLWithPath: dir, isDirectory: true)
        self.prefix = prefix
        self.now = now
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try lock.withLock {
            try rotateLocked(date: utcDateString(now()))
        }
    }

    deinit {
        close()
    }

    public func write(_ data: Data) {
        lock.withLock {
            let today = utcDateString(now())
            if handle == nil || currentDate != today {
                try? rotateLocked(date: today)
            }
            if let handle {
                try? handle.write(contentsOf: data)
            }
        }
    }

    public func close() {
        lock.withLock {
            if let handle {
                try? handle.close()
                self.handle = nil
                self.currentDate = ""
            }
        }
    }

    private func rotateLocked(date: String) throws {
        let fileURL = dirURL.appendingPathComponent("\(prefix)-\(date).log")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            _ = FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        let newHandle = try FileHandle(forWritingTo: fileURL)
        try newHandle.seekToEnd()
        if let old = handle {
            try? old.close()
        }
        self.handle = newHandle
        self.currentDate = date
    }

    private func utcDateString(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }
}

/// Structured JSON `LogHandler` writing to `stdout` and optionally teeing to `DailyFileSink`.
public struct JSONDailyLogHandler: LogHandler, Sendable {
    public var logLevel: Logger.Level = .info
    public var metadata: Logger.Metadata = [:]

    private let label: String
    private let fileSink: DailyFileSink?
    private static let stdoutLock = NSLock()

    public init(label: String, fileSink: DailyFileSink?, level: Logger.Level = .info) {
        self.label = label
        self.fileSink = fileSink
        self.logLevel = level
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public func log(event: LogEvent) {
        var record: [String: Any] = [
            "time": ISO8601DateFormatter.utcFractional.string(from: Date()),
            "level": event.level.rawValue.uppercased(),
            "logger": label,
            "source": event.source,
            "msg": event.message.description,
        ]

        let merged = self.metadata.merging(event.metadata ?? [:]) { _, new in new }
        for (k, v) in merged {
            record[k] = v.description
        }

        guard var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else {
            return
        }
        data.append(0x0A) // newline

        Self.stdoutLock.withLock {
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
        fileSink?.write(data)
    }
}

public enum ForgeLogging {
    public static func bootstrap(logDir: String?, level: Logger.Level = .info) throws -> DailyFileSink? {
        let sink: DailyFileSink? = try logDir.map { try DailyFileSink(dir: $0, prefix: "materials") }
        LoggingSystem.bootstrap { label in
            JSONDailyLogHandler(label: label, fileSink: sink, level: level)
        }
        return sink
    }
}

extension ISO8601DateFormatter {
    nonisolated(unsafe) static let utcFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
