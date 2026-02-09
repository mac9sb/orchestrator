import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Mock FileSystem

/// In-memory filesystem for testing site discovery without disk access.
struct MockFileSystem: FileSystem, @unchecked Sendable {
    /// Set of paths that are directories.
    var directories: Set<String>

    /// Set of paths that are files.
    var files: Set<String>

    /// File contents keyed by path.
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

        // Collect direct children (files and directories)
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

// MARK: - Mock PortAssigner

/// Records port assignments for verification in tests.
final class MockPortAssigner: PortAssigner, @unchecked Sendable {
    private var nextPort: Int
    private var assigned: [String: Int] = [:]

    init(startPort: Int = 8000) {
        self.nextPort = startPort
    }

    func assignPort(for siteName: String) throws -> Int {
        if let existing = assigned[siteName] {
            return existing
        }
        let port = nextPort
        assigned[siteName] = port
        nextPort += 1
        return port
    }

    /// Returns the port assigned to a site, if any.
    func portFor(_ siteName: String) -> Int? {
        assigned[siteName]
    }
}

// MARK: - Failing PortAssigner

/// Always throws — used to test error handling paths.
struct FailingPortAssigner: PortAssigner {
    struct PortError: Error {}

    func assignPort(for siteName: String) throws -> Int {
        throw PortError()
    }
}

// MARK: - Test Helpers

/// A typical server Package.swift with an executable target.
let serverPackageSwift = """
    // swift-tools-version: 6.0
    import PackageDescription

    let package = Package(
        name: "my-api",
        platforms: [.macOS(.v14)],
        targets: [
            .executableTarget(
                name: "App",
                dependencies: []
            ),
        ]
    )
    """

/// A static site Package.swift.
let staticPackageSwift = """
    // swift-tools-version: 6.2
    import PackageDescription

    let package = Package(
        name: "Portfolio",
        targets: [
            .executableTarget(
                name: "Portfolio",
                dependencies: []
            ),
        ]
    )
    """

/// Builds a Configuration with the given primary domain and paths.
func makeConfiguration(
    sitesRoot: String = "/test/sites",
    primaryDomain: String = "maclong.dev"
) -> Configuration {
    Configuration(
        sitesRoot: sitesRoot,
        toolingRoot: "/test/tooling",
        stateDatabase: "/test/state.db",
        logDirectory: "/test/logs",
        primaryDomain: primaryDomain
    )
}

// MARK: - Site Name Validation

@Suite("Site Name Validation")
struct SiteNameValidationTests {
    @Test("Accepts valid site names")
    func validNames() {
        #expect(SiteDiscovery.isValidSiteName("api"))
        #expect(SiteDiscovery.isValidSiteName("maclong.dev"))
        #expect(SiteDiscovery.isValidSiteName("cool-app.com"))
        #expect(SiteDiscovery.isValidSiteName("my_site"))
        #expect(SiteDiscovery.isValidSiteName("Site123"))
    }

    @Test("Rejects invalid site names")
    func invalidNames() {
        #expect(!SiteDiscovery.isValidSiteName(""))
        #expect(!SiteDiscovery.isValidSiteName("has space"))
        #expect(!SiteDiscovery.isValidSiteName("special@char"))
        #expect(!SiteDiscovery.isValidSiteName("path/traversal"))
        #expect(!SiteDiscovery.isValidSiteName("emoji🎉"))
    }
}

// MARK: - Target Triple Detection

@Suite("Target Triple Detection")
struct TargetTripleTests {
    @Test("Recognises valid target triples")
    func validTriples() {
        #expect(SiteDiscovery.isTargetTriple("arm64-apple-macosx"))
        #expect(SiteDiscovery.isTargetTriple("x86_64-unknown-linux-gnu"))
    }

