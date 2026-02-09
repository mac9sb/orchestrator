import Foundation

import Logging

// MARK: - FileSystem Protocol

/// Abstracts filesystem operations for testability.
///
/// Allows injecting a mock filesystem during tests instead of
/// hitting the real disk.
public protocol FileSystem: Sendable {
    /// Returns the names of items in the directory at the given path.
    func contentsOfDirectory(atPath path: String) throws -> [String]

    /// Returns whether a directory exists at the given path.
    func directoryExists(atPath path: String) -> Bool

    /// Returns whether a file exists at the given path.
    func fileExists(atPath path: String) -> Bool

    /// Reads the contents of a file as UTF-8 text.
    func readFile(atPath path: String) throws -> String
}

/// Default implementation backed by `FileManager`.
public struct DefaultFileSystem: FileSystem {
    public init() {}

    public func contentsOfDirectory(atPath path: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path)
    }

    public func directoryExists(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    public func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func readFile(atPath path: String) throws -> String {
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8)
        else {
            throw SiteDiscoveryError.unreadableFile(path)
        }
        return text
    }
}

// MARK: - PortAssigner Protocol

/// Assigns unique ports to server-type sites.
///
/// Implementations must guarantee atomicity — concurrent calls
/// should never return the same port for different sites.
public protocol PortAssigner: Sendable {
    /// Returns a stable port for the given site name.
    ///
    /// If the site already has an assigned port, the same port is returned.
    /// Otherwise, a new port is allocated atomically.
    ///
    /// - Parameter siteName: The unique site directory name.
    /// - Returns: The assigned port number.
    /// - Throws: If port allocation fails.
    func assignPort(for siteName: String) throws -> Int
}

// MARK: - SiteDiscoveryError

/// Errors that can occur during site discovery.
public enum SiteDiscoveryError: Error, CustomStringConvertible {
    /// The sites directory could not be read.
    case unreadableSitesDirectory(String)

    /// A file could not be read.
    case unreadableFile(String)

    /// No primary domain is configured and a subdomain site was found.
    case cannotResolveDomain(siteName: String)

    /// Port assignment failed for a server site.
    case portAssignmentFailed(siteName: String, underlying: Error)

    public var description: String {
        switch self {
        case .unreadableSitesDirectory(let path):
            return "Cannot read sites directory: \(path)"
        case .unreadableFile(let path):
            return "Cannot read file: \(path)"
        case .cannotResolveDomain(let name):
            return "Cannot resolve domain for '\(name)' — no primary domain configured"
        case .portAssignmentFailed(let name, let error):
            return "Port assignment failed for '\(name)': \(error)"
        }
    }
}

// MARK: - SiteDiscovery

/// Scans the sites directory and produces a classified list of sites.
///
/// Discovery follows the same logic as the shell-based `sites-watcher.sh`:
/// 1. Enumerate subdirectories under the sites root
/// 2. Filter for valid directories containing `Package.swift`
/// 3. Classify each site by type (`.static` or `.server`)
/// 4. Parse the executable target name from `Package.swift`
/// 5. Resolve the public hostname from the directory name
/// 6. Assign ports to server-type sites via the database
///
/// The component is designed for testability — filesystem access and port
/// assignment are abstracted behind protocols.
///
/// ```swift
/// let config = try Configuration.load()
/// let discovery = SiteDiscovery(configuration: config)
/// let sites = try discovery.discoverSites()
/// ```
public struct SiteDiscovery: Sendable {
    private let configuration: Configuration
    private let fileSystem: FileSystem
    private let portAssigner: PortAssigner?
    private let logger: Logger

    /// Creates a site discovery instance.
    ///
    /// - Parameters:
    ///   - configuration: The orchestrator configuration.
    ///   - fileSystem: Filesystem abstraction. Defaults to `DefaultFileSystem`.
    ///   - portAssigner: Port allocator for server sites. Pass `nil` to skip
    ///     port assignment (useful for dry-run or read-only discovery).
    ///   - logger: Logger instance. Defaults to the orchestrator label.
    public init(
        configuration: Configuration,
        fileSystem: FileSystem = DefaultFileSystem(),
        portAssigner: PortAssigner? = nil,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.discovery")
    ) {
        self.configuration = configuration
        self.fileSystem = fileSystem
        self.portAssigner = portAssigner
        self.logger = logger
    }

