import Foundation

import Logging

// MARK: - ConfigChange

/// The kind of configuration file that changed.
public enum ConfigChange: String, Sendable, Equatable {
    /// The cloudflared config template changed.
    case cloudflaredConfig

    /// The `.env.local` environment file changed.
    case envFile
}

// MARK: - ConfigWatcherDelegate

/// Receives configuration change notifications.
///
/// Implementations should regenerate infrastructure configs and
/// restart affected services when notified.
public protocol ConfigWatcherDelegate: AnyObject, Sendable {
    /// Called when monitored configuration files change.
    ///
    /// Changes are debounced to avoid rapid-fire notifications
    /// during file saves.
    ///
    /// - Parameter changes: The types of config files that changed.
    func configWatcherDidDetectChanges(_ changes: [ConfigChange]) async
}

// MARK: - ConfigWatcher

/// Monitors infrastructure configuration files for changes.
///
/// Watches the cloudflared config template and `.env.local` for
/// modifications. Changes are debounced before being reported to
/// the delegate.
///
/// ```swift
/// let watcher = ConfigWatcher(
///     cloudflaredConfigPath: "~/Developer/tooling/orchestrator/Sources/OrchestratorCLI/Resources/cloudflared/config.yml",
///     envFilePath: "~/Developer/.env.local"
/// )
/// watcher.delegate = self
/// try watcher.start()
/// ```
public final class ConfigWatcher: @unchecked Sendable {
    /// Path to the cloudflared config template.
    private let cloudflaredConfigPath: String

    /// Path to the `.env.local` file.
    private let envFilePath: String

    /// The underlying filesystem watcher.
    private let fileSystemWatcher: FileSystemWatcher

    /// Debounce interval in seconds.
    private let debounceInterval: TimeInterval

    /// Delegate receiving change notifications.
    public weak var delegate: ConfigWatcherDelegate?

    /// Logger for watcher events.
    private let logger: Logger

    /// Debounce state.
    private let lock = NSLock()
    private var pendingChanges: Set<ConfigChange> = []
    private var debounceWorkItem: DispatchWorkItem?
    private var debounceGeneration: UInt64 = 0
    private let debounceQueue = DispatchQueue(
        label: "com.mac9sb.orchestrator.configwatcher.debounce",
        qos: .utility
    )

    /// Creates a config watcher.
    ///
    /// - Parameters:
    ///   - cloudflaredConfigPath: Path to the cloudflared config template.
    ///   - envFilePath: Path to the `.env.local` file.
    ///   - fileSystemWatcher: The underlying filesystem watcher.
    ///     Defaults to `FSEventsWatcher` with 0.5s latency.
    ///   - debounceInterval: Seconds to wait before delivering changes.
    ///     Defaults to 1.0.
    ///   - logger: Logger instance.
    public init(
        cloudflaredConfigPath: String,
        envFilePath: String,
        fileSystemWatcher: FileSystemWatcher = FSEventsWatcher(latency: 0.5),
        debounceInterval: TimeInterval = 1.0,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.configwatcher")
    ) {
        self.cloudflaredConfigPath = cloudflaredConfigPath
        self.envFilePath = envFilePath
        self.fileSystemWatcher = fileSystemWatcher
        self.debounceInterval = debounceInterval
        self.logger = logger
    }

    deinit {
        stop()
    }

    // MARK: - Public API

    /// Starts watching configuration files for changes.
    ///
    /// Monitors the parent directories of the config files since
    /// FSEvents operates on directories, not individual files.
    ///
    /// - Throws: If the underlying watcher cannot be started.
    public func start() throws {
        // Watch parent directories since FSEvents watches directories
        let cloudflaredDir = (cloudflaredConfigPath as NSString).deletingLastPathComponent
        let envDir = (envFilePath as NSString).deletingLastPathComponent

        // Deduplicate if both are in the same directory
        let dirs = Array(Set([cloudflaredDir, envDir]))

        logger.info(
            "Starting config watcher",
            metadata: [
                "cloudflaredConfig": "\(cloudflaredConfigPath)",
                "envFile": "\(envFilePath)",
                "watchDirs": "\(dirs)",
            ]
        )

        try fileSystemWatcher.watch(paths: dirs) { [weak self] events in
            self?.handleRawEvents(events)
        }
    }

    /// Stops watching and releases resources.
    public func stop() {
        lock.lock()
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pendingChanges.removeAll()
        debounceGeneration = 0
        lock.unlock()

        fileSystemWatcher.stop()
        logger.info("Stopped config watcher")
    }

    // MARK: - Event Processing

    /// Filters raw events to only those matching monitored files.
    private func handleRawEvents(_ events: [FileSystemEvent]) {
        var matched: Set<ConfigChange> = []

        for event in events {
            if event.path == cloudflaredConfigPath {
                matched.insert(.cloudflaredConfig)
            } else if event.path == envFilePath {
                matched.insert(.envFile)
            }
        }

        guard !matched.isEmpty else { return }

        lock.lock()

        pendingChanges.formUnion(matched)

        debounceGeneration += 1
        let generation = debounceGeneration
        debounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.flushPendingChanges(expectedGeneration: generation)
        }
        debounceWorkItem = workItem

        lock.unlock()

        debounceQueue.asyncAfter(
            deadline: .now() + debounceInterval,
            execute: workItem
        )
    }

    /// Delivers accumulated changes to the delegate.
    private func flushPendingChanges(expectedGeneration: UInt64) {
        lock.lock()
        guard expectedGeneration == debounceGeneration else {
            lock.unlock()
            return
        }
        let changes = Array(pendingChanges).sorted { $0.rawValue < $1.rawValue }
        pendingChanges.removeAll()
        debounceWorkItem = nil
        lock.unlock()

        guard !changes.isEmpty else { return }

        logger.info(
            "Detected config changes",
            metadata: ["changes": "\(changes.map(\.rawValue))"]
        )

        guard let delegate = delegate else {
            logger.warning("No delegate set — config changes will be dropped")
            return
        }

        Task {
            await delegate.configWatcherDidDetectChanges(changes)
        }
    }
}
