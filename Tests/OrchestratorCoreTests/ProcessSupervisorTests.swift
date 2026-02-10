import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Mock ProcessHandle

/// A controllable process handle for testing.
final class MockProcessHandle: ProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRunning: Bool
    private var _terminationStatus: Int32?
    let processIdentifier: Int32
    private var _terminateCount = 0
    private var _forceTerminateCount = 0

    /// Number of times `terminate()` was called.
    var terminateCount: Int {
        lock.withLock { _terminateCount }
    }

    /// Number of times `forceTerminate()` was called.
    var forceTerminateCount: Int {
        lock.withLock { _forceTerminateCount }
    }

    init(pid: Int32 = 1000, isRunning: Bool = true) {
        self.processIdentifier = pid
        self._isRunning = isRunning
        self._terminationStatus = isRunning ? nil : 0
    }

    var isRunning: Bool {
        lock.withLock { _isRunning }
    }

    var terminationStatus: Int32? {
        lock.withLock { _terminationStatus }
    }

    func terminate() {
        lock.withLock {
            _terminateCount += 1
            _isRunning = false
            _terminationStatus = 0
        }
    }

    func forceTerminate() {
        lock.withLock {
            _forceTerminateCount += 1
            _isRunning = false
            _terminationStatus = 9
        }
    }

    /// Simulate a crash (process dies with non-zero exit).
    func simulateCrash(exitCode: Int32 = 1) {
        lock.withLock {
            _isRunning = false
            _terminationStatus = exitCode
        }
    }
}

// MARK: - Mock ProcessLauncher

/// Records launch invocations and returns configurable handles.
final class MockProcessLauncher: ProcessLauncher, @unchecked Sendable {
    /// Recorded launch invocations.
    struct Invocation: Sendable {
        let executablePath: String
        let arguments: [String]
        let workingDirectory: String
        let environment: [String: String]
    }

    private let lock = NSLock()
    private var _invocations: [Invocation] = []
    private var _nextPid: Int32
    private var _handles: [MockProcessHandle] = []
    private var _launchError: (any Error)?

    /// All recorded invocations (thread-safe).
    var invocations: [Invocation] {
        lock.withLock { _invocations }
    }

    /// All handles returned by launches (thread-safe).
    var handles: [MockProcessHandle] {
        lock.withLock { _handles }
    }

    /// Creates a mock launcher.
    ///
    /// - Parameters:
    ///   - startPid: The PID to assign to the first launched process.
    ///   - launchError: If set, all launches throw this error.
    init(startPid: Int32 = 1000, launchError: (any Error)? = nil) {
        self._nextPid = startPid
        self._launchError = launchError
    }

    /// Set an error to throw on next launch.
    func setLaunchError(_ error: (any Error)?) {
        lock.withLock { _launchError = error }
    }

    func launch(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]
    ) throws -> ProcessHandle {
        let invocation = Invocation(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
        return try lock.withLock {
            _invocations.append(invocation)

            if let error = _launchError {
                throw error
            }

            let handle = MockProcessHandle(pid: _nextPid, isRunning: true)
            _nextPid += 1
            _handles.append(handle)
            return handle
        }
    }
}

// MARK: - Mock FileSystem (reused from SiteDiscoveryTests)

/// In-memory filesystem for testing without disk access.
private struct TestFileSystem: FileSystem, @unchecked Sendable {
    var directories: Set<String>
    var files: Set<String>
    var fileContents: [String: String]

    init(
        directories: Set<String> = [],
        files: Set<String> = [],
        fileContents: [String: String] = [:]
    ) {
        self.directories = directories
        self.files = files
        self.fileContents = fileContents
    }

