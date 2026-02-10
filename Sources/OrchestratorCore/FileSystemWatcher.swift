import Foundation

import Logging

// MARK: - FileSystemEvent

/// Represents a filesystem change detected by the watcher.
///
/// Events are batched and debounced before delivery to avoid
/// flooding handlers during rapid sequences of changes (e.g. `swift build`).
public struct FileSystemEvent: Sendable, Equatable {
    /// The absolute path that changed.
    public let path: String

    /// The kind of change detected.
    public let kind: Kind

    /// Categories of filesystem change.
    public enum Kind: String, Sendable, Equatable {
        /// A file or directory was created.
        case created

        /// A file's contents were modified.
        case modified

        /// A file or directory was removed.
        case removed

        /// A file or directory was renamed.
        case renamed
    }

    /// Creates a filesystem event.
    ///
    /// - Parameters:
    ///   - path: The absolute path that changed.
    ///   - kind: The kind of change.
    public init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }
}

// MARK: - FileSystemWatcher Protocol

/// Abstracts filesystem event monitoring for testability.
///
/// Production implementations use FSEvents on macOS. Tests inject
/// a mock that delivers events on demand.
///
/// ```swift
/// let watcher: FileSystemWatcher = FSEventsWatcher()
/// try watcher.watch(paths: ["/path/to/sites"]) { events in
///     print("Changed: \(events)")
/// }
/// ```
public protocol FileSystemWatcher: Sendable {
    /// Starts watching the given paths for filesystem changes.
    ///
    /// The handler is called on a background queue with batched,
    /// debounced events. Multiple rapid changes to the same path
    /// are coalesced into a single event.
    ///
    /// - Parameters:
    ///   - paths: Absolute paths to directories to watch recursively.
    ///   - handler: Called with batched events after the debounce window.
    /// - Throws: If the watcher cannot be started.
    func watch(
        paths: [String],
        handler: @escaping @Sendable ([FileSystemEvent]) -> Void
    ) throws

    /// Stops watching all paths and releases resources.
    func stop()
}

// MARK: - FSEventsWatcher

/// Production FSEvents-based filesystem watcher for macOS.
///
/// Uses the CoreServices FSEvents API to monitor directory trees
/// for changes. Events are delivered after a configurable latency
/// window to coalesce rapid changes.
public final class FSEventsWatcher: FileSystemWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private let latency: CFTimeInterval
    private let logger: Logger

    /// Creates an FSEvents watcher.
    ///
    /// - Parameters:
    ///   - latency: Debounce window in seconds. Defaults to 1.0.
    ///   - logger: Logger instance.
    public init(
        latency: CFTimeInterval = 1.0,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.fswatcher")
    ) {
        self.latency = latency
        self.logger = logger
    }

    deinit {
        stop()
    }

    public func watch(
        paths: [String],
        handler: @escaping @Sendable ([FileSystemEvent]) -> Void
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        // Stop any existing stream
        stopLocked()

        let cfPaths = paths as CFArray

        // Context to pass the handler into the C callback
        let context = WatcherContext(handler: handler, logger: logger)
        let contextPointer = Unmanaged.passRetained(context).toOpaque()

        var streamContext = FSEventStreamContext(
            version: 0,
            info: contextPointer,
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        guard let newStream = FSEventStreamCreate(
            nil,
            fsEventsCallback,
            &streamContext,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer
            )
        ) else {
            Unmanaged<WatcherContext>.fromOpaque(contextPointer).release()
            throw WatcherError.streamCreationFailed
        }

        let queue = DispatchQueue(
            label: "com.mac9sb.orchestrator.fsevents",
            qos: .utility
        )
        FSEventStreamSetDispatchQueue(newStream, queue)
        FSEventStreamStart(newStream)

        stream = newStream

        logger.info(
            "Started watching",
            metadata: ["paths": "\(paths)"]
        )
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        guard let existingStream = stream else { return }

        FSEventStreamStop(existingStream)
        FSEventStreamInvalidate(existingStream)
        FSEventStreamRelease(existingStream)
        stream = nil

        logger.info("Stopped watching")
    }
}

// MARK: - WatcherContext

/// Bridges the C callback to Swift handler closures.
private final class WatcherContext: @unchecked Sendable {
    let handler: @Sendable ([FileSystemEvent]) -> Void
    let logger: Logger

    init(
        handler: @escaping @Sendable ([FileSystemEvent]) -> Void,
        logger: Logger
    ) {
        self.handler = handler
        self.logger = logger
    }
}

// MARK: - FSEvents Callback

/// C-compatible callback for FSEventStreamCreate.
private func fsEventsCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }

    let context = Unmanaged<WatcherContext>.fromOpaque(info)
        .takeUnretainedValue()

    guard let cfPaths = unsafeBitCast(eventPaths, to: CFArray?.self) else {
        return
    }

    var events: [FileSystemEvent] = []

    for i in 0..<numEvents {
        let flags = eventFlags[i]

        guard let cfPath = CFArrayGetValueAtIndex(cfPaths, i) else {
            continue
        }
        let path = unsafeBitCast(cfPath, to: CFString.self) as String

        let kind: FileSystemEvent.Kind
        if flags & UInt32(kFSEventStreamEventFlagItemRemoved) != 0 {
            kind = .removed
        } else if flags & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 {
            kind = .renamed
        } else if flags & UInt32(kFSEventStreamEventFlagItemCreated) != 0 {
            kind = .created
        } else {
            kind = .modified
        }

        events.append(FileSystemEvent(path: path, kind: kind))
    }

    if !events.isEmpty {
        context.handler(events)
    }
}

// MARK: - WatcherError

/// Errors that can occur during filesystem watching.
public enum WatcherError: Error, CustomStringConvertible {
    /// The FSEvent stream could not be created.
    case streamCreationFailed

    public var description: String {
        switch self {
        case .streamCreationFailed:
            return "Failed to create FSEvent stream"
        }
    }
}
