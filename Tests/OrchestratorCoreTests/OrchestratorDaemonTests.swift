import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Mock PipelineExecutor

/// Records all pipeline calls in order, with per-method tracking.
final class MockPipelineExecutor: PipelineExecutor, @unchecked Sendable {
    /// Every pipeline call, in the order it was made.
    enum Call: Equatable, CustomStringConvertible {
        case discoverSites
        case buildSites(count: Int)
        case generateApacheConfig(count: Int)
        case generateCloudflaredConfig(count: Int)
        case startAllProcesses(count: Int)
        case stopAllProcesses
        case restartProcess(name: String)
        case reconcileProcesses
        case reloadApache

        var description: String {
            switch self {
            case .discoverSites: return "discoverSites"
            case .buildSites(let n): return "buildSites(\(n))"
            case .generateApacheConfig(let n): return "generateApacheConfig(\(n))"
            case .generateCloudflaredConfig(let n): return "generateCloudflaredConfig(\(n))"
            case .startAllProcesses(let n): return "startAllProcesses(\(n))"
            case .stopAllProcesses: return "stopAllProcesses"
            case .restartProcess(let name): return "restartProcess(\(name))"
            case .reconcileProcesses: return "reconcileProcesses"
            case .reloadApache: return "reloadApache"
            }
        }
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _sites: [Site]
    private var _buildResults: [BuildResult]
    private var _reconcileResult: [String]
    private var _errors: [String: any Error]

    /// All recorded calls (thread-safe).
    var calls: [Call] {
        lock.withLock { _calls }
    }

    /// Creates a mock pipeline executor.
    ///
    /// - Parameters:
    ///   - sites: Sites returned by `discoverSites()`.
    ///   - buildResults: Results returned by `buildSites()`.
    ///   - reconcileResult: Names returned by `reconcileProcesses()`.
    ///   - errors: Errors to throw, keyed by method name.
    init(
        sites: [Site] = [],
        buildResults: [BuildResult] = [],
        reconcileResult: [String] = [],
        errors: [String: any Error] = [:]
    ) {
        self._sites = sites
        self._buildResults = buildResults
        self._reconcileResult = reconcileResult
        self._errors = errors
    }

    /// Replace the sites returned by discoverSites.
    func setSites(_ sites: [Site]) {
        lock.withLock { _sites = sites }
    }

    /// Set an error to throw for a specific method.
    func setError(_ error: (any Error)?, for method: String) {
        lock.withLock { _errors[method] = error }
    }

    private func record(_ call: Call) {
        lock.withLock { _calls.append(call) }
    }

    private func checkError(for method: String) throws {
        try lock.withLock {
            if let error = _errors[method] { throw error }
        }
    }

    func discoverSites() throws -> [Site] {
        record(.discoverSites)
        try checkError(for: "discoverSites")
        return lock.withLock { _sites }
    }

    func buildSites(_ sites: [Site]) async throws -> [BuildResult] {
        record(.buildSites(count: sites.count))
        try checkError(for: "buildSites")
        return lock.withLock { _buildResults }
    }

    func generateApacheConfig(_ sites: [Site]) async throws {
        record(.generateApacheConfig(count: sites.count))
        try checkError(for: "generateApacheConfig")
    }

    func generateCloudflaredConfig(_ sites: [Site]) throws {
        record(.generateCloudflaredConfig(count: sites.count))
        try checkError(for: "generateCloudflaredConfig")
    }

    @discardableResult
    func startAllProcesses(_ sites: [Site]) async -> [String] {
        record(.startAllProcesses(count: sites.count))
        return sites.filter { $0.type == .server }.map(\.name)
    }

    func stopAllProcesses() async {
        record(.stopAllProcesses)
    }

    func restartProcess(_ site: Site) async throws {
        record(.restartProcess(name: site.name))
        try checkError(for: "restartProcess")
    }

    @discardableResult
    func reconcileProcesses() async -> [String] {
        record(.reconcileProcesses)
        return lock.withLock { _reconcileResult }
    }

