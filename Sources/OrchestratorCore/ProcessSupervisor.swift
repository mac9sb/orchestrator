import Foundation

import Logging

// MARK: - ProcessStatus

/// The current state of a supervised server process.
///
/// Tracks whether a process is actively running, has been intentionally
/// stopped, or has terminated unexpectedly (crashed).
public enum ProcessStatus: String, Sendable, Equatable {
    /// The process is running and its PID is alive.
    case running

    /// The process was intentionally stopped or has not been started.
    case stopped

    /// The process terminated unexpectedly (non-zero exit or signal).
    case crashed
}

// MARK: - ProcessLauncher Protocol

/// Abstracts long-running process lifecycle for testability.
///
/// Unlike `ProcessExecutor` which runs a command to completion, a
/// `ProcessLauncher` spawns a persistent child process and returns
/// a handle for monitoring and termination.
///
/// ```swift
/// let handle = try launcher.launch(
///     executablePath: "/path/to/App",
///     arguments: ["--port", "8001"],
///     workingDirectory: "/path/to/site",
///     environment: ["PORT": "8001"]
/// )
/// // Later...
/// handle.terminate()
/// ```
public protocol ProcessLauncher: Sendable {
    /// Spawns a long-running process and returns a handle to it.
    ///
    /// - Parameters:
    ///   - executablePath: Absolute path to the server binary.
    ///   - arguments: Command-line arguments for the process.
    ///   - workingDirectory: The working directory for the process.
    ///   - environment: Environment variables to set.
    /// - Returns: A handle for monitoring and controlling the process.
    /// - Throws: If the process cannot be launched.
    func launch(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]
    ) throws -> ProcessHandle
}

/// A handle to a launched child process.
///
/// Provides PID-based monitoring and graceful termination. Implementations
/// must be safe to query from any isolation domain.
public protocol ProcessHandle: Sendable {
    /// The system process identifier.
    var processIdentifier: Int32 { get }

    /// Whether the process is currently running.
    var isRunning: Bool { get }

    /// The termination status, or `nil` if the process is still running.
    var terminationStatus: Int32? { get }

    /// Sends SIGTERM to the process for graceful shutdown.
    func terminate()

    /// Sends SIGKILL to the process for immediate termination.
    func forceTerminate()
}

// MARK: - DefaultProcessLauncher

/// Production implementation that spawns real processes via `Foundation.Process`.
public struct DefaultProcessLauncher: ProcessLauncher {
    /// Path to the log directory for process stdout/stderr.
    private let logDirectory: String

    /// Creates a process launcher.
    ///
    /// - Parameter logDirectory: Directory for per-site log files.
    ///   Defaults to `~/Library/Logs/com.mac9sb`.
    public init(
        logDirectory: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/Library/Logs/com.mac9sb"
    ) {
        self.logDirectory = logDirectory
    }

    public func launch(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]
    ) throws -> ProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

        // Merge with current environment
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment {
            env[key] = value
        }
        process.environment = env

        // Create log directory if needed
        try FileManager.default.createDirectory(
            atPath: logDirectory,
            withIntermediateDirectories: true
        )

        // Derive site name from working directory for log file naming
        let siteName = URL(fileURLWithPath: workingDirectory).lastPathComponent
        let stdoutPath = "\(logDirectory)/\(siteName).log"
        let stderrPath = "\(logDirectory)/\(siteName).error.log"

        let stdoutHandle = FileHandle(forWritingAtPath: stdoutPath)
            ?? { FileManager.default.createFile(atPath: stdoutPath, contents: nil)
                return FileHandle(forWritingAtPath: stdoutPath)! }()
        let stderrHandle = FileHandle(forWritingAtPath: stderrPath)
            ?? { FileManager.default.createFile(atPath: stderrPath, contents: nil)
                return FileHandle(forWritingAtPath: stderrPath)! }()

        stdoutHandle.seekToEndOfFile()
        stderrHandle.seekToEndOfFile()

        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle

        try process.run()

        return FoundationProcessHandle(process: process)
    }
}

// MARK: - FoundationProcessHandle

/// Wraps a `Foundation.Process` as a `ProcessHandle`.
final class FoundationProcessHandle: ProcessHandle, @unchecked Sendable {
    private let process: Process

    init(process: Process) {
        self.process = process
    }