    @Test("Rejects non-triple directory names")
    func invalidTriples() {
        #expect(!SiteDiscovery.isTargetTriple("release"))
        #expect(!SiteDiscovery.isTargetTriple("debug"))
        #expect(!SiteDiscovery.isTargetTriple("arm64-apple"))
    }
}

// MARK: - Package.swift Parsing

@Suite("Package.swift Parsing")
struct PackageParsingTests {
    @Test("Parses executable target name from standard declaration")
    func standardDeclaration() {
        let name = SiteDiscovery.parseExecutableName(from: serverPackageSwift)
        #expect(name == "App")
    }

    @Test("Parses from compact single-line declaration")
    func compactDeclaration() {
        let contents = #".executableTarget(name: "MyServer", dependencies: [])"#
        #expect(SiteDiscovery.parseExecutableName(from: contents) == "MyServer")
    }

    @Test("Handles extra whitespace around name")
    func extraWhitespace() {
        let contents = """
            .executableTarget(
                name:   "SpacedOut"  ,
                dependencies: []
            )
            """
        #expect(SiteDiscovery.parseExecutableName(from: contents) == "SpacedOut")
    }

    @Test("Returns nil for library-only packages")
    func libraryOnly() {
        let contents = """
            .target(name: "MyLib", dependencies: [])
            """
        #expect(SiteDiscovery.parseExecutableName(from: contents) == nil)
    }

    @Test("Returns nil for empty file")
    func emptyFile() {
        #expect(SiteDiscovery.parseExecutableName(from: "") == nil)
    }

    @Test("Returns first executable when multiple exist")
    func multipleExecutables() {
        let contents = """
            .executableTarget(name: "First", dependencies: []),
            .executableTarget(name: "Second", dependencies: []),
            """
        #expect(SiteDiscovery.parseExecutableName(from: contents) == "First")
    }
}

// MARK: - Domain Resolution

@Suite("Domain Resolution")
struct DomainResolutionTests {
    let config = makeConfiguration(primaryDomain: "maclong.dev")

    @Test("Custom domain from dotted directory name")
    func customDomain() throws {
        let discovery = SiteDiscovery(configuration: config)
        let domain = try discovery.resolveDomain(for: "cool-app.com")
        #expect(domain == "cool-app.com")
    }

    @Test("Subdomain from plain directory name")
    func subdomain() throws {
        let discovery = SiteDiscovery(configuration: config)
        let domain = try discovery.resolveDomain(for: "api")
        #expect(domain == "api.maclong.dev")
    }

    @Test("Primary domain site from dotted name matching primary")
    func primaryDomainSite() throws {
        let discovery = SiteDiscovery(configuration: config)
        let domain = try discovery.resolveDomain(for: "maclong.dev")
        #expect(domain == "maclong.dev")
    }

    @Test("Throws when no primary domain and name has no dot")
    func noPrimaryDomain() {
        let emptyConfig = makeConfiguration(primaryDomain: "")
        let discovery = SiteDiscovery(configuration: emptyConfig)
        #expect(throws: SiteDiscoveryError.self) {
            try discovery.resolveDomain(for: "api")
        }
    }
}

// MARK: - Site Classification

@Suite("Site Classification")
struct SiteClassificationTests {
    @Test("Classifies as static when .output directory exists")
    func staticSite() {
        let fs = MockFileSystem(
            directories: ["/test/sites/maclong.dev", "/test/sites/maclong.dev/.output"],
            files: ["/test/sites/maclong.dev/Package.swift"],
            fileContents: ["/test/sites/maclong.dev/Package.swift": staticPackageSwift]
        )
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let siteType = discovery.classifySite(
            atPath: "/test/sites/maclong.dev",
            executableName: "Portfolio"
        )
        #expect(siteType == .static)
    }

    @Test("Classifies as server when release binary exists")
    func serverSite() {
        let fs = MockFileSystem(
            directories: [
                "/test/sites/api",
                "/test/sites/api/.build",
                "/test/sites/api/.build/release",
            ],
            files: [
                "/test/sites/api/Package.swift",
                "/test/sites/api/.build/release/App",
            ],
            fileContents: ["/test/sites/api/Package.swift": serverPackageSwift]
        )
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let siteType = discovery.classifySite(
            atPath: "/test/sites/api",
            executableName: "App"
        )
        #expect(siteType == .server)
    }