    /// Scans the sites directory and returns all discovered sites.
    ///
    /// Sites are sorted alphabetically by name for deterministic output.
    /// Directories that fail validation are logged and skipped rather
    /// than causing the entire scan to fail.
    ///
    /// - Returns: An array of discovered and classified sites.
    /// - Throws: `SiteDiscoveryError.unreadableSitesDirectory` if the
    ///   sites root cannot be enumerated.
    public func discoverSites() throws -> [Site] {
        let sitesRoot = configuration.sitesRoot

        let entries: [String]
        do {
            entries = try fileSystem.contentsOfDirectory(atPath: sitesRoot)
        } catch {
            throw SiteDiscoveryError.unreadableSitesDirectory(sitesRoot)
        }

        var sites: [Site] = []

        for entry in entries.sorted() {
            let sitePath = "\(sitesRoot)/\(entry)"

            // Skip non-directories and hidden entries
            guard !entry.hasPrefix("."),
                  fileSystem.directoryExists(atPath: sitePath)
            else {
                continue
            }

            // Validate the directory name
            guard isValidSiteName(entry) else {
                logger.warning(
                    "Invalid site name — skipping",
                    metadata: ["name": "\(entry)"]
                )
                continue
            }

            // Must contain Package.swift to be a valid site
            let packagePath = "\(sitePath)/Package.swift"
            guard fileSystem.fileExists(atPath: packagePath) else {
                logger.debug(
                    "No Package.swift found — skipping",
                    metadata: ["name": "\(entry)"]
                )
                continue
            }

            // Parse executable name from Package.swift
            let executableName = parseExecutableName(atPath: packagePath)

            // Classify site type
            let siteType = classifySite(atPath: sitePath, executableName: executableName)

            // Resolve hostname from directory name
            let hostname: String
            do {
                hostname = try resolveDomain(for: entry)
            } catch {
                logger.warning(
                    "Cannot resolve domain — skipping",
                    metadata: ["name": "\(entry)", "error": "\(error)"]
                )
                continue
            }

            // Assign port for server sites
            var port: Int? = nil
            if siteType == .server, let assigner = portAssigner {
                do {
                    port = try assigner.assignPort(for: entry)
                    logger.debug(
                        "Assigned port",
                        metadata: ["name": "\(entry)", "port": "\(port!)"]
                    )
                } catch {
                    logger.error(
                        "Port assignment failed — skipping",
                        metadata: ["name": "\(entry)", "error": "\(error)"]
                    )
                    continue
                }
            }

            let site = Site(
                name: entry,
                type: siteType,
                path: sitePath,
                hostname: hostname,
                port: port,
                executableName: executableName
            )

            logger.info("Discovered site: \(site)")
            sites.append(site)
        }

        return sites
    }

    // MARK: - Classification

    /// Classifies a site as static or server based on directory contents.
    ///
    /// Classification priority mirrors `sites-watcher.sh`:
    /// 1. If `.output/` directory exists → `.static`
    /// 2. If a release binary exists for the executable target → `.server`
    /// 3. Falls back to `.static` if no binary is found
    ///
    /// - Parameters:
    ///   - path: Absolute path to the site directory.
    ///   - executableName: The parsed executable target name, if any.
    /// - Returns: The classified site type.
    func classifySite(atPath path: String, executableName: String?) -> SiteType {
        // Static takes priority — matches sites-watcher.sh behavior
        let outputPath = "\(path)/.output"
        if fileSystem.directoryExists(atPath: outputPath) {
            return .static
        }

        // Check for a built server binary
        if let execName = executableName,
           resolveReleaseBinary(atPath: path, executableName: execName) != nil
        {
            return .server
        }

        // No .output and no binary — treat as static (not yet built)
        return .static
    }

    // MARK: - Binary Resolution

    /// Locates the release binary for a Swift package.
    ///
    /// Checks both the legacy `.build/release/<exec>` layout and the
    /// target-triple layout `.build/<triple>/release/<exec>`.
    ///
    /// - Parameters:
    ///   - path: Absolute path to the site directory.
    ///   - executableName: The executable target name.
    /// - Returns: The binary path if found, or `nil`.
    func resolveReleaseBinary(
        atPath path: String,
        executableName: String
    ) -> String? {
        // Legacy layout: .build/release/<exec>
        let legacyPath = "\(path)/.build/release/\(executableName)"
        if fileSystem.fileExists(atPath: legacyPath) {
            return legacyPath
        }

        // Target-triple layout: .build/<triple>/release/<exec>
        let buildPath = "\(path)/.build"
        guard fileSystem.directoryExists(atPath: buildPath) else {
            return nil
        }

        do {
            let buildContents = try fileSystem.contentsOfDirectory(atPath: buildPath)
            for entry in buildContents {
                // Target triples contain at least two hyphens (e.g. arm64-apple-macosx)
                guard isTargetTriple(entry) else { continue }

                let candidatePath = "\(buildPath)/\(entry)/release/\(executableName)"
                if fileSystem.fileExists(atPath: candidatePath) {
                    return candidatePath
                }
            }
        } catch {
            logger.debug(
                "Cannot enumerate .build directory",
                metadata: ["path": "\(buildPath)", "error": "\(error)"]
            )
        }

        return nil
    }

