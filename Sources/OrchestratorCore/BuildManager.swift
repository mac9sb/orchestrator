import Foundation

import Logging

// MARK: - BuildResult

/// The outcome of building a single site.
///
/// Captures the site identity, status, and any output produced
/// by the build process for structured reporting.
public struct BuildResult: Sendable, Equatable {
    /// The site that was built.
    public let site: Site

    /// The outcome status of the build.
    public let status: Status

    /// Combined stdout and stderr output from the build process.
    public let log: String

    /// The wall-clock duration of the build, in seconds.
    public let duration: TimeInterval

    /// Possible outcomes of a build operation.
    public enum Status: String, Sendable, Equatable {
        /// The build completed with exit code 0.
        case success

        /// The build process exited with a non-zero code.
        case failure

        /// The build was not attempted (e.g. static-only site).
        case skipped
    }

    /// Creates a build result.
    ///
    /// - Parameters:
    ///   - site: The site that was built.
    ///   - status: The outcome status.
    ///   - log: Combined stdout/stderr output.
    ///   - duration: Wall-clock duration in seconds.
    public init(
        site: Site,
        status: Status,
        log: String = "",
        duration: TimeInterval = 0
    ) {
        self.site = site
        self.status = status
        self.log = log
        self.duration = duration
    }
}

// MARK: - CustomStringConvertible

extension BuildResult: CustomStringConvertible {
    public var description: String {
        let time = String(format: "%.1fs", duration)
        return "\(site.name): \(status.rawValue) (\(time))"
    }
}

// MARK: - ProcessExecutor Protocol

/// Abstracts process execution for testability.
///
/// Allows injecting a mock executor during tests instead of
/// spawning real processes.
public protocol ProcessExecutor: Sendable {
    /// Runs a command and returns its output and exit status.
    ///
    /// - Parameters:
    ///   - executablePath: Absolute path to the executable.
    ///   - arguments: Command-line arguments.
    ///   - workingDirectory: The working directory for the process.
    /// - Returns: A tuple of exit code, stdout, and stderr.
    /// - Throws: If the process cannot be launched.
    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: String
    ) async throws -> ProcessOutput
}

/// The output captured from a completed process.
public struct ProcessOutput: Sendable {
    /// The process exit code.
    public let exitCode: Int32

    /// Standard output as UTF-8 text.
    public let stdout: String

    /// Standard error as UTF-8 text.
    public let stderr: String

    /// Creates a process output.
    ///
    /// - Parameters:
    ///   - exitCode: The process exit code.
    ///   - stdout: Standard output text.
    ///   - stderr: Standard error text.
    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

// MARK: - DefaultProcessExecutor

/// Production implementation that spawns real processes via `Foundation.Process`.
public struct DefaultProcessExecutor: ProcessExecutor {
    public init() {}

    public func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: String
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        // Read pipes before waitUntilExit to avoid deadlocks on large output
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        process.waitUntilExit()

        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""

        return ProcessOutput(
            exitCode: process.terminationStatus,
            stdout: stdout,
            stderr: stderr
        )
    }
}

// MARK: - BuildError

/// Errors that can occur during build orchestration.
public enum BuildError: Error, CustomStringConvertible {
    /// The swift executable could not be found.
    case swiftNotFound

    /// A build process could not be launched.
    case launchFailed(siteName: String, underlying: Error)

    public var description: String {
        switch self {
        case .swiftNotFound:
            return "Cannot locate swift executable"
        case .launchFailed(let name, let error):
            return "Failed to launch build for '\(name)': \(error)"
        }
    }
}

// MARK: - BuildManager

