import Foundation

import Logging

// MARK: - SiteChange

/// Classifies a filesystem event into a meaningful site-level change.
///
/// Raw filesystem events are noisy — builds produce hundreds of changes,
/// renames produce paired events. This type reduces that noise into
/// actionable categories the orchestrator can respond to.
public enum SiteChange: Sendable, Equatable {
    /// A new site directory was added.
    case siteAdded(name: String)

    /// A site directory was removed.
    case siteRemoved(name: String)

    /// A site's build output changed (e.g. new binary or `.output/` update).
    case buildOutputChanged(name: String)

    /// A site's source files changed (e.g. `Package.swift` edited).
    case sourceChanged(name: String)
}

// MARK: - SiteWatcherDelegate

/// Receives classified site change notifications from the watcher.
///
/// Implementations should trigger the appropriate pipeline stages
/// (rediscovery, rebuild, config regeneration, process restart).
public protocol SiteWatcherDelegate: AnyObject, Sendable {
    /// Called when one or more site-level changes are detected.
    ///
    /// Changes are debounced and deduplicated before delivery.
    /// The delegate receives a batch of changes that occurred within
    /// the debounce window.
    ///
    /// - Parameter changes: The classified site changes.
    func siteWatcherDidDetectChanges(_ changes: [SiteChange]) async
}

// MARK: - SiteWatcher

/// Monitors the sites directory for filesystem changes and classifies
/// them into actionable site-level events.
///
/// Uses `FileSystemWatcher` (FSEvents) to monitor the sites directory
/// recursively. Raw events are debounced (1 second), classified by
/// path analysis, and delivered to the delegate as `SiteChange` values.
///
/// The watcher understands the repository layout:
/// - `sites/<name>/` — site root directories
/// - `sites/<name>/.build/` — build artifacts
/// - `sites/<name>/.output/` — static site output
/// - `sites/<name>/Package.swift` — package manifest
///
/// ```swift
/// let watcher = SiteWatcher(
///     sitesRoot: "/Users/mac/Developer/sites",
///     fileSystemWatcher: FSEventsWatcher()
/// )
/// watcher.delegate = self
/// try watcher.start()
/// ```
public final class SiteWatcher: @unchecked Sendable {
    /// The sites directory being watched.
    private let sitesRoot: String

    /// The underlying filesystem watcher.
    private let fileSystemWatcher: FileSystemWatcher

    /// Debounce interval in seconds.
    private let debounceInterval: TimeInterval

    /// Delegate receiving classified changes.
    public weak var delegate: SiteWatcherDelegate?

    /// Logger for watcher events.
    private let logger: Logger

    /// Debounce state — accumulated events awaiting delivery.
    private let lock = NSLock()
    private var pendingEvents: [FileSystemEvent] = []
    private var debounceWorkItem: DispatchWorkItem?
    private let debounceQueue = DispatchQueue(
        label: "com.mac9sb.orchestrator.sitewatcher.debounce",
        qos: .utility
    )

    /// Creates a site watcher.
    ///
    /// - Parameters:
    ///   - sitesRoot: Absolute path to the sites directory.
    ///   - fileSystemWatcher: The underlying filesystem watcher.
    ///     Defaults to `FSEventsWatcher` with 0.5s latency.
    ///   - debounceInterval: Seconds to wait before delivering batched
    ///     changes. Defaults to 1.0.
    ///   - logger: Logger instance.
    public init(
        sitesRoot: String,
        fileSystemWatcher: FileSystemWatcher = FSEventsWatcher(latency: 0.5),
        debounceInterval: TimeInterval = 1.0,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.sitewatcher")
    ) {
        self.sitesRoot = sitesRoot
        self.fileSystemWatcher = fileSystemWatcher
        self.debounceInterval = debounceInterval
        self.logger = logger
    }

    deinit {
        stop()
    }

    // MARK: - Public API

    /// Starts watching the sites directory for changes.
    ///
    /// Events are debounced and classified before being delivered
    /// to the delegate.
    ///
    /// - Throws: If the underlying watcher cannot be started.
    public func start() throws {
        logger.info(
            "Starting site watcher",
            metadata: ["sitesRoot": "\(sitesRoot)"]
        )

        try fileSystemWatcher.watch(paths: [sitesRoot]) { [weak self] events in
            self?.handleRawEvents(events)
        }
    }

    /// Stops watching and releases resources.
    public func stop() {
        lock.lock()
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pendingEvents.removeAll()
        lock.unlock()

        fileSystemWatcher.stop()
        logger.info("Stopped site watcher")
    }

    // MARK: - Event Processing

    /// Accumulates raw events and schedules debounced delivery.
    private func handleRawEvents(_ events: [FileSystemEvent]) {
        lock.lock()

        pendingEvents.append(contentsOf: events)

        // Cancel any pending debounce
        debounceWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.flushPendingEvents()
        }
        debounceWorkItem = workItem

        lock.unlock()

