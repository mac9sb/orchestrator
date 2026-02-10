import Foundation

import Logging

// MARK: - DaemonError

/// Errors that can occur during daemon operation.
public enum DaemonError: Error, CustomStringConvertible {
    /// The daemon is already running.
    case alreadyRunning

    /// Pre-flight safety checks failed.
    case preFlightFailed(criticalErrors: [String])

    /// Initial reconciliation failed.
    case reconciliationFailed(underlying: Error)

    public var description: String {
        switch self {
        case .alreadyRunning:
            return "Daemon is already running"
        case .preFlightFailed(let errors):
            return "Pre-flight checks failed:\n  - " + errors.joined(separator: "\n  - ")
        case .reconciliationFailed(let error):
            return "Initial reconciliation failed: \(error)"
        }
    }
}

// MARK: - DaemonState

/// The current lifecycle state of the orchestrator daemon.
public enum DaemonState: String, Sendable, Equatable {
    /// The daemon has been created but not started.
    case idle

    /// The daemon is performing initial reconciliation.
    case reconciling

    /// The daemon is running and watching for changes.
    case running

    /// The daemon is shutting down.
    case stopping

    /// The daemon has stopped.
    case stopped
}

// MARK: - DaemonConfiguration

/// Configuration for the orchestrator daemon's behavior.
public struct DaemonConfiguration: Sendable {
    /// Interval between periodic reconciliation checks, in seconds.
    public let reconcileInterval: TimeInterval

    /// Debounce interval for site watcher events, in seconds.
    public let siteWatcherDebounce: TimeInterval

    /// Debounce interval for config watcher events, in seconds.
    public let configWatcherDebounce: TimeInterval

    /// Path to the cloudflared config template.
    public let cloudflaredConfigPath: String

    /// Path to the `.env.local` file.
    public let envFilePath: String

    /// Creates a daemon configuration.
    ///
    /// - Parameters:
    ///   - reconcileInterval: Seconds between periodic checks. Defaults to 30.
    ///   - siteWatcherDebounce: Debounce for site events. Defaults to 1.0.
    ///   - configWatcherDebounce: Debounce for config events. Defaults to 1.0.
    ///   - cloudflaredConfigPath: Path to cloudflared config template.
    ///   - envFilePath: Path to `.env.local`.
    public init(
        reconcileInterval: TimeInterval = 30,
        siteWatcherDebounce: TimeInterval = 1.0,
        configWatcherDebounce: TimeInterval = 1.0,
        cloudflaredConfigPath: String? = nil,
        envFilePath: String? = nil
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.reconcileInterval = reconcileInterval
        self.siteWatcherDebounce = siteWatcherDebounce
        self.configWatcherDebounce = configWatcherDebounce
        self.cloudflaredConfigPath = cloudflaredConfigPath
            ?? "\(home)/Developer/tooling/orchestrator/Sources/OrchestratorCLI/Resources/cloudflared/config.yml"
        self.envFilePath = envFilePath
            ?? "\(home)/Developer/.env.local"
    }
}

// MARK: - PipelineExecutor Protocol

/// Abstracts the orchestration pipeline for testability.
///
/// Each method corresponds to a stage in the site lifecycle pipeline.
/// The daemon calls these in sequence when changes are detected.
public protocol PipelineExecutor: AnyObject, Sendable {
    /// Discovers all sites from the sites directory.
    ///
    /// - Returns: The discovered sites.
    /// - Throws: If discovery fails.
    func discoverSites() throws -> [Site]

    /// Builds the specified sites.
    ///
    /// - Parameter sites: The sites to build.
    /// - Returns: Build results for each site.
    func buildSites(_ sites: [Site]) async throws -> [BuildResult]

    /// Generates Apache configuration for the given sites.
    ///
    /// - Parameter sites: The sites to generate config for.
    func generateApacheConfig(_ sites: [Site]) async throws

    /// Generates cloudflared configuration for the given sites.
    ///
    /// - Parameter sites: The sites to generate config for.
    func generateCloudflaredConfig(_ sites: [Site]) throws