    func contentsOfDirectory(atPath path: String) throws -> [String] {
        guard directories.contains(path) else {
            throw SiteDiscoveryError.unreadableSitesDirectory(path)
        }

        var children: Set<String> = []
        let prefix = path.hasSuffix("/") ? path : path + "/"

        for dir in directories {
            guard dir.hasPrefix(prefix) else { continue }
            let remainder = String(dir.dropFirst(prefix.count))
            if let firstComponent = remainder.split(separator: "/").first {
                children.insert(String(firstComponent))
            }
        }

        for file in files {
            guard file.hasPrefix(prefix) else { continue }
            let remainder = String(file.dropFirst(prefix.count))
            if !remainder.contains("/") && !remainder.isEmpty {
                children.insert(remainder)
            }
        }

        return Array(children).sorted()
    }

    func directoryExists(atPath path: String) -> Bool {
        directories.contains(path)
    }

    func fileExists(atPath path: String) -> Bool {
        files.contains(path)
    }

    func readFile(atPath path: String) throws -> String {
        guard let contents = fileContents[path] else {
            throw SiteDiscoveryError.unreadableFile(path)
        }
        return contents
    }
}

// MARK: - Test Helpers

/// Creates a server site for supervision testing.
private func makeServerSite(
    name: String = "api",
    path: String = "/test/sites/api",
    port: Int = 8001,
    executableName: String = "App"
) -> Site {
    Site(
        name: name,
        type: .server,
        path: path,
        hostname: "\(name).maclong.dev",
        port: port,
        executableName: executableName
    )
}

/// Creates a static site for supervision testing.
private func makeStaticSite(
    name: String = "maclong.dev",
    path: String = "/test/sites/maclong.dev"
) -> Site {
    Site(
        name: name,
        type: .static,
        path: path,
        hostname: name,
        port: nil,
        executableName: "Portfolio"
    )
}

/// Creates a filesystem with a release binary for the given site.
private func makeFileSystemWithBinary(
    sitePath: String = "/test/sites/api",
    executableName: String = "App"
) -> TestFileSystem {
    TestFileSystem(
        directories: [
            sitePath,
            "\(sitePath)/.build",
            "\(sitePath)/.build/release",
        ],
        files: [
            "\(sitePath)/.build/release/\(executableName)",
        ]
    )
}

/// Creates a filesystem with binaries for multiple sites.
private func makeFileSystemWithBinaries(
    _ sites: [(path: String, exec: String)]
) -> TestFileSystem {
    var directories: Set<String> = []
    var files: Set<String> = []

    for (path, exec) in sites {
        directories.insert(path)
        directories.insert("\(path)/.build")
        directories.insert("\(path)/.build/release")
        files.insert("\(path)/.build/release/\(exec)")
    }

    return TestFileSystem(directories: directories, files: files)
}

// MARK: - ProcessStatus Tests

@Suite("ProcessStatus")
struct ProcessStatusTests {
    @Test("Raw values match expected strings")
    func rawValues() {
        #expect(ProcessStatus.running.rawValue == "running")
        #expect(ProcessStatus.stopped.rawValue == "stopped")
        #expect(ProcessStatus.crashed.rawValue == "crashed")
    }

    @Test("Equatable works correctly")
    func equatable() {
        #expect(ProcessStatus.running == ProcessStatus.running)
        #expect(ProcessStatus.running != ProcessStatus.stopped)
        #expect(ProcessStatus.crashed != ProcessStatus.running)
    }
}

// MARK: - SupervisorError Tests

@Suite("SupervisorError")
struct SupervisorErrorTests {
    @Test("notAServerSite includes site name")
    func notAServerSite() {
        let error = SupervisorError.notAServerSite(siteName: "maclong.dev")
        #expect(error.description.contains("maclong.dev"))
        #expect(error.description.contains("not a server"))
    }

    @Test("missingExecutable includes site name")
    func missingExecutable() {
        let error = SupervisorError.missingExecutable(siteName: "api")
        #expect(error.description.contains("api"))
        #expect(error.description.contains("no executable"))
    }

    @Test("missingPort includes site name")
    func missingPort() {
        let error = SupervisorError.missingPort(siteName: "api")
        #expect(error.description.contains("api"))
        #expect(error.description.contains("no port"))
    }

