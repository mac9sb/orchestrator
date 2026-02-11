import Foundation
import Logging
import Testing

@testable import OrchestratorCore

// MARK: - Configuration Tests

@Suite("Configuration")
struct ConfigurationTests {
    @Test("init stores provided paths")
    func initStoresValues() {
        let config = Configuration(
            sitesRoot: "/tmp/sites",
            toolingRoot: "/tmp/tooling",
            stateDatabase: "/tmp/state.db",
            logDirectory: "/tmp/logs",
            primaryDomain: "example.com"
        )

        #expect(config.sitesRoot == "/tmp/sites")
        #expect(config.toolingRoot == "/tmp/tooling")
        #expect(config.stateDatabase == "/tmp/state.db")
        #expect(config.logDirectory == "/tmp/logs")
        #expect(config.primaryDomain == "example.com")
    }

    @Test("ConfigurationError descriptions include context")
    func configurationErrorDescriptions() {
        let missingDir = ConfigurationError.missingDirectory("/missing/dir")
        #expect(missingDir.description.contains("/missing/dir"))

        let missingFile = ConfigurationError.missingFile("/missing/file")
        #expect(missingFile.description.contains("/missing/file"))

        let missingDomain = ConfigurationError.missingPrimaryDomain("/config.yml")
        #expect(missingDomain.description.contains("/config.yml"))
    }
}

// MARK: - DatabasePortAssigner Tests

@Suite("DatabasePortAssigner")
struct DatabasePortAssignerTests {
    private func makeTemporaryDatabasePath() -> String {
        let tempDir = FileManager.default.temporaryDirectory
        let fileName = "orchestrator-db-\(UUID().uuidString).sqlite"
        return tempDir.appendingPathComponent(fileName).path
    }

    @Test("assignPort forwards to database")
    func assignPortForwards() throws {
        let db = try Database(path: makeTemporaryDatabasePath())
        let assigner = DatabasePortAssigner(database: db)

        let port = try assigner.assignPort(for: "api")
        let stored = try db.getPort(for: "api")

        #expect(stored == port)
    }
}

// MARK: - DefaultPipelineExecutor Tests

private final class PipelineProcessExecutorMock: ProcessExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var captured: (executable: String, arguments: [String], workingDirectory: String)?
    private let output: ProcessOutput

    init(output: ProcessOutput) {
        self.output = output
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: String
    ) async throws -> ProcessOutput {
        lock.withLock {
            captured = (executablePath, arguments, workingDirectory)
        }
        return output
    }
}

@Suite("DefaultPipelineExecutor")
struct DefaultPipelineExecutorTests {
    private func makeConfig() -> Configuration {
        Configuration(
            sitesRoot: "/tmp/sites",
            toolingRoot: "/tmp/tooling",
            stateDatabase: "/tmp/state.db",
            logDirectory: "/tmp/logs",
            primaryDomain: "example.com"
        )
    }

    @Test("reloadApache throws on non-zero exit")
    func reloadApacheFailure() async {
        let executor = PipelineProcessExecutorMock(
            output: ProcessOutput(exitCode: 1, stdout: "", stderr: "boom")
        )

        let pipeline = DefaultPipelineExecutor(
            configuration: makeConfig(),
            processExecutor: executor
        )

        await #expect(throws: PipelineError.self) {
            try await pipeline.reloadApache()
        }
    }

    @Test("reloadApache invokes apachectl graceful")
    func reloadApacheInvocation() async throws {
        let executor = PipelineProcessExecutorMock(
            output: ProcessOutput(exitCode: 0, stdout: "ok", stderr: "")
        )

        let pipeline = DefaultPipelineExecutor(
            configuration: makeConfig(),
            processExecutor: executor
        )

        try await pipeline.reloadApache()

        let captured = executor.captured
        #expect(captured != nil)
        #expect(captured?.executable == "/usr/sbin/apachectl")
        #expect(captured?.arguments == ["graceful"])
        #expect(captured?.workingDirectory == "/")
    }
}

// MARK: - FileLogHandler Tests