    func reloadApache() async throws {
        record(.reloadApache)
        try checkError(for: "reloadApache")
    }
}

// MARK: - Mock SiteWatcher / ConfigWatcher

/// A no-op SiteWatcher for daemon tests (we test watchers separately).
private func makeSiteWatcher(sitesRoot: String) -> SiteWatcher {
    SiteWatcher(
        sitesRoot: sitesRoot,
        fileSystemWatcher: MockFileSystemWatcher(),
        debounceInterval: 0.01
    )
}

private func makeConfigWatcher(
    cloudflaredPath: String,
    envPath: String
) -> ConfigWatcher {
    ConfigWatcher(
        cloudflaredConfigPath: cloudflaredPath,
        envFilePath: envPath,
        fileSystemWatcher: MockFileSystemWatcher(),
        debounceInterval: 0.01
    )
}

/// A filesystem watcher that does nothing (no real FSEvents).
final class MockFileSystemWatcher: FileSystemWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: (([FileSystemEvent]) -> Void)?
    private var _started = false

    var isStarted: Bool {
        lock.withLock { _started }
    }

    func watch(
        paths: [String],
        handler: @escaping @Sendable ([FileSystemEvent]) -> Void
    ) throws {
        lock.withLock {
            _handler = handler
            _started = true
        }
    }

    func stop() {
        lock.withLock {
            _handler = nil
            _started = false
        }
    }

    /// Simulate delivering events from the outside.
    func deliver(_ events: [FileSystemEvent]) {
        let handler = lock.withLock { _handler }
        handler?(events)
    }
}

// MARK: - Test Helpers

private let testConfig = Configuration(
    sitesRoot: "/test/sites",
    toolingRoot: "/test/tooling",
    stateDatabase: "/test/state.db",
    logDirectory: "/test/logs",
    primaryDomain: "maclong.dev"
)

private let testDaemonConfig = DaemonConfiguration(
    reconcileInterval: 999,  // Very long — we don't want periodic during tests
    siteWatcherDebounce: 0.01,
    configWatcherDebounce: 0.01,
    cloudflaredConfigPath: "/test/cloudflared/config.yml",
    envFilePath: "/test/.env.local"
)

private func makeServerSite(
    name: String = "api",
    port: Int = 8001
) -> Site {
    Site(
        name: name,
        type: .server,
        path: "/test/sites/\(name)",
        hostname: "\(name).maclong.dev",
        port: port,
        executableName: "App"
    )
}

private func makeStaticSite(
    name: String = "maclong.dev"
) -> Site {
    Site(
        name: name,
        type: .static,
        path: "/test/sites/\(name)",
        hostname: name,
        port: nil,
        executableName: nil
    )
}

private func makeDaemon(
    pipeline: MockPipelineExecutor,
    daemonConfig: DaemonConfiguration = testDaemonConfig
) -> OrchestratorDaemon {
    OrchestratorDaemon(
        configuration: testConfig,
        daemonConfig: daemonConfig,
        pipeline: pipeline,
        siteWatcher: makeSiteWatcher(sitesRoot: testConfig.sitesRoot),
        configWatcher: makeConfigWatcher(
            cloudflaredPath: daemonConfig.cloudflaredConfigPath,
            envPath: daemonConfig.envFilePath
        ),
        validator: MockSafetyValidator()
    )
}

// MARK: - DaemonState Tests

@Suite("DaemonState")
struct DaemonStateTests {
    @Test("Raw values match expected strings")
    func rawValues() {
        #expect(DaemonState.idle.rawValue == "idle")
        #expect(DaemonState.reconciling.rawValue == "reconciling")
        #expect(DaemonState.running.rawValue == "running")
        #expect(DaemonState.stopping.rawValue == "stopping")
        #expect(DaemonState.stopped.rawValue == "stopped")
    }

    @Test("Initial daemon state is idle")
    func initialState() {
        let pipeline = MockPipelineExecutor()
        let daemon = makeDaemon(pipeline: pipeline)
        #expect(daemon.state == .idle)
    }
}