    @Test("binaryNotFound includes site name and path")
    func binaryNotFound() {
        let error = SupervisorError.binaryNotFound(
            siteName: "api",
            path: "/test/.build/release/App"
        )
        #expect(error.description.contains("api"))
        #expect(error.description.contains("/test/.build/release/App"))
    }

    @Test("launchFailed includes site name")
    func launchFailed() {
        struct Inner: Error {}
        let error = SupervisorError.launchFailed(siteName: "api", underlying: Inner())
        #expect(error.description.contains("api"))
        #expect(error.description.contains("Failed to launch"))
    }
}

// MARK: - StartAll Tests

@Suite("ProcessSupervisor — startAll")
struct StartAllTests {
    @Test("Returns empty array for no sites")
    func emptyInput() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let started = await supervisor.startAll([])

        #expect(started.isEmpty)
        #expect(launcher.invocations.isEmpty)
    }

    @Test("Skips static sites")
    func skipsStaticSites() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeStaticSite()

        let started = await supervisor.startAll([site])

        #expect(started.isEmpty)
        #expect(launcher.invocations.isEmpty)
    }

    @Test("Launches server site with correct arguments")
    func launchesServerSite() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        let started = await supervisor.startAll([site])

        #expect(started == ["api"])
        #expect(launcher.invocations.count == 1)

        let invocation = launcher.invocations[0]
        #expect(invocation.executablePath == "/test/sites/api/.build/release/App")
        #expect(invocation.arguments == ["--port", "8001"])
        #expect(invocation.workingDirectory == "/test/sites/api")
        #expect(invocation.environment["PORT"] == "8001")
    }

    @Test("Launches multiple server sites")
    func multipleServers() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinaries([
            (path: "/test/sites/api", exec: "App"),
            (path: "/test/sites/dashboard", exec: "App"),
        ])
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let sites = [
            makeServerSite(name: "api", path: "/test/sites/api", port: 8001),
            makeServerSite(name: "dashboard", path: "/test/sites/dashboard", port: 8002),
        ]

        let started = await supervisor.startAll(sites)

        #expect(started.count == 2)
        #expect(started.contains("api"))
        #expect(started.contains("dashboard"))
        #expect(launcher.invocations.count == 2)
    }

    @Test("Mixed sites — only server sites are started")
    func mixedSites() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let sites = [
            makeStaticSite(),
            makeServerSite(),
        ]

        let started = await supervisor.startAll(sites)

        #expect(started == ["api"])
        #expect(launcher.invocations.count == 1)
    }

    @Test("Continues starting other sites when one fails")
    func continuesOnFailure() async {
        let launcher = MockProcessLauncher()
        // Only provide binary for dashboard, not api
        let fs = makeFileSystemWithBinary(
            sitePath: "/test/sites/dashboard",
            executableName: "App"
        )
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let sites = [
            makeServerSite(name: "api", path: "/test/sites/api", port: 8001),
            makeServerSite(name: "dashboard", path: "/test/sites/dashboard", port: 8002),
        ]

        let started = await supervisor.startAll(sites)

        #expect(started == ["dashboard"])
        #expect(launcher.invocations.count == 1)
    }

    @Test("Resolves binary from target-triple layout")
    func tripleLayout() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem(
            directories: [
                "/test/sites/api",
                "/test/sites/api/.build",
                "/test/sites/api/.build/arm64-apple-macosx",
                "/test/sites/api/.build/arm64-apple-macosx/release",
            ],
            files: [
                "/test/sites/api/.build/arm64-apple-macosx/release/App",
            ]
        )
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        let started = await supervisor.startAll([site])

        #expect(started == ["api"])
        let invocation = launcher.invocations[0]
        #expect(invocation.executablePath ==
            "/test/sites/api/.build/arm64-apple-macosx/release/App")
    }
}

// MARK: - Status Tests

