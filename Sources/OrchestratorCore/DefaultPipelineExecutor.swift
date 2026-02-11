import Foundation

import Logging

// MARK: - DefaultPipelineExecutor

/// Concrete `PipelineExecutor` that wires real orchestrator components together.
///
/// Bridges the `PipelineExecutor` protocol to the production implementations
/// of `SiteDiscovery`, `BuildManager`, `ApacheConfigGenerator`,
/// `CloudflaredConfigGenerator`, and `ProcessSupervisor`.
///
/// ```swift
/// let config = try Configuration.load()
/// let executor = DefaultPipelineExecutor(configuration: config)
/// let daemon = OrchestratorDaemon(
///     configuration: config,
///     pipeline: executor
/// )
/// ```
public final class DefaultPipelineExecutor: PipelineExecutor, @unchecked Sendable {
    private let configuration: Configuration
    private let discovery: SiteDiscovery
    private let buildManager: BuildManager
    private let apacheGenerator: ApacheConfigGenerator
    private let cloudflaredGenerator: CloudflaredConfigGenerator
    private let supervisor: ProcessSupervisor
    private let processExecutor: ProcessExecutor
    private let logger: Logger

    /// Creates a default pipeline executor.
    ///
    /// - Parameters:
    ///   - configuration: The orchestrator configuration.
    ///   - portAssigner: Port assigner for server sites.
    ///     Pass `nil` to skip port assignment.
    ///   - maxBuildConcurrency: Maximum parallel builds. Defaults to 4.
    ///   - logger: Logger instance.
    public init(
        configuration: Configuration,
        portAssigner: PortAssigner? = nil,
        maxBuildConcurrency: Int = 4,
        cloudflaredConfigSourcePath: String? = nil,
        processExecutor: ProcessExecutor = DefaultProcessExecutor(),
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.pipeline")
    ) {
        self.configuration = configuration
        self.logger = logger
        self.processExecutor = processExecutor

        self.discovery = SiteDiscovery(
            configuration: configuration,
            portAssigner: portAssigner,
            logger: logger
        )

        self.buildManager = BuildManager(
            maxConcurrency: maxBuildConcurrency,
            logger: logger
        )

        self.apacheGenerator = ApacheConfigGenerator(
            configuration: configuration,
            logger: logger
        )

        self.cloudflaredGenerator = CloudflaredConfigGenerator(
            configuration: configuration,
            sourceConfigPath: cloudflaredConfigSourcePath,
            logger: logger
        )

        self.supervisor = ProcessSupervisor(
            logger: logger
        )
    }

    // MARK: - PipelineExecutor

    public func discoverSites() throws -> [Site] {
        try discovery.discoverSites()
    }

    public func buildSites(_ sites: [Site]) async throws -> [BuildResult] {
        try await buildManager.buildAll(sites)
    }

    public func generateApacheConfig(_ sites: [Site]) async throws {
        try await apacheGenerator.generate(sites)
    }

    public func generateCloudflaredConfig(_ sites: [Site]) throws {
        try cloudflaredGenerator.generate(sites)
    }

    @discardableResult
    public func startAllProcesses(_ sites: [Site]) async -> [String] {
        await supervisor.startAll(sites)
    }

    public func stopAllProcesses() async {
        await supervisor.stopAll()
    }

    public func restartProcess(_ site: Site) async throws {
        try await supervisor.restart(site)
    }

    @discardableResult
    public func reconcileProcesses() async -> [String] {
        await supervisor.reconcile()
    }

    public func reloadApache() async throws {
        logger.info("Reloading Apache")

        let output = try await processExecutor.run(
            executablePath: "/usr/sbin/apachectl",
            arguments: ["graceful"],
            workingDirectory: "/"
        )

        if output.exitCode != 0 {
            let message = output.stderr.isEmpty ? output.stdout : output.stderr
            logger.error(
                "Apache reload failed",
                metadata: [
                    "exitCode": "\(output.exitCode)",
                    "output": "\(message)",
                ]
            )
            throw PipelineError.apacheReloadFailed(output: message)
        }

        logger.info("Apache reloaded successfully")
    }
}

// MARK: - PipelineError

/// Errors specific to the default pipeline executor.
public enum PipelineError: Error, CustomStringConvertible {
    /// `apachectl graceful` failed.
    case apacheReloadFailed(output: String)

    public var description: String {
        switch self {
        case .apacheReloadFailed(let output):
            return "Apache reload failed: \(output)"
        }
    }
}