    /// Starts all server-type site processes.
    ///
    /// - Parameter sites: The sites to start.
    /// - Returns: Names of successfully started sites.
    @discardableResult
    func startAllProcesses(_ sites: [Site]) async -> [String]

    /// Stops all managed processes.
    func stopAllProcesses() async

    /// Restarts a specific site's process.
    ///
    /// - Parameter site: The site to restart.
    func restartProcess(_ site: Site) async throws

    /// Checks all managed processes and restarts any that crashed.
    ///
    /// - Returns: Names of sites that were restarted.
    @discardableResult
    func reconcileProcesses() async -> [String]

    /// Reloads Apache after configuration changes.
    func reloadApache() async throws
}

// MARK: - OrchestratorDaemon

/// The main orchestrator daemon that coordinates watchers, pipeline
/// execution, and periodic reconciliation.
///
/// The daemon lifecycle:
/// 1. **Initial reconciliation**: Discover → build → generate configs → start processes
/// 2. **Watch loop**: Monitor filesystem for site and config changes
/// 3. **Periodic checks**: Reconcile crashed processes at regular intervals
/// 4. **Signal handling**: Graceful shutdown on SIGINT/SIGTERM
///
/// The daemon delegates all real work to a `PipelineExecutor`, making
/// it fully testable with mocks.
///
/// ```swift
/// let daemon = OrchestratorDaemon(
///     configuration: config,
///     daemonConfig: DaemonConfiguration()
/// )
/// try await daemon.run()
/// ```
public final class OrchestratorDaemon: @unchecked Sendable {
    /// The orchestrator configuration.
    private let configuration: Configuration

    /// The daemon-specific configuration.
    private let daemonConfig: DaemonConfiguration

    /// The pipeline executor for orchestration stages.
    private let pipeline: PipelineExecutor

    /// The safety validator.
    private let validator: SafetyValidating

    /// The site watcher.
    private let siteWatcher: SiteWatcher

    /// The config watcher.
    private let configWatcher: ConfigWatcher

    /// Logger for daemon events.
    private let logger: Logger

    /// Current daemon state.
    private let lock = NSLock()
    private var _state: DaemonState = .idle

    /// Continuation for the signal-based shutdown.
    private var shutdownContinuation: CheckedContinuation<Void, Never>?

    /// The periodic reconciliation task.
    private var reconcileTask: Task<Void, Never>?

    /// Strong references to delegate handlers (weak var delegates need them retained).
    private var siteWatcherHandler: SiteWatcherHandler?
    private var configWatcherHandler: ConfigWatcherHandler?

    /// Current state (thread-safe).
    public var state: DaemonState {
        lock.withLock { _state }
    }

    /// Creates an orchestrator daemon.
    ///
    /// - Parameters:
    ///   - configuration: The orchestrator configuration.
    ///   - daemonConfig: Daemon behavior configuration.
    ///   - pipeline: Pipeline executor for orchestration stages.
    ///   - siteWatcher: Site filesystem watcher.
    ///   - configWatcher: Config filesystem watcher.
    ///   - logger: Logger instance.
    public init(
        configuration: Configuration,
        daemonConfig: DaemonConfiguration = DaemonConfiguration(),
        pipeline: PipelineExecutor,
        siteWatcher: SiteWatcher? = nil,
        configWatcher: ConfigWatcher? = nil,
        validator: SafetyValidating,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.daemon")
    ) {
        self.configuration = configuration
        self.daemonConfig = daemonConfig
        self.pipeline = pipeline
        self.validator = validator
        self.logger = logger

        self.siteWatcher = siteWatcher ?? SiteWatcher(
            sitesRoot: configuration.sitesRoot,
            debounceInterval: daemonConfig.siteWatcherDebounce
        )

        self.configWatcher = configWatcher ?? ConfigWatcher(
            cloudflaredConfigPath: daemonConfig.cloudflaredConfigPath,
            envFilePath: daemonConfig.envFilePath,
            debounceInterval: daemonConfig.configWatcherDebounce
        )
    }