@Suite("ProcessSupervisor — status")
struct StatusTests {
    @Test("Unknown site returns stopped")
    func unknownSite() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        let status = await supervisor.status(for: site)

        #expect(status == .stopped)
    }

    @Test("Running process returns running")
    func runningProcess() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await supervisor.startAll([site])
        let status = await supervisor.status(for: site)

        #expect(status == .running)
    }

    @Test("Crashed process returns crashed")
    func crashedProcess() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await supervisor.startAll([site])

        // Simulate crash
        let handle = launcher.handles[0]
        handle.simulateCrash()

        let status = await supervisor.status(for: site)

        #expect(status == .crashed)
    }

    @Test("allStatuses returns all managed sites")
    func allStatuses() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinaries([
            (path: "/test/sites/api", exec: "App"),
            (path: "/test/sites/dashboard", exec: "App"),
        ])
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let sites = [
            makeServerSite(name: "api", path: "/test/sites/api", port: 8001),
            makeServerSite(name: "dashboard", path: "/test/sites/dashboard", port: 8002),
        ]

        await supervisor.startAll(sites)

        // Crash one
        launcher.handles[1].simulateCrash()

        let statuses = await supervisor.allStatuses()

        #expect(statuses["api"] == .running)
        #expect(statuses["dashboard"] == .crashed)
    }
}

// MARK: - Restart Tests

@Suite("ProcessSupervisor — restart")
struct RestartTests {
    @Test("Restart stops old process and launches new one")
    func restartStopsAndRelaunches() async throws {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await supervisor.startAll([site])
        let firstHandle = launcher.handles[0]
        #expect(firstHandle.isRunning)

        try await supervisor.restart(site)

        // First process should have been terminated
        #expect(firstHandle.terminateCount >= 1)
        // A new process should have been launched
        #expect(launcher.invocations.count == 2)
        #expect(launcher.handles.count == 2)

        let status = await supervisor.status(for: site)
        #expect(status == .running)
    }

    @Test("Restart clears crashed state")
    func restartClearsCrashedState() async throws {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(
            launcher: launcher,
            fileSystem: fs,
            maxCrashCount: 1
        )
        let site = makeServerSite()

        await supervisor.startAll([site])
        launcher.handles[0].simulateCrash()

        // Reconcile should mark as crashed (exceeds maxCrashCount of 1)
        _ = await supervisor.reconcile()
        let crashedStatus = await supervisor.status(for: site)
        #expect(crashedStatus == .crashed)

        // Manual restart should clear crashed state
        try await supervisor.restart(site)
        let restoredStatus = await supervisor.status(for: site)
        #expect(restoredStatus == .running)
    }

    @Test("Restart throws for static site")
    func restartStaticSiteThrows() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeStaticSite()

        await #expect(throws: SupervisorError.self) {
            try await supervisor.restart(site)
        }
    }

    @Test("Restart throws when binary is missing")
    func restartMissingBinaryThrows() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()  // No binaries
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await #expect(throws: SupervisorError.self) {
            try await supervisor.restart(site)
        }
    }

    @Test("Restart throws when port is missing")
    func restartMissingPortThrows() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = Site(
            name: "api",
            type: .server,
            path: "/test/sites/api",
            hostname: "api.maclong.dev",
            port: nil,
            executableName: "App"
        )

        await #expect(throws: SupervisorError.self) {
            try await supervisor.restart(site)
        }
    }

    @Test("Restart throws when executable name is missing")
    func restartMissingExecThrows() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = Site(
            name: "api",
            type: .server,
            path: "/test/sites/api",
            hostname: "api.maclong.dev",
            port: 8001,
            executableName: nil
        )

        await #expect(throws: SupervisorError.self) {
            try await supervisor.restart(site)
        }
    }
}

// MARK: - StopAll Tests