@Suite("FileLogHandler")
struct FileLogHandlerTests {
    @Test("formatMessage includes metadata and label")
    func formatMessageIncludesMetadata() {
        let message = FileLogHandler.formatMessage(
            timestamp: "2026-02-11T00:00:00Z",
            level: .info,
            label: "com.mac9sb.test",
            message: "hello",
            metadata: ["env": "test"],
            source: "unit"
        )

        #expect(message.contains("[2026-02-11T00:00:00Z]"))
        #expect(message.contains("[info]"))
        #expect(message.contains("[unit]"))
        #expect(message.contains("com.mac9sb.test: hello"))
        #expect(message.contains("env=test"))
    }

    @Test("log writes to daily file")
    func logWritesToFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orchestrator-logs-\(UUID().uuidString)")
            .path

        let handler = FileLogHandler(logDirectory: tempDir, label: "com.mac9sb.test")
        handler.log(
            level: .info,
            message: "started",
            metadata: ["site": "api"],
            source: "unit",
            file: #file,
            function: #function,
            line: #line
        )

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dateString = formatter.string(from: Date())
        let logPath = "\(tempDir)/orchestrator-\(dateString).log"

        let contents = try String(contentsOfFile: logPath, encoding: .utf8)
        #expect(contents.contains("started"))
        #expect(contents.contains("site=api"))
    }
}

// MARK: - SafetyValidator Tests

@Suite("SafetyValidator")
struct SafetyValidatorTests {
    private func makeConfig(withRoot root: String) -> Configuration {
        Configuration(
            sitesRoot: "\(root)/sites",
            toolingRoot: "\(root)/tooling",
            stateDatabase: "\(root)/state.db",
            logDirectory: "\(root)/logs",
            primaryDomain: "example.com"
        )
    }

    @Test("validateSiteForBuild reports missing path")
    func validateSiteForBuildMissingPath() {
        let config = makeConfig(withRoot: "/tmp")
        let validator = SafetyValidator(configuration: config)
        let site = Site(name: "api", type: .server, path: "/tmp/missing", hostname: "api.example.com")

        let error = validator.validateSiteForBuild(site)
        #expect(error?.description.contains("/tmp/missing") == true)
    }

    @Test("validateSiteForBuild requires Package.swift for servers")
    func validateSiteForBuildMissingPackage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orchestrator-site-\(UUID().uuidString)")
            .path
        let sitePath = "\(root)/site"
        try FileManager.default.createDirectory(atPath: sitePath, withIntermediateDirectories: true)

        let config = makeConfig(withRoot: root)
        let validator = SafetyValidator(configuration: config)
        let site = Site(name: "api", type: .server, path: sitePath, hostname: "api.example.com")

        let error = validator.validateSiteForBuild(site)
        #expect(error?.description.contains("Package.swift") == true)
    }

    @Test("validateSiteForStart rejects non-server sites")
    func validateSiteForStartNotServer() {
        let config = makeConfig(withRoot: "/tmp")
        let validator = SafetyValidator(configuration: config)
        let site = Site(name: "static", type: .static, path: "/tmp/static", hostname: "static.example.com")

        let error = validator.validateSiteForStart(site)
        #expect(error?.description.contains("not a server site") == true)
    }

    @Test("validateSiteForStart requires port")
    func validateSiteForStartMissingPort() {
        let config = makeConfig(withRoot: "/tmp")
        let validator = SafetyValidator(configuration: config)
        let site = Site(name: "api", type: .server, path: "/tmp/api", hostname: "api.example.com")

        let error = validator.validateSiteForStart(site)
        #expect(error?.description.contains("no port") == true)
    }

    @Test("ValidationError severities and blocking flags")
    func validationErrorSeverity() {
        #expect(ValidationError.directoryMissing("sites", "/tmp").severity == .critical)
        #expect(ValidationError.fileMissing("config", "/tmp").severity == .warning)
        #expect(ValidationError.missingPort("api").severity == .error)
        #expect(ValidationError.commandNotFound("apachectl").isBlocking)
        #expect(!ValidationError.fileMissing("config", "/tmp").isBlocking)
    }
}