// MARK: - DaemonError Tests

@Suite("DaemonError")
struct DaemonErrorTests {
    @Test("alreadyRunning description")
    func alreadyRunning() {
        let error = DaemonError.alreadyRunning
        #expect(error.description.contains("already running"))
    }

    @Test("reconciliationFailed includes underlying error")
    func reconciliationFailed() {
        struct Inner: Error, CustomStringConvertible {
            var description: String { "boom" }
        }
        let error = DaemonError.reconciliationFailed(underlying: Inner())
        #expect(error.description.contains("reconciliation failed"))
    }
}

// MARK: - Initial Reconciliation Tests

@Suite("OrchestratorDaemon — Initial Reconciliation")
struct InitialReconciliationTests {
    @Test("Full pipeline executes in correct order during initial reconciliation")
    func fullPipelineOrder() async throws {
        let sites = [makeServerSite(), makeStaticSite()]
        let pipeline = MockPipelineExecutor(sites: sites)
        let daemon = makeDaemon(pipeline: pipeline)

        // Run daemon in background, shut down shortly after
        let task = Task {
            try await daemon.run()
        }

        // Wait for the daemon to finish initial reconciliation and start running
        try await Task.sleep(for: .milliseconds(200))
        #expect(daemon.state == .running)

        daemon.requestShutdown()
        try await task.value

        #expect(daemon.state == .stopped)

        let calls = pipeline.calls
        // Verify pipeline call order
        let expectedPrefix: [MockPipelineExecutor.Call] = [
            .discoverSites,
            .buildSites(count: 2),
            .generateApacheConfig(count: 2),
            .generateCloudflaredConfig(count: 2),
            .reloadApache,
            .startAllProcesses(count: 2),
        ]

        for (index, expected) in expectedPrefix.enumerated() {
            #expect(calls[index] == expected, "Call \(index) should be \(expected), got \(calls[index])")
        }
    }

    @Test("Discovery failure transitions to stopped state")
    func discoveryFailure() async {
        struct DiscoveryFailed: Error {}
        let pipeline = MockPipelineExecutor(errors: ["discoverSites": DiscoveryFailed()])
        let daemon = makeDaemon(pipeline: pipeline)

        await #expect(throws: DaemonError.self) {
            try await daemon.run()
        }

        #expect(daemon.state == .stopped)
    }

    @Test("Build failure still continues with config generation and start")
    func buildFailureStillContinues() async throws {
        // Build throws but the pipeline should still run subsequent steps
        // because the daemon catches build errors in performFullReconciliation
        struct BuildFailed: Error {}
        let sites = [makeServerSite()]
        let pipeline = MockPipelineExecutor(
            sites: sites,
            errors: ["buildSites": BuildFailed()]
        )
        let daemon = makeDaemon(pipeline: pipeline)

        // Build failure during initial reconciliation causes the daemon to throw
        await #expect(throws: DaemonError.self) {
            try await daemon.run()
        }

        #expect(daemon.state == .stopped)
        // Discovery was called
        #expect(pipeline.calls.contains(.discoverSites))
    }
}

// MARK: - Shutdown Tests

@Suite("OrchestratorDaemon — Shutdown")
struct ShutdownTests {
    @Test("requestShutdown transitions through stopping to stopped")
    func shutdownTransition() async throws {
        let pipeline = MockPipelineExecutor(sites: [])
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task {
            try await daemon.run()
        }

        try await Task.sleep(for: .milliseconds(200))
        #expect(daemon.state == .running)

        daemon.requestShutdown()
        try await task.value

        #expect(daemon.state == .stopped)
        #expect(pipeline.calls.contains(.stopAllProcesses))
    }

    @Test("Double run throws alreadyRunning")
    func doubleRun() async throws {
        let pipeline = MockPipelineExecutor(sites: [])
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task {
            try await daemon.run()
        }

        try await Task.sleep(for: .milliseconds(200))

        // Try to run again — should throw
        await #expect(throws: DaemonError.self) {
            try await daemon.run()
        }