@Suite("ProcessSupervisor — stopAll")
struct StopAllTests {
    @Test("stopAll terminates all running processes")
    func stopsAll() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinaries([
            (path: "/test/sites/api", exec: "App"),
            (path: "/test/sites/dashboard", exec: "App"),
        ])
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let sites = [
            makeServerSite(name: "api", path: "/test/sites/api", port: 8001),
            makeServerSite(name: "dashboard", path: "/test/sites/dashboard", port: 8002),
        ]

        await supervisor.startAll(sites)
        #expect(launcher.handles.count == 2)

        await supervisor.stopAll()

        // Both handles should have been terminated
        #expect(launcher.handles[0].terminateCount >= 1)
        #expect(launcher.handles[1].terminateCount >= 1)

        // All statuses should be stopped
        let statuses = await supervisor.allStatuses()
        #expect(statuses.isEmpty)
    }

    @Test("stopAll on empty supervisor is a no-op")
    func emptyStopAll() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        await supervisor.stopAll()

        #expect(launcher.invocations.isEmpty)
    }
}

// MARK: - Reconcile Tests

@Suite("ProcessSupervisor — reconcile")
struct ReconcileTests {
    @Test("Running processes are left alone")
    func runningUntouched() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await supervisor.startAll([site])
        let restarted = await supervisor.reconcile()

        #expect(restarted.isEmpty)
        #expect(launcher.invocations.count == 1)  // Only the initial launch
    }

    @Test("Crashed process is auto-restarted")
    func autoRestart() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await supervisor.startAll([site])
        launcher.handles[0].simulateCrash()

        let restarted = await supervisor.reconcile()

        #expect(restarted == ["api"])
        #expect(launcher.invocations.count == 2)  // Initial + restart
        let status = await supervisor.status(for: site)
        #expect(status == .running)
    }

    @Test("Crash loop detection stops auto-restart after maxCrashCount")
    func crashLoopDetection() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(
            launcher: launcher,
            fileSystem: fs,
            maxCrashCount: 3,
            minUptimeSeconds: 999  // Everything counts as a quick crash
        )
        let site = makeServerSite()

        await supervisor.startAll([site])

        // Crash 1
        launcher.handles[0].simulateCrash()
        _ = await supervisor.reconcile()
        #expect(await supervisor.status(for: site) == .running)

        // Crash 2
        launcher.handles[1].simulateCrash()
        _ = await supervisor.reconcile()
        #expect(await supervisor.status(for: site) == .running)

        // Crash 3 — should hit maxCrashCount and give up
        launcher.handles[2].simulateCrash()
        let restarted = await supervisor.reconcile()
        #expect(restarted.isEmpty)
        #expect(await supervisor.status(for: site) == .crashed)

        // No more launch attempts
        #expect(launcher.invocations.count == 3)  // Initial + 2 restarts
    }

    @Test("Multiple crashed processes are all restarted")
    func multipleRestarts() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinaries([
            (path: "/test/sites/api", exec: "App"),
            (path: "/test/sites/dashboard", exec: "App"),
        ])
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)

        let sites = [
            makeServerSite(name: "api", path: "/test/sites/api", port: 8001),
            makeServerSite(name: "dashboard", path: "/test/sites/dashboard", port: 8002),
        ]

        await supervisor.startAll(sites)

        // Crash both
        launcher.handles[0].simulateCrash()
        launcher.handles[1].simulateCrash()

        let restarted = await supervisor.reconcile()

        #expect(restarted.count == 2)
        #expect(restarted.contains("api"))
        #expect(restarted.contains("dashboard"))
    }

    @Test("Launch failure during auto-restart marks site as crashed")
    func autoRestartLaunchFailure() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        await supervisor.startAll([site])
        launcher.handles[0].simulateCrash()

        // Make the next launch fail
        struct LaunchFailure: Error {}
        launcher.setLaunchError(LaunchFailure())

        let restarted = await supervisor.reconcile()

        #expect(restarted.isEmpty)
        #expect(await supervisor.status(for: site) == .crashed)
    }
}

// MARK: - Crash Count Reset Tests