/// Orchestrates parallel Swift package builds across multiple sites.
///
/// Uses a task group with bounded concurrency to build up to
/// `maxConcurrency` sites simultaneously. Only server-type sites
/// with a `Package.swift` are built; static sites are skipped.
///
/// The component is designed for testability — process execution
/// is abstracted behind the `ProcessExecutor` protocol.
///
/// ```swift
/// let manager = BuildManager()
/// let results = try await manager.buildAll(sites)
/// for result in results {
///     print(result)
/// }
/// ```
public actor BuildManager {
    /// Maximum number of concurrent build processes.
    private let maxConcurrency: Int

    /// The process executor used to run build commands.
    private let executor: ProcessExecutor

    /// Path to the swift executable.
    private let swiftPath: String

    /// Logger for build progress.
    private let logger: Logger

    /// Creates a build manager.
    ///
    /// - Parameters:
    ///   - maxConcurrency: Maximum parallel builds. Defaults to 4.
    ///   - executor: Process executor. Defaults to `DefaultProcessExecutor`.
    ///   - swiftPath: Path to the swift binary. Defaults to `/usr/bin/swift`.
    ///   - logger: Logger instance.
    public init(
        maxConcurrency: Int = 4,
        executor: ProcessExecutor = DefaultProcessExecutor(),
        swiftPath: String = "/usr/bin/swift",
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.build")
    ) {
        self.maxConcurrency = max(1, maxConcurrency)
        self.executor = executor
        self.swiftPath = swiftPath
        self.logger = logger
    }

    /// Builds all eligible sites in parallel.
    ///
    /// Server-type sites are built using `swift build -c release`.
    /// Static sites are skipped with a `.skipped` result. Build
    /// failures are captured — they do not cancel other builds.
    ///
    /// Results are returned in the same order as the input sites array.
    ///
    /// - Parameter sites: The sites to build.
    /// - Returns: A build result for each input site.
    public func buildAll(_ sites: [Site]) async throws -> [BuildResult] {
        guard !sites.isEmpty else { return [] }

        logger.info(
            "Starting builds",
            metadata: [
                "total": "\(sites.count)",
                "maxConcurrency": "\(maxConcurrency)",
            ]
        )

        // Build results indexed by position to preserve input order
        let results = await withTaskGroup(
            of: (Int, BuildResult).self,
            returning: [BuildResult].self
        ) { group in
            var active = 0
            var nextIndex = 0
            var collected: [(Int, BuildResult)] = []

            while nextIndex < sites.count || active > 0 {
                // Enqueue up to maxConcurrency tasks
                while active < maxConcurrency && nextIndex < sites.count {
                    let index = nextIndex
                    let site = sites[index]
                    nextIndex += 1
                    active += 1

                    group.addTask {
                        let result = await self.buildSite(site)
                        return (index, result)
                    }
                }

                // Wait for one to complete before enqueuing more
                if let (index, result) = await group.next() {
                    active -= 1
                    collected.append((index, result))
                }
            }

            // Sort by original index to preserve input order
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }

        let succeeded = results.filter { $0.status == .success }.count
        let failed = results.filter { $0.status == .failure }.count
        let skipped = results.filter { $0.status == .skipped }.count

        logger.info(
            "Builds complete",
            metadata: [
                "succeeded": "\(succeeded)",
                "failed": "\(failed)",
                "skipped": "\(skipped)",
            ]
        )

        return results
    }

    // MARK: - Private

    /// Builds a single site, returning a structured result.
    ///
    /// Static sites are immediately skipped. Server sites are built
    /// via `swift build -c release` in the site's directory.
    private func buildSite(_ site: Site) async -> BuildResult {
        // Skip static sites — they don't need a Swift build
        guard site.type == .server else {
            logger.debug(
                "Skipping static site",
                metadata: ["name": "\(site.name)"]
            )
            return BuildResult(site: site, status: .skipped)
        }

        logger.info(
            "Building site",
            metadata: ["name": "\(site.name)", "path": "\(site.path)"]
        )

        let start = ContinuousClock.now

        do {
            let output = try await executor.run(
                executablePath: swiftPath,
                arguments: ["build", "-c", "release"],
                workingDirectory: site.path
            )

            let elapsed = ContinuousClock.now - start
            let seconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18

            let log = combineLogs(stdout: output.stdout, stderr: output.stderr)

            if output.exitCode == 0 {
                logger.info(
                    "Build succeeded",
                    metadata: [
                        "name": "\(site.name)",
                        "duration": "\(String(format: "%.1f", seconds))s",
                    ]
                )
                return BuildResult(
                    site: site,
                    status: .success,
                    log: log,
                    duration: seconds
                )
            } else {
                logger.error(
                    "Build failed",
                    metadata: [
                        "name": "\(site.name)",
                        "exitCode": "\(output.exitCode)",
                        "duration": "\(String(format: "%.1f", seconds))s",
                    ]
                )
                return BuildResult(
                    site: site,
                    status: .failure,
                    log: log,
                    duration: seconds
                )
            }
        } catch {
            let elapsed = ContinuousClock.now - start
            let seconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18

            logger.error(
                "Build launch failed",
                metadata: [
                    "name": "\(site.name)",
                    "error": "\(error)",
                ]
            )
            return BuildResult(
                site: site,
                status: .failure,
                log: "Launch error: \(error)",
                duration: seconds
            )
        }
    }

    /// Combines stdout and stderr into a single log string.
    ///
    /// Prefixes each section for clarity when both are non-empty.
    private func combineLogs(stdout: String, stderr: String) -> String {
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)

        if out.isEmpty && err.isEmpty {
            return ""
        }

        if out.isEmpty {
            return err
        }

        if err.isEmpty {
            return out
        }

        return "[stdout]\n\(out)\n\n[stderr]\n\(err)"
    }
}