    /// Creates an orchestrator daemon.
    ///
    /// - Parameters:
    ///   - configuration: The orchestrator configuration.
    ///   - daemonConfig: Daemon behavior configuration.
    ///   - pipeline: Pipeline executor for orchestration stages.
    ///   - siteWatcher: Site filesystem watcher.
    ///   - configWatcher: Config filesystem watcher.
    ///   - logger: Logger instance.
    public convenience init(
        configuration: Configuration,
        daemonConfig: DaemonConfiguration = DaemonConfiguration(),
        pipeline: PipelineExecutor,
        siteWatcher: SiteWatcher? = nil,
        configWatcher: ConfigWatcher? = nil,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.daemon")
    ) {
        self.init(
            configuration: configuration,
            daemonConfig: daemonConfig,
            pipeline: pipeline,
            siteWatcher: siteWatcher,
            configWatcher: configWatcher,
            validator: SafetyValidator(configuration: configuration),
            logger: logger
        )
    }

    // MARK: - Public API

    /// Runs the daemon until shutdown is requested.
    ///
    /// Performs initial reconciliation, starts watchers, begins
    /// periodic reconciliation, and waits for a shutdown signal
    /// (SIGINT or SIGTERM).
    ///
    /// - Throws: `DaemonError` if the daemon is already running or
    ///   initial reconciliation fails.
    public func run() async throws {
        guard setState(.reconciling, from: .idle) else {
            throw DaemonError.alreadyRunning
        }

        logger.info("Orchestrator daemon starting")

        // Phase 0: Pre-flight safety checks
        let validationErrors = validator.preFlightChecks()

        // Group errors by severity
        let blockingErrors = validationErrors.filter { $0.isBlocking }
        let warningErrors = validationErrors.filter { !$0.isBlocking }

        // Report blocking errors and fail
        if !blockingErrors.isEmpty {
            for error in blockingErrors {
                logger.error(
                    "Pre-flight check failed",
                    metadata: ["error": "\(error.description)"]
                )
            }
            throw DaemonError.preFlightFailed(
                criticalErrors: blockingErrors.map(\.description)
            )
        }

        // Report warnings but continue
        if !warningErrors.isEmpty {
            for error in warningErrors {
                logger.warning(
                    "Pre-flight check warning",
                    metadata: ["warning": "\(error.description)"]
                )
            }
        }

        if !validationErrors.isEmpty {
            logger.info(
                "Pre-flight checks complete with warnings",
                metadata: ["warnings": "\(warningErrors.count)"]
            )
        } else {
            logger.info("All pre-flight checks passed")
        }

        // Phase 1: Initial reconciliation
        do {
            try await performFullReconciliation()
        } catch {
            setState(.stopped)
            throw DaemonError.reconciliationFailed(underlying: error)
        }

        // Phase 2: Start watchers
        do {
            try startWatchers()
        } catch {
            logger.error(
                "Failed to start watchers — continuing without file monitoring",
                metadata: ["error": "\(error)"]
            )
        }

        // Phase 3: Begin periodic reconciliation
        startPeriodicReconciliation()

        setState(.running)
        logger.info("Orchestrator daemon running")

        // Phase 4: Wait for shutdown signal
        await waitForShutdown()

        // Phase 5: Shutdown
        await performShutdown()
    }

    /// Requests a graceful shutdown of the daemon.
    ///
    /// Can be called from any thread or isolation context.
    public func requestShutdown() {
        lock.lock()
        let continuation = shutdownContinuation
        shutdownContinuation = nil
        lock.unlock()

        continuation?.resume()
    }

    // MARK: - Initial Reconciliation

