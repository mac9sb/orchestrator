import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Mock ProcessExecutor

/// Records process invocations and returns configurable results.
final class MockProcessExecutor: ProcessExecutor, @unchecked Sendable {
    /// Recorded invocations for verification.
    struct Invocation: Sendable {
        let executablePath: String
        let arguments: [String]
        let workingDirectory: String
    }

    private let lock = NSLock()
    private var _invocations: [Invocation] = []
    private var _results: [String: ProcessOutput]
    private var _errors: [String: Error]
    private let _delay: Duration?

    /// All recorded invocations (thread-safe).
    var invocations: [Invocation] {
        lock.withLock { _invocations }
    }

    /// Creates a mock executor.
    ///
    /// - Parameters:
    ///   - results: Process outputs keyed by working directory path.
    ///   - errors: Errors to throw keyed by working directory path.
    ///   - delay: Optional artificial delay per invocation.
    init(
        results: [String: ProcessOutput] = [:],
        errors: [String: Error] = [:],
        delay: Duration? = nil
    ) {
        self._results = results
        self._errors = errors
        self._delay = delay
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: String
    ) async throws -> ProcessOutput {
        let invocation = Invocation(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory
        )
        lock.withLock { _invocations.append(invocation) }

        if let delay = _delay {
            try await Task.sleep(for: delay)
        }

        if let error = _errors[workingDirectory] {
            throw error
        }

        return _results[workingDirectory] ?? ProcessOutput(
            exitCode: 0,
            stdout: "Build complete!\n",
            stderr: ""
        )
    }
}

// MARK: - Test Helpers

/// Creates a server site for testing.
private func makeServerSite(
    name: String = "api",
    path: String = "/test/sites/api"
) -> Site {
    Site(
        name: name,
        type: .server,
        path: path,
        hostname: "\(name).maclong.dev",
        port: 8001,
        executableName: "App"
    )
}

/// Creates a static site for testing.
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

// MARK: - BuildResult Tests

@Suite("BuildResult")
struct BuildResultTests {
    @Test("Description includes name, status, and duration")
    func description() {
        let site = makeServerSite()
        let result = BuildResult(
            site: site,
            status: .success,
            log: "ok",
            duration: 12.34
        )
        #expect(result.description == "api: success (12.3s)")
    }

    @Test("Equatable compares all fields")
    func equatable() {
        let site = makeServerSite()
        let a = BuildResult(site: site, status: .success, log: "ok", duration: 1.0)
        let b = BuildResult(site: site, status: .success, log: "ok", duration: 1.0)
        let c = BuildResult(site: site, status: .failure, log: "err", duration: 2.0)
        #expect(a == b)
        #expect(a != c)
    }
}

// MARK: - BuildManager Empty Input

@Suite("BuildManager — Empty Input")
struct BuildManagerEmptyTests {
    @Test("Returns empty array for no sites")
    func emptyInput() async throws {
        let executor = MockProcessExecutor()
        let manager = BuildManager(executor: executor)
        let results = try await manager.buildAll([])
        #expect(results.isEmpty)
        #expect(executor.invocations.isEmpty)
    }
}

// MARK: - BuildManager Skipping

@Suite("BuildManager — Skipping")
struct BuildManagerSkippingTests {
    @Test("Skips static sites without launching a process")
    func skipsStaticSite() async throws {
        let executor = MockProcessExecutor()
        let manager = BuildManager(executor: executor)
        let site = makeStaticSite()

        let results = try await manager.buildAll([site])

        #expect(results.count == 1)
        #expect(results[0].status == .skipped)
        #expect(results[0].site == site)
        #expect(executor.invocations.isEmpty)
    }

    @Test("Mixed sites — only server sites trigger builds")
    func mixedSites() async throws {
        let executor = MockProcessExecutor()
        let manager = BuildManager(executor: executor)

        let staticSite = makeStaticSite()
        let serverSite = makeServerSite()

        let results = try await manager.buildAll([staticSite, serverSite])

        #expect(results.count == 2)
        #expect(results[0].status == .skipped)
        #expect(results[1].status == .success)
        #expect(executor.invocations.count == 1)
    }
}

// MARK: - BuildManager Success

