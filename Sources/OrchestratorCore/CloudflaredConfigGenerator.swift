import Foundation

import Logging

// MARK: - CloudflaredConfigError

/// Errors that can occur during cloudflared configuration generation.
public enum CloudflaredConfigError: Error, CustomStringConvertible {
    /// The source config template does not exist.
    case missingSourceConfig(String)

    /// The ingress section is missing in the source config.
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
            return "Ingress section missing in: \(path)"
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
/// replacing the ingress section with generated hostname-to-service mappings.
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
    ///     in the repo. Defaults to
    ///     `~/Developer/tooling/orchestrator/Sources/OrchestratorCLI/Resources/cloudflared/config.yml`.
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
            ?? "\(home)/Developer/tooling/orchestrator/Sources/OrchestratorCLI/Resources/cloudflared/config.yml"
        self.destinationConfigPath = destinationConfigPath
            ?? "\(home)/.cloudflared/config.yml"
        self.logger = logger
    }

    // MARK: - Public API

    /// Renders the full ingress block for cloudflared.
    ///
    /// The primary domain is always included, and all other hostnames are
    /// generated dynamically from the discovered sites. All entries route to
    /// Apache on `http://localhost:80`.
    ///
    /// This is the pure rendering method — it produces the ingress YAML
    /// lines without any filesystem side effects.
    ///
    /// - Parameter sites: The discovered sites to generate ingress for.
    /// - Returns: The ingress block lines (without markers).
    public func renderIngress(_ sites: [Site]) -> String {
        let primaryDomain = configuration.primaryDomain

        var hostnames = Set(sites.map(\.hostname))
        hostnames.remove(primaryDomain)

        var lines: [String] = [
            "  - hostname: \(primaryDomain)",
            "    service: http://localhost:80"
        ]

        for hostname in hostnames.sorted() {
            lines.append("  - hostname: \(hostname)")
            lines.append("    service: http://localhost:80")
        }

        lines.append("  - service: http_status:404")

        return lines.joined(separator: "\n")
    }

    /// Updates the source config with current ingress entries and renders
    /// the active cloudflared config.
    ///
    /// Performs two operations:
    /// 1. Replaces the ingress section in the source template
    /// 2. Renders the template to `~/.cloudflared/config.yml` with
    ///    `{{HOME}}` substitution
    ///
    /// - Parameter sites: The discovered sites to generate config for.
    /// - Throws: `CloudflaredConfigError` if the source config is missing,
    ///   the ingress section is not found, or writing fails.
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

    /// Replaces the ingress section with new entries.
    ///
    /// Looks for the `ingress:` line and replaces all following lines.
    ///
    /// - Parameters:
    ///   - source: The full config file content.
    ///   - ingressBlock: The new ingress block to insert.
    /// - Returns: The updated config content.
    /// - Throws: `CloudflaredConfigError.missingIngressMarkers` if the
    ///   ingress section is not found.
    func updateIngress(in source: String, with ingressBlock: String) throws -> String {
        let lines = source.components(separatedBy: "\n")
        guard let ingressIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "ingress:" }) else {
            throw CloudflaredConfigError.missingIngressMarkers(sourceConfigPath)
        }

        var result: [String] = []
        result.append(contentsOf: lines[0...ingressIndex])
        result.append(ingressBlock)

        return result.joined(separator: "\n")
    }
}