        debounceQueue.asyncAfter(
            deadline: .now() + debounceInterval,
            execute: workItem
        )
    }

    /// Processes accumulated events, classifies them, and delivers to delegate.
    private func flushPendingEvents() {
        lock.lock()
        let events = pendingEvents
        pendingEvents.removeAll()
        debounceWorkItem = nil
        lock.unlock()

        guard !events.isEmpty else { return }

        let changes = classifyEvents(events)

        guard !changes.isEmpty else {
            logger.debug(
                "Filtered all events as noise",
                metadata: ["rawCount": "\(events.count)"]
            )
            return
        }

        logger.info(
            "Detected site changes",
            metadata: ["changes": "\(changes.count)", "rawEvents": "\(events.count)"]
        )

        guard let delegate = delegate else {
            logger.warning("No delegate set — changes will be dropped")
            return
        }

        Task {
            await delegate.siteWatcherDidDetectChanges(changes)
        }
    }

    // MARK: - Event Classification

    /// Classifies raw filesystem events into site-level changes.
    ///
    /// Deduplicates events per site, producing at most one change
    /// per site per batch. Priority: added > removed > buildOutput > source.
    ///
    /// - Parameter events: Raw filesystem events from FSEvents.
    /// - Returns: Deduplicated, classified site changes.
    func classifyEvents(_ events: [FileSystemEvent]) -> [SiteChange] {
        let prefix = sitesRoot.hasSuffix("/") ? sitesRoot : sitesRoot + "/"

        // Track changes per site, keeping the highest-priority change
        var changesBySite: [String: SiteChange] = [:]

        for event in events {
            guard event.path.hasPrefix(prefix) else { continue }

            let relativePath = String(event.path.dropFirst(prefix.count))

            // Extract the site name (first path component)
            let components = relativePath.split(separator: "/", maxSplits: 1)
            guard let firstComponent = components.first else { continue }
            let siteName = String(firstComponent)

            // Skip hidden files at the sites root level (e.g. .DS_Store)
            guard !siteName.hasPrefix(".") else { continue }

            // Validate site name
            guard SiteDiscovery.isValidSiteName(siteName) else { continue }

            let change: SiteChange

            if components.count == 1 {
                // Change to the site directory itself
                switch event.kind {
                case .created:
                    change = .siteAdded(name: siteName)
                case .removed:
                    change = .siteRemoved(name: siteName)
                case .renamed:
                    // Renames at the root level are treated as add/remove;
                    // FSEvents delivers them as paired events
                    change = .siteAdded(name: siteName)
                case .modified:
                    continue
                }
            } else {
                // Change within a site directory
                let subpath = String(components[1])
                change = classifySubpathChange(
                    siteName: siteName,
                    subpath: subpath,
                    kind: event.kind
                )
            }

            // Keep highest-priority change per site
            if let existing = changesBySite[siteName] {
                changesBySite[siteName] = higherPriority(existing, change)
            } else {
                changesBySite[siteName] = change
            }
        }

        return changesBySite.values.sorted { lhs, rhs in
            siteName(of: lhs) < siteName(of: rhs)
        }
    }

    /// Classifies a change within a site's subdirectory.
    private func classifySubpathChange(
        siteName: String,
        subpath: String,
        kind: FileSystemEvent.Kind
    ) -> SiteChange {
        // Build output changes
        if subpath.hasPrefix(".build/release/")
            || subpath.hasPrefix(".build/arm64-apple-macosx/release/")
            || subpath.hasPrefix(".build/x86_64-apple-macosx/release/")
        {
            return .buildOutputChanged(name: siteName)
        }

        // Static output changes
        if subpath.hasPrefix(".output/") || subpath == ".output" {
            return .buildOutputChanged(name: siteName)
        }

        // Intermediate build artifacts — filter as noise
        if subpath.hasPrefix(".build/") {
            return .sourceChanged(name: siteName)
        }

        // Package manifest changes are high-signal
        if subpath == "Package.swift" || subpath == "Package.resolved" {
            return .sourceChanged(name: siteName)
        }

        // Source file changes
        return .sourceChanged(name: siteName)
    }

    /// Returns the higher-priority change between two candidates.
    ///
    /// Priority order: siteAdded > siteRemoved > buildOutputChanged > sourceChanged
    private func higherPriority(_ a: SiteChange, _ b: SiteChange) -> SiteChange {
        func priority(_ change: SiteChange) -> Int {
            switch change {
            case .siteAdded: return 4
            case .siteRemoved: return 3
            case .buildOutputChanged: return 2
            case .sourceChanged: return 1
            }
        }
        return priority(a) >= priority(b) ? a : b
    }

    /// Extracts the site name from a change.
    private func siteName(of change: SiteChange) -> String {
        switch change {
        case .siteAdded(let name),
            .siteRemoved(let name),
            .buildOutputChanged(let name),
            .sourceChanged(let name):
            return name
        }
    }
}