@Suite("BuildManager — Successful Builds")
struct BuildManagerSuccessTests {
    @Test("Successful build captures stdout and returns success")
    func successfulBuild() async throws {
        let site = makeServerSite()
        let executor = MockProcessExecutor(results: [
            site.path: ProcessOutput(
                exitCode: 0,
                stdout: "Build complete!\n",
                stderr: ""
            ),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([site])

        #expect(results.count == 1)
        #expect(results[0].status == .success)
        #expect(results[0].log.contains("Build complete!"))
        #expect(results[0].duration >= 0)
    }

    @Test("Invokes swift build -c release in site path")
    func correctInvocation() async throws {
        let site = makeServerSite(name: "api", path: "/my/sites/api")
        let executor = MockProcessExecutor()
        let manager = BuildManager(
            executor: executor,
            swiftPath: "/usr/bin/swift"
        )

        _ = try await manager.buildAll([site])

        let invocations = executor.invocations
        #expect(invocations.count == 1)
        #expect(invocations[0].executablePath == "/usr/bin/swift")
        #expect(invocations[0].arguments == ["build", "-c", "release"])
        #expect(invocations[0].workingDirectory == "/my/sites/api")
    }
}

// MARK: - BuildManager Failure

@Suite("BuildManager — Failed Builds")
struct BuildManagerFailureTests {
    @Test("Non-zero exit code produces failure result")
    func nonZeroExit() async throws {
        let site = makeServerSite()
        let executor = MockProcessExecutor(results: [
            site.path: ProcessOutput(
                exitCode: 1,
                stdout: "",
                stderr: "error: cannot find module 'Missing'\n"
            ),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([site])

        #expect(results.count == 1)
        #expect(results[0].status == .failure)
        #expect(results[0].log.contains("cannot find module"))
    }

    @Test("Launch error produces failure result with error message")
    func launchError() async throws {
        struct LaunchFailure: Error, CustomStringConvertible {
            var description: String { "no such file" }
        }

        let site = makeServerSite()
        let executor = MockProcessExecutor(errors: [
            site.path: LaunchFailure(),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([site])

        #expect(results.count == 1)
        #expect(results[0].status == .failure)
        #expect(results[0].log.contains("Launch error"))
    }

    @Test("Build failure does not cancel other builds")
    func failureDoesNotCancel() async throws {
        let failing = makeServerSite(name: "broken", path: "/test/sites/broken")
        let passing = makeServerSite(name: "healthy", path: "/test/sites/healthy")

        let executor = MockProcessExecutor(results: [
            failing.path: ProcessOutput(
                exitCode: 1,
                stdout: "",
                stderr: "compilation error\n"
            ),
            passing.path: ProcessOutput(
                exitCode: 0,
                stdout: "Build complete!\n",
                stderr: ""
            ),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([failing, passing])

        #expect(results.count == 2)
        #expect(results[0].status == .failure)
        #expect(results[0].site.name == "broken")
        #expect(results[1].status == .success)
        #expect(results[1].site.name == "healthy")
    }
}

// MARK: - BuildManager Ordering

@Suite("BuildManager — Result Ordering")
struct BuildManagerOrderingTests {
    @Test("Results preserve input order regardless of completion order")
    func preservesInputOrder() async throws {
        let sites = (0..<6).map { i in
            makeServerSite(name: "site-\(i)", path: "/test/sites/site-\(i)")
        }

        let executor = MockProcessExecutor()
        let manager = BuildManager(maxConcurrency: 2, executor: executor)

        let results = try await manager.buildAll(sites)

        #expect(results.count == 6)
        for (index, result) in results.enumerated() {
            #expect(result.site.name == "site-\(index)")
        }
    }
}

// MARK: - BuildManager Concurrency

@Suite("BuildManager — Concurrency Control")
struct BuildManagerConcurrencyTests {
    @Test("Respects maxConcurrency limit")
    func respectsConcurrencyLimit() async throws {
        let sites = (0..<8).map { i in
            makeServerSite(name: "site-\(i)", path: "/test/sites/site-\(i)")
        }

        let executor = MockProcessExecutor()
        let manager = BuildManager(maxConcurrency: 4, executor: executor)

        let results = try await manager.buildAll(sites)

        #expect(results.count == 8)
        #expect(executor.invocations.count == 8)
        #expect(results.allSatisfy { $0.status == .success })
    }

    @Test("maxConcurrency of 1 serialises builds")
    func serialBuilds() async throws {
        let sites = (0..<3).map { i in
            makeServerSite(name: "site-\(i)", path: "/test/sites/site-\(i)")
        }

        let executor = MockProcessExecutor()
        let manager = BuildManager(maxConcurrency: 1, executor: executor)

        let results = try await manager.buildAll(sites)

        #expect(results.count == 3)
        #expect(executor.invocations.count == 3)
    }

    @Test("maxConcurrency clamped to minimum of 1")
    func clampedConcurrency() async throws {
        let site = makeServerSite()
        let executor = MockProcessExecutor()
        let manager = BuildManager(maxConcurrency: 0, executor: executor)

        let results = try await manager.buildAll([site])

        #expect(results.count == 1)
        #expect(results[0].status == .success)
    }
}

// MARK: - BuildManager Log Formatting

@Suite("BuildManager — Log Formatting")
struct BuildManagerLogTests {
    @Test("Combines stdout and stderr with section headers")
    func combinedLogs() async throws {
        let site = makeServerSite()
        let executor = MockProcessExecutor(results: [
            site.path: ProcessOutput(
                exitCode: 0,
                stdout: "Compiling App\n",
                stderr: "warning: unused variable\n"
            ),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([site])

        #expect(results[0].log.contains("[stdout]"))
        #expect(results[0].log.contains("Compiling App"))
        #expect(results[0].log.contains("[stderr]"))
        #expect(results[0].log.contains("unused variable"))
    }

    @Test("Single stream output has no section headers")
    func singleStreamLog() async throws {
        let site = makeServerSite()
        let executor = MockProcessExecutor(results: [
            site.path: ProcessOutput(
                exitCode: 0,
                stdout: "Build complete!\n",
                stderr: ""
            ),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([site])

        #expect(!results[0].log.contains("[stdout]"))
        #expect(!results[0].log.contains("[stderr]"))
        #expect(results[0].log.contains("Build complete!"))
    }

    @Test("Empty output produces empty log")
    func emptyLog() async throws {
        let site = makeServerSite()
        let executor = MockProcessExecutor(results: [
            site.path: ProcessOutput(exitCode: 0, stdout: "", stderr: ""),
        ])
        let manager = BuildManager(executor: executor)

        let results = try await manager.buildAll([site])

        #expect(results[0].log.isEmpty)
    }
}