@Suite("ProcessSupervisor — crash count management")
struct CrashCountTests {
    @Test("Crash count tracked per site in managed process")
    func crashCountIncremented() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(
            launcher: launcher,
            fileSystem: fs,
            maxCrashCount: 5,
            minUptimeSeconds: 999  // Quick crashes always increment
        )
        let site = makeServerSite()

        await supervisor.startAll([site])
        launcher.handles[0].simulateCrash()
        _ = await supervisor.reconcile()

        // After first crash and restart, crash count should be 1
        let managed = await supervisor.managedProcess(for: "api")
        #expect(managed?.crashCount == 1)
    }

    @Test("Manual restart resets crash count to zero")
    func manualRestartResetsCount() async throws {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(
            launcher: launcher,
            fileSystem: fs,
            maxCrashCount: 5,
            minUptimeSeconds: 999
        )
        let site = makeServerSite()

        await supervisor.startAll([site])
        launcher.handles[0].simulateCrash()
        _ = await supervisor.reconcile()

        // crash count should be 1
        let beforeRestart = await supervisor.managedProcess(for: "api")
        #expect(beforeRestart?.crashCount == 1)

        // Manual restart resets
        try await supervisor.restart(site)
        let afterRestart = await supervisor.managedProcess(for: "api")
        #expect(afterRestart?.crashCount == 0)
    }

    @Test("Sufficient uptime resets crash count")
    func uptimeResetsCrashCount() async throws {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(
            launcher: launcher,
            fileSystem: fs,
            maxCrashCount: 5,
            minUptimeSeconds: 1
        )
        let site = makeServerSite()

        // Initial launch
        await supervisor.startAll([site])

        // First crash (quick) -> count = 1
        launcher.handles[0].simulateCrash()
        _ = await supervisor.reconcile()
        let afterFirstCrash = await supervisor.managedProcess(for: "api")
        #expect(afterFirstCrash?.crashCount == 1)

        // Wait for longer than minUptimeSeconds
        try await Task.sleep(for: .seconds(2))

        // Second crash (after long uptime) -> count should be reset to 1
        launcher.handles[1].simulateCrash()
        _ = await supervisor.reconcile()
        let afterSecondCrash = await supervisor.managedProcess(for: "api")
        #expect(afterSecondCrash?.crashCount == 1)
    }
}

// MARK: - Validation Tests

@Suite("ProcessSupervisor — input validation")
struct ValidationTests {
    @Test("Starting a site with no executable name fails gracefully")
    func noExecutable() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = Site(
            name: "api",
            type: .server,
            path: "/test/sites/api",
            hostname: "api.maclong.dev",
            port: 8001,
            executableName: nil
        )

        let started = await supervisor.startAll([site])

        #expect(started.isEmpty)
        #expect(launcher.invocations.isEmpty)
    }

    @Test("Starting a site with no port fails gracefully")
    func noPort() async {
        let launcher = MockProcessLauncher()
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = Site(
            name: "api",
            type: .server,
            path: "/test/sites/api",
            hostname: "api.maclong.dev",
            port: nil,
            executableName: "App"
        )

        let started = await supervisor.startAll([site])

        #expect(started.isEmpty)
        #expect(launcher.invocations.isEmpty)
    }

    @Test("Starting a site with missing binary fails gracefully")
    func missingBinary() async {
        let launcher = MockProcessLauncher()
        let fs = TestFileSystem()  // No files at all
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        let started = await supervisor.startAll([site])

        #expect(started.isEmpty)
        #expect(launcher.invocations.isEmpty)
    }

    @Test("Launch error is caught and site is skipped")
    func launchError() async {
        struct LaunchFailure: Error {}
        let launcher = MockProcessLauncher(launchError: LaunchFailure())
        let fs = makeFileSystemWithBinary()
        let supervisor = ProcessSupervisor(launcher: launcher, fileSystem: fs)
        let site = makeServerSite()

        let started = await supervisor.startAll([site])

        #expect(started.isEmpty)
    }
}