    @Test("Classifies as server with target-triple build layout")
    func serverSiteTripleLayout() {
        let fs = MockFileSystem(
            directories: [
                "/test/sites/api",
                "/test/sites/api/.build",
                "/test/sites/api/.build/arm64-apple-macosx",
                "/test/sites/api/.build/arm64-apple-macosx/release",
            ],
            files: [
                "/test/sites/api/Package.swift",
                "/test/sites/api/.build/arm64-apple-macosx/release/App",
            ],
            fileContents: ["/test/sites/api/Package.swift": serverPackageSwift]
        )
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let siteType = discovery.classifySite(
            atPath: "/test/sites/api",
            executableName: "App"
        )
        #expect(siteType == .server)
    }

    @Test("Static takes priority over server binary when both exist")
    func staticPriority() {
        let fs = MockFileSystem(
            directories: [
                "/test/sites/maclong.dev",
                "/test/sites/maclong.dev/.output",
                "/test/sites/maclong.dev/.build",
                "/test/sites/maclong.dev/.build/release",
            ],
            files: [
                "/test/sites/maclong.dev/Package.swift",
                "/test/sites/maclong.dev/.build/release/Portfolio",
            ],
            fileContents: ["/test/sites/maclong.dev/Package.swift": staticPackageSwift]
        )
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let siteType = discovery.classifySite(
            atPath: "/test/sites/maclong.dev",
            executableName: "Portfolio"
        )
        #expect(siteType == .static)
    }

    @Test("Falls back to static when no binary exists")
    func fallbackToStatic() {
        let fs = MockFileSystem(
            directories: ["/test/sites/api"],
            files: ["/test/sites/api/Package.swift"],
            fileContents: ["/test/sites/api/Package.swift": serverPackageSwift]
        )
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let siteType = discovery.classifySite(
            atPath: "/test/sites/api",
            executableName: "App"
        )
        #expect(siteType == .static)
    }
}

// MARK: - Full Discovery

