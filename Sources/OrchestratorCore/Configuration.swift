import Foundation

/// Environment configuration for the orchestrator.
///
/// Resolves paths to key directories and resources based on the
/// standard repository layout at `~/Developer/`.
public struct Configuration: Sendable {
    /// Path to the sites directory containing site submodules.
    public let sitesRoot: String

    /// Path to the tooling directory containing shared libraries and CLI tools.
    public let toolingRoot: String

    /// Path to the SQLite state database.
    public let stateDatabase: String

    /// Path to the log directory.
    public let logDirectory: String

    /// The primary domain used for subdomain routing.
    public let primaryDomain: String

    /// Creates a configuration with explicit paths.
    ///
    /// - Parameters:
    ///   - sitesRoot: Path to the sites directory.
    ///   - toolingRoot: Path to the tooling directory.
    ///   - stateDatabase: Path to the SQLite state database.
    ///   - logDirectory: Path to the log directory.
    ///   - primaryDomain: The primary domain for subdomain routing.
    public init(
        sitesRoot: String,
        toolingRoot: String,
        stateDatabase: String,
        logDirectory: String,
        primaryDomain: String
    ) {
        self.sitesRoot = sitesRoot
        self.toolingRoot = toolingRoot
        self.stateDatabase = stateDatabase
        self.logDirectory = logDirectory
        self.primaryDomain = primaryDomain
    }

    /// Loads configuration from standard environment paths.
    ///
    /// Resolves `~/Developer/` as the repository root and derives
    /// all paths from the conventional layout.
    ///
    /// - Returns: A populated configuration instance.
    /// - Throws: `ConfigurationError` if required paths cannot be resolved.
    public static func load() throws -> Configuration {
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        let developerRoot = "\(home)/Developer"
        let sitesRoot = "\(developerRoot)/sites"
        let toolingRoot = "\(developerRoot)/tooling"

        let appSupport = "\(home)/Library/Application Support/com.mac9sb"
        let stateDatabase = "\(appSupport)/state.db"
        let logDirectory = "\(home)/Library/Logs/com.mac9sb"

        // Validate that the sites directory exists
        guard FileManager.default.fileExists(atPath: sitesRoot) else {
            throw ConfigurationError.missingDirectory(sitesRoot)
        }

        let resourcesRoot = "\(toolingRoot)/orchestrator/Sources/OrchestratorCLI/Resources"
        let primaryDomain = try resolvePrimaryDomain(
            from: "\(resourcesRoot)/cloudflared/config.yml"
        )

        return Configuration(
            sitesRoot: sitesRoot,
            toolingRoot: toolingRoot,
            stateDatabase: stateDatabase,
            logDirectory: logDirectory,
            primaryDomain: primaryDomain
        )
    }

    /// Parses the primary domain from the cloudflared config file.
    ///
    /// Looks for a comment line in the format `# primary-domain: <domain>`.
    ///
    /// - Parameter configPath: Path to the cloudflared config.yml.
    /// - Returns: The primary domain string.
    /// - Throws: `ConfigurationError` if the file cannot be read or the
    ///   primary domain comment is not found.
    private static func resolvePrimaryDomain(from configPath: String) throws -> String {
        guard let contents = FileManager.default.contents(atPath: configPath),
              let text = String(data: contents, encoding: .utf8)
        else {
            throw ConfigurationError.missingFile(configPath)
        }

        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# primary-domain:") {
                let domain = trimmed
                    .dropFirst("# primary-domain:".count)
                    .trimmingCharacters(in: .whitespaces)
                if !domain.isEmpty {
                    return domain
                }
            }
        }

        throw ConfigurationError.missingPrimaryDomain(configPath)
    }
}

// MARK: - ConfigurationError

/// Errors that can occur during configuration loading.
public enum ConfigurationError: Error, CustomStringConvertible {
    /// A required directory does not exist.
    case missingDirectory(String)

    /// A required file does not exist or cannot be read.
    case missingFile(String)

    /// The primary domain comment was not found in the cloudflared config.
    case missingPrimaryDomain(String)

    public var description: String {
        switch self {
        case .missingDirectory(let path):
            return "Required directory not found: \(path)"
        case .missingFile(let path):
            return "Required file not found or unreadable: \(path)"
        case .missingPrimaryDomain(let path):
            return "Primary domain not found in: \(path) (expected '# primary-domain: <domain>')"
        }
    }
}