    /// Performs the full pipeline: discover → build → generate → start.
    private func performFullReconciliation() async throws {
        logger.info("Performing initial reconciliation")

        // Discover
        let sites = try pipeline.discoverSites()
        logger.info(
            "Discovered sites",
            metadata: ["count": "\(sites.count)"]
        )

        // Build server sites
        let serverSites = sites.filter { $0.type == .server }
        if !serverSites.isEmpty {
            let results = try await pipeline.buildSites(sites)
            let failed = results.filter { $0.status == .failure }
            if !failed.isEmpty {
                logger.warning(
                    "Some builds failed",
                    metadata: ["failed": "\(failed.map(\.site.name))"]
                )
            }
        }

        // Generate configs
        try await pipeline.generateApacheConfig(sites)
        try pipeline.generateCloudflaredConfig(sites)

        // Reload Apache
        try await pipeline.reloadApache()

        // Start processes
        let started = await pipeline.startAllProcesses(sites)
        logger.info(
            "Initial reconciliation complete",
            metadata: [
                "sites": "\(sites.count)",
                "started": "\(started.count)",
            ]
        )
    }

    // MARK: - Watchers

    /// Starts the site and config watchers.
    private func startWatchers() throws {
        let siteHandler = SiteWatcherHandler(daemon: self)
        siteWatcherHandler = siteHandler
        siteWatcher.delegate = siteHandler
        try siteWatcher.start()

        let configHandler = ConfigWatcherHandler(daemon: self)
        configWatcherHandler = configHandler
        configWatcher.delegate = configHandler
        try configWatcher.start()

        logger.info("Watchers started")
    }

    // MARK: - Periodic Reconciliation