@Suite("Site Discovery")
struct SiteDiscoveryTests {
    @Test("Discovers static and server sites together")
    func mixedDiscovery() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/maclong.dev",
                "/test/sites/maclong.dev/.output",
                "/test/sites/api",
                "/test/sites/api/.build",
                "/test/sites/api/.build/release",
            ],
            files: [
                "/test/sites/maclong.dev/Package.swift",
                "/test/sites/api/Package.swift",
                "/test/sites/api/.build/release/App",
            ],
            fileContents: [
                "/test/sites/maclong.dev/Package.swift": staticPackageSwift,
                "/test/sites/api/Package.swift": serverPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let portAssigner = MockPortAssigner(startPort: 8001)
        let discovery = SiteDiscovery(
            configuration: config,
            fileSystem: fs,
            portAssigner: portAssigner
        )

        let sites = try discovery.discoverSites()

        #expect(sites.count == 2)

        // Sites are sorted alphabetically
        let api = sites[0]
        #expect(api.name == "api")
        #expect(api.type == .server)
        #expect(api.hostname == "api.maclong.dev")
        #expect(api.port == 8001)
        #expect(api.executableName == "App")

        let portfolio = sites[1]
        #expect(portfolio.name == "maclong.dev")
        #expect(portfolio.type == .static)
        #expect(portfolio.hostname == "maclong.dev")
        #expect(portfolio.port == nil)
        #expect(portfolio.executableName == "Portfolio")
    }

    @Test("Skips directories without Package.swift")
    func noPackageSwift() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/bare-dir",
            ],
            files: [],
            fileContents: [:]
        )

        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let sites = try discovery.discoverSites()
        #expect(sites.isEmpty)
    }

    @Test("Skips hidden directories")
    func hiddenDirectories() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/.hidden",
            ],
            files: [
                "/test/sites/.hidden/Package.swift",
            ],
            fileContents: [
                "/test/sites/.hidden/Package.swift": serverPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let sites = try discovery.discoverSites()
        #expect(sites.isEmpty)
    }

    @Test("Skips sites with invalid names")
    func invalidSiteNames() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/has space",
            ],
            files: [
                "/test/sites/has space/Package.swift",
            ],
            fileContents: [
                "/test/sites/has space/Package.swift": serverPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let sites = try discovery.discoverSites()
        #expect(sites.isEmpty)
    }

    @Test("Assigns different ports to multiple server sites")
    func multipleServerPorts() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/alpha",
                "/test/sites/alpha/.build",
                "/test/sites/alpha/.build/release",
                "/test/sites/beta",
                "/test/sites/beta/.build",
                "/test/sites/beta/.build/release",
            ],
            files: [
                "/test/sites/alpha/Package.swift",
                "/test/sites/alpha/.build/release/App",
                "/test/sites/beta/Package.swift",
                "/test/sites/beta/.build/release/App",
            ],
            fileContents: [
                "/test/sites/alpha/Package.swift": serverPackageSwift,
                "/test/sites/beta/Package.swift": serverPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let portAssigner = MockPortAssigner(startPort: 8000)
        let discovery = SiteDiscovery(
            configuration: config,
            fileSystem: fs,
            portAssigner: portAssigner
        )

        let sites = try discovery.discoverSites()

        #expect(sites.count == 2)
        #expect(sites[0].port == 8000)
        #expect(sites[1].port == 8001)
        #expect(sites[0].port != sites[1].port)
    }

    @Test("Works without port assigner for dry-run discovery")
    func dryRunWithoutPortAssigner() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/api",
                "/test/sites/api/.build",
                "/test/sites/api/.build/release",
            ],
            files: [
                "/test/sites/api/Package.swift",
                "/test/sites/api/.build/release/App",
            ],
            fileContents: [
                "/test/sites/api/Package.swift": serverPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let discovery = SiteDiscovery(
            configuration: config,
            fileSystem: fs,
            portAssigner: nil
        )

        let sites = try discovery.discoverSites()

        #expect(sites.count == 1)
        #expect(sites[0].type == .server)
        #expect(sites[0].port == nil)
    }

    @Test("Skips server site when port assignment fails")
    func portAssignmentFailure() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/api",
                "/test/sites/api/.build",
                "/test/sites/api/.build/release",
            ],
            files: [
                "/test/sites/api/Package.swift",
                "/test/sites/api/.build/release/App",
            ],
            fileContents: [
                "/test/sites/api/Package.swift": serverPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let discovery = SiteDiscovery(
            configuration: config,
            fileSystem: fs,
            portAssigner: FailingPortAssigner()
        )

        let sites = try discovery.discoverSites()
        #expect(sites.isEmpty)
    }

    @Test("Throws when sites directory is unreadable")
    func unreadableSitesDirectory() {
        let fs = MockFileSystem()
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)

        #expect(throws: SiteDiscoveryError.self) {
            try discovery.discoverSites()
        }
    }

    @Test("Returns empty array for empty sites directory")
    func emptySitesDirectory() throws {
        let fs = MockFileSystem(
            directories: ["/test/sites"]
        )
        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)

        let sites = try discovery.discoverSites()
        #expect(sites.isEmpty)
    }

    @Test("Custom domain site resolves hostname correctly")
    func customDomainDiscovery() throws {
        let fs = MockFileSystem(
            directories: [
                "/test/sites",
                "/test/sites/cool-app.com",
                "/test/sites/cool-app.com/.output",
            ],
            files: [
                "/test/sites/cool-app.com/Package.swift",
            ],
            fileContents: [
                "/test/sites/cool-app.com/Package.swift": staticPackageSwift,
            ]
        )

        let config = makeConfiguration()
        let discovery = SiteDiscovery(configuration: config, fileSystem: fs)
        let sites = try discovery.discoverSites()

        #expect(sites.count == 1)
        #expect(sites[0].hostname == "cool-app.com")
    }
}