    var processIdentifier: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    var terminationStatus: Int32? {
        process.isRunning ? nil : process.terminationStatus
    }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
    }

    func forceTerminate() {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
    }
}

// MARK: - SupervisorError

/// Errors that can occur during process supervision.
public enum SupervisorError: Error, CustomStringConvertible {
    /// The site is not a server type and cannot be supervised.
    case notAServerSite(siteName: String)

    /// The site has no executable name configured.
    case missingExecutable(siteName: String)

    /// The site has no port assigned.
    case missingPort(siteName: String)

    /// The server binary could not be found on disk.
    case binaryNotFound(siteName: String, path: String)

    /// The process could not be launched.
    case launchFailed(siteName: String, underlying: Error)

    public var description: String {
        switch self {
        case .notAServerSite(let name):
            return "Site '\(name)' is not a server site"
        case .missingExecutable(let name):
            return "Site '\(name)' has no executable name"
        case .missingPort(let name):
            return "Site '\(name)' has no port assigned"
        case .binaryNotFound(let name, let path):
            return "Binary not found for '\(name)' at: \(path)"
        case .launchFailed(let name, let error):
            return "Failed to launch '\(name)': \(error)"
        }
    }
}

// MARK: - ManagedProcess

/// Internal state for a supervised process.
struct ManagedProcess: Sendable {
    /// The site this process belongs to.
    let site: Site

    /// The handle to the running process.
    let handle: ProcessHandle

    /// The resolved path to the binary that was launched.
    let binaryPath: String

    /// Timestamp when the process was started.
    let startedAt: ContinuousClock.Instant

    /// Number of consecutive crashes since last successful run.
    var crashCount: Int
}

// MARK: - ProcessSupervisor