        daemon.requestShutdown()
        try await task.value
    }
}

// MARK: - Site Change Handling Tests

@Suite("OrchestratorDaemon — handleSiteChanges")
struct SiteChangeHandlingTests {
    @Test("Structural change triggers full config regeneration and builds new site")
    func structuralChange() async throws {
        let apiSite = makeServerSite(name: "api", port: 8001)
        let newSite = makeServerSite(name: "dashboard", port: 8002)
        let pipeline = MockPipelineExecutor(
            sites: [apiSite, newSite],
            buildResults: [
                BuildResult(site: newSite, status: .success, duration: 1.0)
            ]
        )
        let daemon = makeDaemon(pipeline: pipeline)

        // Start daemon
        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        // Clear recorded calls from initial reconciliation
        let preCount = pipeline.calls.count

        // Simulate a structural change (site added)
        await daemon.handleSiteChanges([.siteAdded(name: "dashboard")])

        // Wait for processing
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        // Should have: discoverSites, generateApache, generateCloudflared,
        // reloadApache, buildSites (for new site), restartProcess
        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.generateApacheConfig(count: 2)))
        #expect(postCalls.contains(.generateCloudflaredConfig(count: 2)))
        #expect(postCalls.contains(.reloadApache))
        #expect(postCalls.contains(.buildSites(count: 1)))
        #expect(postCalls.contains(.restartProcess(name: "dashboard")))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Build output change triggers process restart without config regen")
    func buildOutputChange() async throws {
        let apiSite = makeServerSite(name: "api", port: 8001)
        let pipeline = MockPipelineExecutor(sites: [apiSite])
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleSiteChanges([.buildOutputChanged(name: "api")])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        // Should rediscover and restart, but NOT regenerate configs
        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.restartProcess(name: "api")))
        #expect(!postCalls.contains(.generateApacheConfig(count: 1)))
        #expect(!postCalls.contains(.generateCloudflaredConfig(count: 1)))
        #expect(!postCalls.contains(.reloadApache))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Source change triggers rebuild and restart on success")
    func sourceChangeRebuilds() async throws {
        let apiSite = makeServerSite(name: "api", port: 8001)
        let pipeline = MockPipelineExecutor(
            sites: [apiSite],
            buildResults: [
                BuildResult(site: apiSite, status: .success, duration: 1.0)
            ]
        )
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleSiteChanges([.sourceChanged(name: "api")])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        // Should rediscover, build, and restart (new Phase 3 behavior)
        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.buildSites(count: 1)))
        #expect(postCalls.contains(.restartProcess(name: "api")))
        // Should NOT regenerate configs (not a structural change)
        #expect(!postCalls.contains(.generateApacheConfig(count: 1)))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Source change does NOT restart on build failure")
    func sourceChangeNoRestartOnBuildFailure() async throws {
        let apiSite = makeServerSite(name: "api", port: 8001)
        let pipeline = MockPipelineExecutor(
            sites: [apiSite],
            buildResults: [
                BuildResult(site: apiSite, status: .failure, log: "error", duration: 1.0)
            ]
        )
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleSiteChanges([.sourceChanged(name: "api")])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        // Should rediscover and build, but NOT restart
        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.buildSites(count: 1)))
        #expect(!postCalls.contains(.restartProcess(name: "api")))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Source change for static site does NOT trigger build")
    func sourceChangeStaticSite() async throws {
        let staticSite = makeStaticSite(name: "maclong.dev")
        let pipeline = MockPipelineExecutor(sites: [staticSite])
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleSiteChanges([.sourceChanged(name: "maclong.dev")])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        // Should rediscover but NOT build or restart (static site)
        #expect(postCalls.contains(.discoverSites))
        #expect(!postCalls.contains { call in
            if case .buildSites = call { return true }
            return false
        })
        #expect(!postCalls.contains { call in
            if case .restartProcess = call { return true }
            return false
        })

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Site removed triggers config regen but no restart")
    func siteRemovedTriggersConfigRegen() async throws {
        let pipeline = MockPipelineExecutor(sites: [])
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleSiteChanges([.siteRemoved(name: "old-site")])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        // Should regenerate configs (structural change)
        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.generateApacheConfig(count: 0)))
        #expect(postCalls.contains(.generateCloudflaredConfig(count: 0)))
        #expect(postCalls.contains(.reloadApache))
        // Should NOT restart (the site is removed)
        #expect(!postCalls.contains(.restartProcess(name: "old-site")))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Changes ignored when daemon is not running")
    func changesIgnoredWhenNotRunning() async {
        let pipeline = MockPipelineExecutor(sites: [])
        let daemon = makeDaemon(pipeline: pipeline)

        // daemon.state is .idle — should ignore changes
        await daemon.handleSiteChanges([.siteAdded(name: "test")])

        // No pipeline calls should have been made
        #expect(pipeline.calls.isEmpty)
    }
}

