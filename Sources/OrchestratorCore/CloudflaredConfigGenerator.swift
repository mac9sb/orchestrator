import Foundation

import Logging

// MARK: - CloudflaredConfigError

/// Errors that can occur during cloudflared configuration generation.
public enum CloudflaredConfigError: Error, CustomStringConvertible {
    /// The source config template does not exist.
    case missingSourceConfig(String)

    /// The ingress markers are missing or out of order in the source config.
    case missingIngressMarkers(String)

    /// Writing the configuration file failed.
    case writeFailed(path: String, underlying: Error)

    /// A server site is missing its port assignment.
    case missingPort(siteName: String)

    public var description: String {
        switch self {
        case .missingSourceConfig(let path):
            return "Cloudflared source config not found: \(path)"
        case .missingIngressMarkers(let path):
            return "Ingress markers missing or out of order in: \(path)"
        case .writeFailed(let path, let error):
            return "Failed to write cloudflared config to '\(path)': \(error)"
        case .missingPort(let name):
            return "Server site '\(name)' has no port assigned"
        }
    }
}

// MARK: - CloudflaredConfigGenerator

/// Renders cloudflared tunnel configuration from a list of discovered sites.
///
/// Manages the ingress rules in the cloudflared `config.yml` template by
/// replacing content between marker comments (`# sites-watcher:BEGIN` and
/// `# sites-watcher:END`) with generated hostname-to-service mappings.
///
/// Also renders the template to the active cloudflared config location
/// at `~/.cloudflared/config.yml`, substituting `{{HOME}}` placeholders.
///
/// The component follows the same pattern as `ApacheConfigGenerator`:
/// pure `renderIngress()` for the block content, and side-effecting
/// `generate()` for writing to disk.
///
/// ```swift
/// let generator = CloudflaredConfigGenerator(configuration: config)
/// try generator.generate(sites)
/// ```
public struct CloudflaredConfigGenerator: Sendable {
    /// Marker comment that begins the managed ingress block.
    public static let ingressBeginMarker = "# sites-watcher:BEGIN"

    /// Marker comment that ends the managed ingress block.
    public static let ingressEndMarker = "# sites-watcher:END"

    private let configuration: Configuration
    private let configWriter: ConfigWriter
    private let sourceConfigPath: String
    private let destinationConfigPath: String
    private let logger: Logger

    /// Creates a cloudflared config generator.
    ///
    /// - Parameters:
    ///   - configuration: The orchestrator configuration.
    ///   - configWriter: Writer for atomic file operations.
    ///     Defaults to `DefaultConfigWriter`.
    ///   - sourceConfigPath: Path to the source `config.yml` template
    ///     in the repo. Defaults to `~/Developer/utilities/cloudflared/config.yml`.
    ///   - destinationConfigPath: Path to the rendered cloudflared config.
    ///     Defaults to `~/.cloudflared/config.yml`.
    ///   - logger: Logger instance.
    public init(
        configuration: Configuration,
        configWriter: ConfigWriter = DefaultConfigWriter(),
        sourceConfigPath: String? = nil,
        destinationConfigPath: String? = nil,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.cloudflared")
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.configuration = configuration
        self.configWriter = configWriter
        self.sourceConfigPath = sourceConfigPath
            ?? "\(home)/Developer/utilities/cloudflared/config.yml"
        self.destinationConfigPath = destinationConfigPath
            ?? "\(home)/.cloudflared/config.yml"
        self.logger = logger
    }

    // MARK: - Public API

    /// Renders the ingress block for custom domain sites.
    ///
    /// Custom domains (directory names containing a dot that are not the
    /// primary domain) get ingress entries pointing to `http://localhost:80`
    /// since Apache handles all per-site routing.
    ///
    /// This is the pure rendering method — it produces the ingress YAML
    /// lines without any filesystem side effects.
    ///
    /// - Parameter sites: The discovered sites to generate ingress for.
    /// - Returns: The ingress block lines (without markers).
    public func renderIngress(_ sites: [Site]) -> String {
        let primaryDomain = configuration.primaryDomain

        // Custom domains: names with dots that aren't the primary domain
        let customDomains = sites
            .filter { $0.name.contains(".") && $0.name != primaryDomain }
            .map(\.hostname)
            .sorted()

        if customDomains.isEmpty {
            return "  # (none)"
        }

        return customDomains.map { domain in
            "  - hostname: \(domain)\n    service: http://localhost:80"
        }.joined(separator: "\n")
    }

    /// Updates the source config with current ingress entries and renders
    /// the active cloudflared config.
    ///
    /// Performs two operations:
    /// 1. Updates ingress entries between markers in the source template
    /// 2. Renders the template to `~/.cloudflared/config.yml` with
    ///    `{{HOME}}` substitution
    ///
    /// - Parameter sites: The discovered sites to generate config for.
    /// - Throws: `CloudflaredConfigError` if the source config is missing,
    ///   markers are not found, or writing fails.
    public func generate(_ sites: [Site]) throws {
        logger.info(
            "Generating cloudflared config",
            metadata: [
                "source": "\(sourceConfigPath)",
                "destination": "\(destinationConfigPath)",
                "sites": "\(sites.count)",
            ]
        )

        // Read the source template
        guard let sourceContent = configWriter.readFile(atPath: sourceConfigPath) else {
            throw CloudflaredConfigError.missingSourceConfig(sourceConfigPath)
        }

        // Update ingress entries in the source
        let updatedSource = try updateIngress(
            in: sourceContent,
            with: renderIngress(sites)
        )

        // Write updated source back (if changed)
        if updatedSource != sourceContent {
            do {
                try configWriter.writeAtomically(updatedSource, to: sourceConfigPath)
                logger.info("Updated ingress entries in source config")
            } catch {
                throw CloudflaredConfigError.writeFailed(
                    path: sourceConfigPath,
                    underlying: error
                )
            }
        }

        // Render to destination with {{HOME}} substitution
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let rendered = updatedSource.replacingOccurrences(of: "{{HOME}}", with: home)

        do {
            try configWriter.writeAtomically(rendered, to: destinationConfigPath)
            logger.info(
                "Rendered cloudflared config",
                metadata: ["path": "\(destinationConfigPath)"]
            )
        } catch {
            throw CloudflaredConfigError.writeFailed(
                path: destinationConfigPath,
                underlying: error
            )
        }
    }

    // MARK: - Ingress Block Replacement

    /// Replaces the content between ingress markers with new entries.
    ///
    /// Looks for `# sites-watcher:BEGIN` and `# sites-watcher:END` markers
    /// in the config and replaces everything between them.
    ///
    /// - Parameters:
    ///   - source: The full config file content.
    ///   - ingressBlock: The new ingress block to insert.
    /// - Returns: The updated config content.
    /// - Throws: `CloudflaredConfigError.missingIngressMarkers` if the
    ///   markers are not found or out of order.
    func updateIngress(in source: String, with ingressBlock: String) throws -> String {
        let lines = source.components(separatedBy: "\n")

        var beginIndex: Int?
        var endIndex: Int?

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == Self.ingressBeginMarker {
                beginIndex = index
            } else if trimmed == Self.ingressEndMarker {
                endIndex = index
            }
        }

        guard let begin = beginIndex, let end = endIndex, end > begin else {
            throw CloudflaredConfigError.missingIngressMarkers(sourceConfigPath)
        }

        // Build new content: lines before BEGIN, BEGIN marker, new block, END marker, lines after END
        var result: [String] = []
        result.append(contentsOf: lines[0...begin])
        result.append(ingressBlock)
        result.append(contentsOf: lines[end...])

        return result.joined(separator: "\n")
    }
}