/// Manages the lifecycle of server processes for all sites.
///
/// Launches server binaries as child processes, monitors their PIDs,
/// detects crashes, and automatically restarts failed processes with
/// throttling to prevent crash loops.
///
/// The supervisor mirrors the behavior of the shell-based
/// the legacy server-manager script but provides a structured Swift API suitable
/// for integration into the orchestrator.
///
/// The component is designed for testability — process launching is
/// abstracted behind the `ProcessLauncher` protocol, and binary
/// resolution uses the `FileSystem` protocol.
///
/// ```swift
/// let supervisor = ProcessSupervisor(configuration: config)
/// try await supervisor.startAll(sites)
/// let status = await supervisor.status(for: site)
/// ```
public actor ProcessSupervisor {
    /// Managed processes keyed by site name.
    private var processes: [String: ManagedProcess] = [:]

    /// Sites that crashed and were intentionally not restarted (e.g. crash loop).
    private var crashedSites: Set<String> = []

    /// The process launcher for spawning child processes.
    private let launcher: ProcessLauncher

    /// Filesystem abstraction for binary resolution.
    private let fileSystem: FileSystem

    /// Logger for supervision events.
    private let logger: Logger

    /// Maximum consecutive crashes before stopping auto-restart.
    private let maxCrashCount: Int

    /// Minimum uptime (in seconds) before a restart is not considered a crash loop.
    private let minUptimeSeconds: Double

    /// Creates a process supervisor.
    ///
    /// - Parameters:
    ///   - launcher: Process launcher. Defaults to `DefaultProcessLauncher`.
    ///   - fileSystem: Filesystem for binary lookup. Defaults to `DefaultFileSystem`.
    ///   - maxCrashCount: Maximum consecutive crashes before giving up.
    ///     Defaults to 5.
    ///   - minUptimeSeconds: Minimum uptime in seconds to reset the crash counter.
    ///     Defaults to 10.
    ///   - logger: Logger instance.
    public init(
        launcher: ProcessLauncher = DefaultProcessLauncher(),
        fileSystem: FileSystem = DefaultFileSystem(),
        maxCrashCount: Int = 5,
        minUptimeSeconds: Double = 10,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.supervisor")
    ) {
        self.launcher = launcher
        self.fileSystem = fileSystem
        self.maxCrashCount = maxCrashCount
        self.minUptimeSeconds = minUptimeSeconds
        self.logger = logger
    }

    // MARK: - Public API

    /// Launches all server-type sites.
    ///
    /// Static sites are silently skipped. Sites that fail to launch
    /// are logged but do not prevent other sites from starting.
    ///
    /// - Parameter sites: The sites to start.
    /// - Returns: The names of sites that were successfully started.
    @discardableResult
    public func startAll(_ sites: [Site]) async -> [String] {
        var started: [String] = []

        logger.info(
            "Starting all server sites",
            metadata: ["total": "\(sites.count)"]
        )

        for site in sites {
            guard site.type == .server else {
                logger.debug(
                    "Skipping non-server site",
                    metadata: ["name": "\(site.name)"]
                )
                continue
            }

            do {
                try launchSite(site)
                started.append(site.name)
            } catch {
                logger.error(
                    "Failed to start site",
                    metadata: [
                        "name": "\(site.name)",
                        "error": "\(error)",
                    ]
                )
            }
        }

        logger.info(
            "Startup complete",
            metadata: [
                "started": "\(started.count)",
                "total": "\(sites.count)",
            ]
        )

        return started
    }

    /// Restarts a single site's server process.
    ///
    /// Stops the existing process (if running), resets the crash counter,
    /// and launches a fresh instance.
    ///
    /// - Parameter site: The site to restart.
    /// - Throws: `SupervisorError` if the site cannot be restarted.
    public func restart(_ site: Site) throws {
        logger.info(
            "Restart requested",
            metadata: ["name": "\(site.name)"]
        )

        // Stop existing process if running
        stopProcess(for: site.name)

        // Clear crashed state so it can restart cleanly
        crashedSites.remove(site.name)

        // Launch fresh
        try launchSite(site, crashCount: 0)

        logger.info(
            "Restarted successfully",
            metadata: ["name": "\(site.name)"]
        )
    }

    /// Returns the current status of a site's server process.
    ///
    /// - Parameter site: The site to query.
    /// - Returns: The process status.
    public func status(for site: Site) -> ProcessStatus {
        processStatus(for: site.name)
    }

    /// Returns the status of all managed processes.
    ///
    /// - Returns: A dictionary mapping site names to their process status.
    public func allStatuses() -> [String: ProcessStatus] {
        var statuses: [String: ProcessStatus] = [:]
        for (name, managed) in processes {
            if managed.handle.isRunning {
                statuses[name] = .running
            } else {
                statuses[name] = .crashed
            }
        }
        for name in crashedSites where statuses[name] == nil {
            statuses[name] = .crashed
        }
        return statuses
    }

    /// Stops all managed processes gracefully.
    ///
    /// Sends SIGTERM to each process and removes it from supervision.
    public func stopAll() {
        logger.info("Stopping all managed processes")

        for (name, _) in processes {
            stopProcess(for: name)
        }

        processes.removeAll()
        crashedSites.removeAll()

        logger.info("All processes stopped")
    }

    /// Checks all managed processes and restarts any that have crashed.
    ///
    /// This is the reconciliation loop entry point. It inspects each
    /// managed process, detects crashes, and auto-restarts with
    /// throttling. Processes that exceed `maxCrashCount` consecutive
    /// crashes are marked as crashed and left stopped.
    ///
    /// - Returns: The names of sites that were restarted.
    @discardableResult
    public func reconcile() async -> [String] {
        var restarted: [String] = []

        for (name, managed) in processes {
            guard !managed.handle.isRunning else { continue }

            // Process has died
            let exitCode = managed.handle.terminationStatus ?? -1
            let elapsed = ContinuousClock.now - managed.startedAt
            let uptimeSeconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18

            logger.warning(
                "Process died",
                metadata: [
                    "name": "\(name)",
                    "exitCode": "\(exitCode)",
                    "uptime": "\(String(format: "%.1f", uptimeSeconds))s",
                    "crashCount": "\(managed.crashCount + 1)",
                ]
            )

            let newCrashCount: Int
            if uptimeSeconds >= minUptimeSeconds {
                // Ran long enough — reset crash counter
                newCrashCount = 1
            } else {
                newCrashCount = managed.crashCount + 1
            }

            if newCrashCount >= maxCrashCount {
                logger.error(
                    "Crash loop detected — giving up",
                    metadata: [
                        "name": "\(name)",
                        "crashes": "\(newCrashCount)",
                        "maxCrashCount": "\(maxCrashCount)",
                    ]
                )
                processes.removeValue(forKey: name)
                crashedSites.insert(name)
                continue
            }

            // Auto-restart
            do {
                try launchSite(managed.site, crashCount: newCrashCount)
                restarted.append(name)
                logger.info(
                    "Auto-restarted",
                    metadata: [
                        "name": "\(name)",
                        "crashCount": "\(newCrashCount)",
                    ]
                )
            } catch {
                logger.error(
                    "Auto-restart failed",
                    metadata: [
                        "name": "\(name)",
                        "error": "\(error)",
                    ]
                )
                processes.removeValue(forKey: name)
                crashedSites.insert(name)
            }
        }

        return restarted
    }

    // MARK: - Internal Queries

    /// Returns the managed process info for a site, if any.
    ///
    /// Exposed for testing to verify internal state.
    func managedProcess(for siteName: String) -> ManagedProcess? {
        processes[siteName]
    }

    // MARK: - Private

    /// Resolves the binary path and launches a site's server process.
    private func launchSite(_ site: Site, crashCount: Int = 0) throws {
        guard site.type == .server else {
            throw SupervisorError.notAServerSite(siteName: site.name)
        }

        guard let executableName = site.executableName else {
            throw SupervisorError.missingExecutable(siteName: site.name)
        }

        guard let port = site.port else {
            throw SupervisorError.missingPort(siteName: site.name)
        }

        // Resolve binary path (legacy or triple layout)
        let binaryPath = resolveBinaryPath(site: site, executableName: executableName)

        guard let resolvedPath = binaryPath else {
            let expectedPath = "\(site.path)/.build/release/\(executableName)"
            throw SupervisorError.binaryNotFound(
                siteName: site.name,
                path: expectedPath
            )
        }

        do {
            let handle = try launcher.launch(
                executablePath: resolvedPath,
                arguments: ["--port", "\(port)"],
                workingDirectory: site.path,
                environment: ["PORT": "\(port)"]
            )

            let managed = ManagedProcess(
                site: site,
                handle: handle,
                binaryPath: resolvedPath,
                startedAt: .now,
                crashCount: crashCount
            )

            processes[site.name] = managed

            logger.info(
                "Launched",
                metadata: [
                    "name": "\(site.name)",
                    "pid": "\(handle.processIdentifier)",
                    "port": "\(port)",
                    "binary": "\(resolvedPath)",
                ]
            )
        } catch {
            throw SupervisorError.launchFailed(
                siteName: site.name,
                underlying: error
            )
        }
    }

    /// Resolves the release binary path for a site.
    ///
    /// Checks both the legacy `.build/release/<exec>` layout and the
    /// target-triple layout `.build/<triple>/release/<exec>`.
    private func resolveBinaryPath(site: Site, executableName: String) -> String? {
        // Legacy layout
        let legacyPath = "\(site.path)/.build/release/\(executableName)"
        if fileSystem.fileExists(atPath: legacyPath) {
            return legacyPath
        }

        // Target-triple layout
        let buildPath = "\(site.path)/.build"
        guard fileSystem.directoryExists(atPath: buildPath) else {
            return nil
        }

        do {
            let entries = try fileSystem.contentsOfDirectory(atPath: buildPath)
            for entry in entries {
                let parts = entry.split(separator: "-")
                guard parts.count >= 3 else { continue }

                let candidatePath = "\(buildPath)/\(entry)/release/\(executableName)"
                if fileSystem.fileExists(atPath: candidatePath) {
                    return candidatePath
                }
            }
        } catch {
            // Can't enumerate .build — no binary found
        }

        return nil
    }

    /// Stops a process by name, sending SIGTERM.
    private func stopProcess(for name: String) {
        guard let managed = processes[name] else { return }

        if managed.handle.isRunning {
            logger.info(
                "Stopping process",
                metadata: [
                    "name": "\(name)",
                    "pid": "\(managed.handle.processIdentifier)",
                ]
            )
            managed.handle.terminate()
        }

        processes.removeValue(forKey: name)
    }

    /// Computes the current status for a site name.
    private func processStatus(for name: String) -> ProcessStatus {
        if crashedSites.contains(name) {
            return .crashed
        }

        guard let managed = processes[name] else {
            return .stopped
        }

        if managed.handle.isRunning {
            return .running
        }

        return .crashed
    }
}