    /// Starts the periodic reconciliation loop.
    private func startPeriodicReconciliation() {
        let interval = daemonConfig.reconcileInterval

        reconcileTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))

                guard let self, !Task.isCancelled else { break }

                guard self.state == .running else { continue }

                let restarted = await self.pipeline.reconcileProcesses()
                if !restarted.isEmpty {
                    self.logger.info(
                        "Periodic reconciliation restarted processes",
                        metadata: ["restarted": "\(restarted)"]
                    )
                }
            }
        }
    }

    // MARK: - Signal Handling

    /// Installs signal handlers and waits for a shutdown signal.
    private func waitForShutdown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            shutdownContinuation = continuation
            lock.unlock()

            // Install signal handlers
            let signalCallback: @convention(c) (Int32) -> Void = { _ in
                // Signal handlers can't capture self, so we use
                // a notification mechanism
                NotificationCenter.default.post(
                    name: .orchestratorShutdown,
                    object: nil
                )
            }

            signal(SIGINT, signalCallback)
            signal(SIGTERM, signalCallback)

            // Observe the notification to bridge into Swift
            NotificationCenter.default.addObserver(
                forName: .orchestratorShutdown,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.requestShutdown()
            }
        }
    }

    // MARK: - Shutdown

    /// Performs graceful shutdown: stop watchers, stop processes, clean up.
    private func performShutdown() async {
        setState(.stopping)
        logger.info("Shutting down")

        // Cancel periodic reconciliation
        reconcileTask?.cancel()
        reconcileTask = nil

        // Stop watchers
        siteWatcher.stop()
        configWatcher.stop()
        siteWatcherHandler = nil
        configWatcherHandler = nil

        // Stop all processes
        await pipeline.stopAllProcesses()

        setState(.stopped)
        logger.info("Orchestrator daemon stopped")
    }

    // MARK: - Change Handlers

    /// Handles classified site changes from the site watcher.
    ///
    /// Implements the Phase 3 event-driven pipeline:
    /// - **Structural changes** (add/remove): full config regeneration + Apache reload
    /// - **Source changes**: rebuild the affected site, then restart on success
    /// - **Build output changes**: restart the affected process immediately
    func handleSiteChanges(_ changes: [SiteChange]) async {
        guard state == .running else { return }

        logger.info(
            "Processing site changes",
            metadata: ["changes": "\(changes.count)"]
        )

        let hasStructuralChange = changes.contains { change in
            switch change {
            case .siteAdded, .siteRemoved: return true
            case .buildOutputChanged, .sourceChanged: return false
            }
        }

        do {
            // Always rediscover on any change
            let sites = try pipeline.discoverSites()

            if hasStructuralChange {
                // Full pipeline for structural changes: config → reload → start new
                try await pipeline.generateApacheConfig(sites)
                try pipeline.generateCloudflaredConfig(sites)
                try await pipeline.reloadApache()
            }

            // Process per-site changes
            for change in changes {
                switch change {
                case .buildOutputChanged(let name):
                    if let site = sites.first(where: { $0.name == name }),
                       site.type == .server
                    {
                        try await pipeline.restartProcess(site)
                    }

                case .siteAdded(let name):
                    if let site = sites.first(where: { $0.name == name }) {
                        if site.type == .server {
                            // Build the newly added site, then start it
                            let results = try await pipeline.buildSites([site])
                            let succeeded = results.filter {
                                $0.status == .success
                            }
                            if !succeeded.isEmpty {
                                try await pipeline.restartProcess(site)
                            } else {
                                logger.warning(
                                    "New site build failed — not starting",
                                    metadata: ["name": "\(name)"]
                                )
                            }
                        }
                    }

                case .siteRemoved:
                    // Process cleanup handled by structural change path above
                    break

                case .sourceChanged(let name):
                    // Source changes trigger a rebuild → restart cycle
                    if let site = sites.first(where: { $0.name == name }),
                       site.type == .server
                    {
                        logger.info(
                            "Source changed — rebuilding",
                            metadata: ["name": "\(name)"]
                        )
                        let results = try await pipeline.buildSites([site])
                        let succeeded = results.filter {
                            $0.status == .success
                        }
                        if !succeeded.isEmpty {
                            try await pipeline.restartProcess(site)
                            logger.info(
                                "Rebuilt and restarted after source change",
                                metadata: ["name": "\(name)"]
                            )
                        } else {
                            logger.warning(
                                "Rebuild failed after source change",
                                metadata: ["name": "\(name)"]
                            )
                        }
                    }
                }
            }
        } catch {
            logger.error(
                "Failed to process site changes",
                metadata: ["error": "\(error)"]
            )
        }
    }

    /// Handles config file changes from the config watcher.
    func handleConfigChanges(_ changes: [ConfigChange]) async {
        guard state == .running else { return }

        logger.info(
            "Processing config changes",
            metadata: ["changes": "\(changes.map(\.rawValue))"]
        )

        do {
            let sites = try pipeline.discoverSites()

            for change in changes {
                switch change {
                case .cloudflaredConfig:
                    try pipeline.generateCloudflaredConfig(sites)
                case .envFile:
                    // Re-generate all configs when env changes
                    try await pipeline.generateApacheConfig(sites)
                    try pipeline.generateCloudflaredConfig(sites)
                    try await pipeline.reloadApache()
                }
            }
        } catch {
            logger.error(
                "Failed to process config changes",
                metadata: ["error": "\(error)"]
            )
        }
    }

    // MARK: - State Management

    /// Atomically transitions to a new state if the current state matches.
    @discardableResult
    private func setState(_ newState: DaemonState, from expected: DaemonState) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _state == expected else { return false }
        _state = newState
        return true
    }

    /// Unconditionally sets the state.
    private func setState(_ newState: DaemonState) {
        lock.withLock { _state = newState }
    }
}

// MARK: - Notification Name

extension Notification.Name {
    static let orchestratorShutdown = Notification.Name("com.mac9sb.orchestrator.shutdown")
}

// MARK: - SiteWatcherHandler

/// Bridges site watcher delegate callbacks to the daemon.
private final class SiteWatcherHandler: SiteWatcherDelegate, @unchecked Sendable {
    private weak var daemon: OrchestratorDaemon?

    init(daemon: OrchestratorDaemon) {
        self.daemon = daemon
    }

    func siteWatcherDidDetectChanges(_ changes: [SiteChange]) async {
        await daemon?.handleSiteChanges(changes)
    }
}

// MARK: - ConfigWatcherHandler

/// Bridges config watcher delegate callbacks to the daemon.
private final class ConfigWatcherHandler: ConfigWatcherDelegate, @unchecked Sendable {
    private weak var daemon: OrchestratorDaemon?

    init(daemon: OrchestratorDaemon) {
        self.daemon = daemon
    }

    func configWatcherDidDetectChanges(_ changes: [ConfigChange]) async {
        await daemon?.handleConfigChanges(changes)
    }
}