    // MARK: - Package.swift Parsing

    /// Parses the first executable target name from a `Package.swift` file.
    ///
    /// Looks for `.executableTarget(name: "...")` declarations.
    /// This matches the behaviour of `get_exec_name()` in `db.sh`.
    ///
    /// - Parameter path: Path to the `Package.swift` file.
    /// - Returns: The executable target name, or `nil` if not found.
    func parseExecutableName(atPath path: String) -> String? {
        guard let contents = try? fileSystem.readFile(atPath: path) else {
            return nil
        }

        return Self.parseExecutableName(from: contents)
    }

    /// Parses the first executable target name from Package.swift contents.
    ///
    /// Handles multiline declarations by collapsing whitespace before
    /// matching the pattern `.executableTarget( name: "...")`.
    ///
    /// - Parameter contents: The raw Package.swift text.
    /// - Returns: The executable target name, or `nil` if not found.
    static func parseExecutableName(from contents: String) -> String? {
        // Collapse whitespace to handle multiline declarations
        let collapsed = contents
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")

        // Match .executableTarget( name: "SomeName"
        // The regex allows flexible whitespace around colons and parens
        guard let range = collapsed.range(
            of: #"\.executableTarget\(\s*name:\s*"([^"]+)""#,
            options: .regularExpression
        ) else {
            return nil
        }

        let match = collapsed[range]

        // Extract the quoted name
        guard let nameStart = match.range(of: "\""),
              let nameEnd = match[nameStart.upperBound...].range(of: "\"")
        else {
            return nil
        }

        let name = String(match[nameStart.upperBound..<nameEnd.lowerBound])
        return name.isEmpty ? nil : name
    }

    // MARK: - Domain Resolution

    /// Resolves the public hostname for a site based on its directory name.
    ///
    /// - Names containing a dot are treated as custom domains
    ///   (e.g. `cool-app.com` → `cool-app.com`).
    /// - Names without a dot become subdomains of the primary domain
    ///   (e.g. `api` → `api.maclong.dev`).
    ///
    /// - Parameter siteName: The site directory name.
    /// - Returns: The resolved hostname.
    /// - Throws: `SiteDiscoveryError.cannotResolveDomain` if no primary
    ///   domain is configured and the name has no dot.
    func resolveDomain(for siteName: String) throws -> String {
        if siteName.contains(".") {
            return siteName
        }

        let primaryDomain = configuration.primaryDomain
        guard !primaryDomain.isEmpty else {
            throw SiteDiscoveryError.cannotResolveDomain(siteName: siteName)
        }

        return "\(siteName).\(primaryDomain)"
    }

    // MARK: - Validation Helpers

    /// Validates that a site name contains only safe characters.
    ///
    /// Matches the `is_safe_identifier` check from `sites-watcher.sh`:
    /// allows alphanumerics, dots, hyphens, and underscores.
    ///
    /// - Parameter name: The directory name to validate.
    /// - Returns: `true` if the name is valid.
    static func isValidSiteName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.allSatisfy { character in
            character.isASCII && (
                character.isLetter
                || character.isNumber
                || character == "."
                || character == "-"
                || character == "_"
            )
        }
    }

    /// Returns whether a directory name looks like a target triple.
    ///
    /// Target triples have the form `arch-vendor-os` (at least two hyphens),
    /// e.g. `arm64-apple-macosx`.
    ///
    /// - Parameter name: The directory name to check.
    /// - Returns: `true` if the name matches the triple pattern.
    static func isTargetTriple(_ name: String) -> Bool {
        let parts = name.split(separator: "-")
        return parts.count >= 3
    }
}

// MARK: - Private

extension SiteDiscovery {
    private func isValidSiteName(_ name: String) -> Bool {
        Self.isValidSiteName(name)
    }

    private func isTargetTriple(_ name: String) -> Bool {
        Self.isTargetTriple(name)
    }
}