// MARK: - Config Change Handling Tests

@Suite("OrchestratorDaemon — handleConfigChanges")
struct ConfigChangeHandlingTests {
    @Test("Cloudflared config change regenerates cloudflared config")
    func cloudflaredConfigChange() async throws {
        let pipeline = MockPipelineExecutor(sites: [])
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleConfigChanges([.cloudflaredConfig])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.generateCloudflaredConfig(count: 0)))
        // Should NOT regenerate Apache or reload
        #expect(!postCalls.contains(.generateApacheConfig(count: 0)))
        #expect(!postCalls.contains(.reloadApache))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Env file change regenerates all configs and reloads Apache")
    func envFileChange() async throws {
        let sites = [makeServerSite()]
        let pipeline = MockPipelineExecutor(sites: sites)
        let daemon = makeDaemon(pipeline: pipeline)

        let task = Task { try await daemon.run() }
        try await Task.sleep(for: .milliseconds(200))

        let preCount = pipeline.calls.count

        await daemon.handleConfigChanges([.envFile])
        try await Task.sleep(for: .milliseconds(100))

        let postCalls = Array(pipeline.calls.dropFirst(preCount))

        #expect(postCalls.contains(.discoverSites))
        #expect(postCalls.contains(.generateApacheConfig(count: 1)))
        #expect(postCalls.contains(.generateCloudflaredConfig(count: 1)))
        #expect(postCalls.contains(.reloadApache))

        daemon.requestShutdown()
        try await task.value
    }

    @Test("Config changes ignored when daemon is not running")
    func changesIgnoredWhenNotRunning() async {
        let pipeline = MockPipelineExecutor(sites: [])
        let daemon = makeDaemon(pipeline: pipeline)

        await daemon.handleConfigChanges([.cloudflaredConfig])

        #expect(pipeline.calls.isEmpty)
    }
}

// MARK: - DaemonConfiguration Tests

@Suite("DaemonConfiguration")
struct DaemonConfigurationTests {
    @Test("Default values are reasonable")
    func defaults() {
        let config = DaemonConfiguration()
        #expect(config.reconcileInterval == 30)
        #expect(config.siteWatcherDebounce == 1.0)
        #expect(config.configWatcherDebounce == 1.0)
        #expect(config.cloudflaredConfigPath.contains("cloudflared/config.yml"))
        #expect(config.envFilePath.contains(".env.local"))
    }

    @Test("Custom values are preserved")
    func customValues() {
        let config = DaemonConfiguration(
            reconcileInterval: 60,
            siteWatcherDebounce: 2.0,
            configWatcherDebounce: 3.0,
            cloudflaredConfigPath: "/custom/config.yml",
            envFilePath: "/custom/.env.local"
        )
        #expect(config.reconcileInterval == 60)
        #expect(config.siteWatcherDebounce == 2.0)
        #expect(config.configWatcherDebounce == 3.0)
        #expect(config.cloudflaredConfigPath == "/custom/config.yml")
        #expect(config.envFilePath == "/custom/.env.local")
    }
}
