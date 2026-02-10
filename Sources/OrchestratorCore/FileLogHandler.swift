import Foundation
import Logging

// MARK: - FileLogHandler

/// A log handler that writes to daily-rotated files with structured metadata.
///
/// Each day gets its own log file at `<logDirectory>/orchestrator-YYYY-MM-DD.log`.
/// Log format:
/// ```
/// [2026-02-10T01:30:00Z] [info] com.mac9sb.orchestrator: Starting daemon (sites=3 port=8001)
/// ```
///
/// Metadata is appended as `key=value` pairs in parentheses.
///
/// **Note**: This class is marked `@unchecked Sendable` because it uses a lock to
/// protect mutable state, which is safe but cannot be automatically verified.
public final class FileLogHandler: LogHandler, @unchecked Sendable {
    private let lock = NSLock()
    private let logDirectory: String
    private let label: String
    private var fileHandle: FileHandle?
    private var currentDate: String

    /// Metadata for the logger.
    public var metadata: Logger.Metadata = [:]

    /// The current log level.
    public var logLevel: Logger.Level = .info

    /// Creates a file log handler.
    ///
    /// - Parameters:
    ///   - logDirectory: Directory where log files are written.
    ///   - label: Logger label (used in log messages).
    public init(logDirectory: String, label: String) {
        self.logDirectory = logDirectory
        self.label = label
        self.currentDate = Self.todayString()
        Self.ensureDirectory(logDirectory)
        _ = openLogFile(forDate: currentDate)
    }

    // MARK: - LogHandler Protocol

    public func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        lock.lock()
        defer { lock.unlock() }

        // Check if we need to rotate to a new day's log file
        let today = Self.todayString()
        if today != currentDate {
            closeLogFile()
            currentDate = today
            _ = openLogFile(forDate: currentDate)
        }

        guard let fileHandle else { return }

        // Format the log message
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let formatted = Self.formatMessage(
            timestamp: timestamp,
            level: level,
            label: label,
            message: message,
            metadata: Self.mergeMetadata(base: self.metadata, override: metadata),
            source: source
        )

        if let data = formatted.data(using: .utf8) {
            fileHandle.write(data)
        }
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    // MARK: - Formatting

    /// Formats a log message with structured metadata.
    ///
    /// Format: `[ISO8601] [level] label: message (key=value key=value)`
    ///
    /// - Parameters:
    ///   - timestamp: The event timestamp as ISO8601 string.
    ///   - level: Log severity level.
    ///   - label: Logger label.
    ///   - message: The log message.
    ///   - metadata: Combined metadata dictionary.
    ///   - source: The source module.
    /// - Returns: A formatted log line with trailing newline.
    static func formatMessage(
        timestamp: String,
        level: Logger.Level,
        label: String,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String
    ) -> String {
        var components: [String] = []
        components.append("[\(timestamp)]")
        components.append("[\(level)]")

        // Use source if provided in metadata, otherwise use the parameter
        let sourceValue = metadata?["source"]?.description ?? source
        components.append("[\(sourceValue)]")

        components.append("\(label): \(message)")

        // Add metadata if present
        if let metadata, !metadata.isEmpty {
            let metadataStr = metadata
                .filter { $0.key != "source" } // Already handled above
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            if !metadataStr.isEmpty {
                components.append("(\(metadataStr))")
            }
        }

        return components.joined(separator: " ") + "\n"
    }

    /// Merges base and override metadata dictionaries.
    ///
    /// - Parameters:
    ///   - base: Base metadata.
    ///   - override: Override metadata (takes precedence).
    /// - Returns: Merged metadata, or nil if both empty.
    private static func mergeMetadata(
        base: Logger.Metadata,
        override: Logger.Metadata?
    ) -> Logger.Metadata? {
        guard let override else {
            return base.isEmpty ? nil : base
        }
        if base.isEmpty { return override.isEmpty ? nil : override }
        return base.merging(override) { _, new in new }
    }

    // MARK: - File Management

    private func openLogFile(forDate date: String) -> Bool {
        let filename = "orchestrator-\(date).log"
        let path = "\(logDirectory)/\(filename)"

        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }

        guard let handle = FileHandle(forWritingAtPath: path) else {
            return false
        }

        handle.seekToEndOfFile()
        self.fileHandle = handle
        return true
    }

    private func closeLogFile() {
        fileHandle?.closeFile()
        fileHandle = nil
    }

    /// Gets today's date as a string in YYYY-MM-DD format.
    private static func todayString() -> String {
        let dateFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            return f
        }()
        return dateFormatter.string(from: Date())
    }

    /// Ensures a directory exists, creating it if necessary.
    private static func ensureDirectory(_ path: String) {
        try? FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true
        )
    }
}

// MARK: - LoggingSystem Bootstrap

extension FileLogHandler {
    /// Bootstraps the global logging system with file logging.
    ///
    /// Call this once at application startup to enable file-based logging.
    ///
    /// - Parameters:
    ///   - logDirectory: Directory for log files.
    ///   - logLevel: The minimum log level to capture.
    public static func bootstrap(
        logDirectory: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/Library/Logs/com.mac9sb",
        logLevel: Logger.Level = .info
    ) {
        // Ensure directory exists
        ensureDirectory(logDirectory)

        LoggingSystem.bootstrap { label in
            let handler = FileLogHandler(
                logDirectory: logDirectory,
                label: label
            )
            handler.logLevel = logLevel
            return handler
        }
    }
}
