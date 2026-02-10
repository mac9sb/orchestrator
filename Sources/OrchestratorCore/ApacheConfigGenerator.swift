import Foundation

import Logging

// MARK: - ConfigWriter Protocol

/// Abstracts filesystem write operations and config validation for testability.
///
/// Separates the side effects of writing Apache configuration from the
/// pure rendering logic, allowing tests to verify generated output without
/// touching disk or running `apachectl`.
public protocol ConfigWriter: Sendable {
    /// Writes content to a file atomically.
    ///
    /// The implementation should write to a temporary location first,
    /// then move the file into place to avoid partial writes.
    ///
    /// - Parameters:
    ///   - content: The file content to write.
    ///   - path: The destination file path.
    /// - Throws: If the write operation fails.
    func writeAtomically(_ content: String, to path: String) throws

    /// Reads the contents of a file as UTF-8 text.
    ///
    /// Used to back up the existing config before overwriting.
    ///
    /// - Parameter path: The file path to read.
    /// - Returns: The file contents, or `nil` if the file does not exist.
    func readFile(atPath path: String) -> String?

    /// Validates the Apache configuration by running `apachectl configtest`.
    ///
    /// - Returns: A validation result indicating success or failure.
    /// - Throws: If the validation process cannot be launched.
    func validateApacheConfig() async throws -> ConfigValidationResult
}

/// The result of an Apache configuration validation.
public struct ConfigValidationResult: Sendable, Equatable {
    /// Whether the configuration test passed.
    public let isValid: Bool

    /// Output from the validation command (typically stderr from apachectl).
    public let output: String

    /// Creates a validation result.
    ///
    /// - Parameters:
    ///   - isValid: Whether the config test passed.
    ///   - output: Diagnostic output from the validator.
    public init(isValid: Bool, output: String = "") {
        self.isValid = isValid
        self.output = output
    }
}

// MARK: - DefaultConfigWriter

/// Production implementation that writes to disk and validates via `apachectl`.
public struct DefaultConfigWriter: ConfigWriter {
    private let executor: ProcessExecutor

    /// Creates a config writer with the given process executor.
    ///
    /// - Parameter executor: Used to run `apachectl configtest`.
    ///   Defaults to `DefaultProcessExecutor`.
    public init(executor: ProcessExecutor = DefaultProcessExecutor()) {
        self.executor = executor
    }

    public func writeAtomically(_ content: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent()

        // Ensure parent directory exists
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        // Write to a temporary file in the same directory, then move
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp")
        try content.write(to: tempURL, atomically: true, encoding: .utf8)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
    }

    public func readFile(atPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func validateApacheConfig() async throws -> ConfigValidationResult {
        let output = try await executor.run(
            executablePath: "/usr/sbin/apachectl",
            arguments: ["configtest"],
            workingDirectory: "/"
        )
        return ConfigValidationResult(
            isValid: output.exitCode == 0,
            output: output.stderr.isEmpty ? output.stdout : output.stderr
        )
    }
}

// MARK: - ApacheConfigError

/// Errors that can occur during Apache configuration generation.
public enum ApacheConfigError: Error, CustomStringConvertible {
    /// The generated configuration failed `apachectl configtest`.
    case validationFailed(output: String)

    /// Writing the configuration file failed.
    case writeFailed(path: String, underlying: Error)

    /// Rollback to the previous configuration also failed.
    case rollbackFailed(path: String, underlying: Error)

    /// A server site is missing its port assignment.
    case missingPort(siteName: String)

    public var description: String {
        switch self {
        case .validationFailed(let output):
            return "Apache config validation failed: \(output)"
        case .writeFailed(let path, let error):
            return "Failed to write config to '\(path)': \(error)"
        case .rollbackFailed(let path, let error):
            return "Failed to roll back config at '\(path)': \(error)"
        case .missingPort(let name):
            return "Server site '\(name)' has no port assigned"
        }
    }
}

// MARK: - ApacheConfigGenerator

/// Renders Apache configuration from a list of discovered sites.
///
/// Generates the complete `/etc/apache2/extra/custom.conf` content by
/// assembling VirtualHost blocks and path-based routing entries from
/// the site list. The generator mirrors the logic of the legacy watcher script
/// but produces config programmatically rather than via shell templates.
///
/// The component is designed for testability — filesystem writes and
/// config validation are abstracted behind the `ConfigWriter` protocol.
///
/// ```swift
/// let generator = ApacheConfigGenerator(
///     configuration: config,
///     configWriter: DefaultConfigWriter()
/// )
/// let output = try await generator.generate(sites)
/// ```
public struct ApacheConfigGenerator: Sendable {
    /// Default path for Apache custom configuration.
    public static let defaultConfigPath = "/etc/apache2/extra/custom.conf"

    /// Default path for Apache site log files.
    public static let defaultLogDirectory = "/var/log/apache2/sites"

    private let configuration: Configuration
    private let configWriter: ConfigWriter
    private let configPath: String
    private let apacheLogDirectory: String
    private let logger: Logger

    /// Creates an Apache config generator.
    ///
    /// - Parameters:
    ///   - configuration: The orchestrator configuration.
    ///   - configWriter: Writer for atomic file operations and validation.
    ///     Defaults to `DefaultConfigWriter`.
    ///   - configPath: Path to the Apache config file.
    ///     Defaults to `/etc/apache2/extra/custom.conf`.
    ///   - apacheLogDirectory: Path for Apache log files.
    ///     Defaults to `/var/log/apache2/sites`.
    ///   - logger: Logger instance.
    public init(
        configuration: Configuration,
        configWriter: ConfigWriter = DefaultConfigWriter(),
        configPath: String = ApacheConfigGenerator.defaultConfigPath,
        apacheLogDirectory: String = ApacheConfigGenerator.defaultLogDirectory,
        logger: Logger = Logger(label: "com.mac9sb.orchestrator.apache")
    ) {
        self.configuration = configuration
        self.configWriter = configWriter
        self.configPath = configPath
        self.apacheLogDirectory = apacheLogDirectory
        self.logger = logger
    }

    // MARK: - Public API

    /// Renders the full Apache configuration from the given sites.
    ///
    /// This is the pure rendering method — it produces the config string
    /// without writing to disk. Useful for previewing or testing.
    ///
    /// - Parameter sites: The discovered sites to generate config for.
    /// - Returns: The complete Apache configuration as a string.
    /// - Throws: `ApacheConfigError.missingPort` if a server site lacks
    ///   a port assignment.
    public func render(_ sites: [Site]) throws -> String {
        var sections: [String] = []

        // Header
        sections.append(renderHeader())

        // Collect path-based entries (for default VirtualHost)
        var pathEntries: [String] = []
        // Collect domain VirtualHost blocks
        var vhostBlocks: [String] = []

        for site in sites.sorted(by: { $0.name < $1.name }) {
            // Path-based entry (always generated for localhost dev access)
            let pathEntry = try renderPathEntry(for: site)
            pathEntries.append(pathEntry)

            // VirtualHost entry (for domain/subdomain access)
            let vhost = try renderVirtualHost(for: site)
            vhostBlocks.append(vhost)

            logger.debug(
                "Rendered config for site",
                metadata: ["name": "\(site.name)", "type": "\(site.type.rawValue)"]
            )
        }

        // Assemble: default VirtualHost first, then per-site VirtualHosts
        if !pathEntries.isEmpty || !vhostBlocks.isEmpty {
            sections.append(renderDefaultVirtualHost(pathEntries: pathEntries))

            for block in vhostBlocks {
                sections.append(block)
            }
        }

        return sections.joined(separator: "\n")
    }

    /// Generates the Apache config and writes it atomically to disk.
    ///
    /// Follows the same safety protocol as the legacy watcher script:
    /// 1. Render the new configuration
    /// 2. Back up the existing config (if any)
    /// 3. Write the new config atomically
    /// 4. Validate with `apachectl configtest`
    /// 5. Roll back on validation failure
    ///
    /// - Parameter sites: The discovered sites to generate config for.
    /// - Returns: The rendered configuration string.
    /// - Throws: `ApacheConfigError` if writing or validation fails.
    @discardableResult
    public func generate(_ sites: [Site]) async throws -> String {
        let config = try render(sites)

        logger.info(
            "Writing Apache config",
            metadata: [
                "path": "\(configPath)",
                "sites": "\(sites.count)",
            ]
        )

        // Read existing config for rollback
        let previousConfig = configWriter.readFile(atPath: configPath)

        // Write new config
        do {
            try configWriter.writeAtomically(config, to: configPath)
        } catch {
            throw ApacheConfigError.writeFailed(path: configPath, underlying: error)
        }

        // Validate
        let validation: ConfigValidationResult
        do {
            validation = try await configWriter.validateApacheConfig()
        } catch {
            // Validation process failed to launch — roll back
            logger.error(
                "Config validation process failed — rolling back",
                metadata: ["error": "\(error)"]
            )
            try rollback(previousConfig: previousConfig)
            throw ApacheConfigError.validationFailed(
                output: "Validation process failed: \(error)"
            )
        }

        if validation.isValid {
            logger.info(
                "Apache config written and validated",
                metadata: ["path": "\(configPath)"]
            )
            return config
        }

        // Validation failed — roll back
        logger.error(
            "Config validation failed — rolling back",
            metadata: ["output": "\(validation.output)"]
        )
        try rollback(previousConfig: previousConfig)
        throw ApacheConfigError.validationFailed(output: validation.output)
    }

    // MARK: - Header

    /// Renders the file header comment block.
    private func renderHeader() -> String {
        """
        # =============================================================================
        #  Auto-generated by orchestrator — do not edit directly.
        #
        #  Primary domain: \(configuration.primaryDomain)
        #  Routing:
        #    sites/<domain>/       → VirtualHost <domain>          (custom domain)
        #    sites/<name>/         → VirtualHost <name>.\(configuration.primaryDomain)  (subdomain)
        #    All sites             → localhost/site-name/           (path-based dev)
        # =============================================================================

        """
    }

    // MARK: - Default VirtualHost (localhost path-based)

    /// Renders the default VirtualHost containing all path-based entries.
    ///
    /// This VirtualHost is listed first so it catches localhost requests
    /// and any unmatched domains. It contains Alias/Location blocks for
    /// every site, enabling `http://localhost/site-name/` access.
    private func renderDefaultVirtualHost(pathEntries: [String]) -> String {
        var lines: [String] = []

        lines.append("# --- Default VirtualHost (localhost path-based access for all sites) ---")
        lines.append("<VirtualHost *:80>")
        lines.append("    ServerName localhost")
        lines.append("")
        lines.append("    ProxyPreserveHost On")
        lines.append("    ProxyRequests Off")
        lines.append("")
        lines.append("    # --- Global proxy headers (Cloudflare terminates TLS) ---")
        lines.append("    RequestHeader set X-Forwarded-Proto \"https\"")
        lines.append("    RequestHeader set X-Forwarded-Port \"443\"")
        lines.append("")

        for entry in pathEntries {
            lines.append(entry)
            lines.append("")
        }

        lines.append("</VirtualHost>")
        lines.append("")

        return lines.joined(separator: "\n")
    }

    // MARK: - Path-Based Entries

    /// Renders a path-based config entry for localhost dev access.
    ///
    /// Static sites get an `Alias` + `Directory` block.
    /// Server sites get a `Location` + `ProxyPass` block.
    private func renderPathEntry(for site: Site) throws -> String {
        switch site.type {
        case .static:
            return renderStaticPathEntry(for: site)
        case .server:
            return try renderServerPathEntry(for: site)
        }
    }

    /// Renders a static site's path-based Alias entry.
    ///
    /// Mirrors `static-site.conf.template`:
    /// - RedirectMatch for trailing slash normalisation
    /// - Alias mapping `/site-name/` to `.output/`
    /// - Directory block with rewrite rules for clean URLs
    private func renderStaticPathEntry(for site: Site) -> String {
        let outputDir = "\(site.path)/.output"
        let logDir = apacheLogDirectory

        return """
            # --- \(site.name) (static, served from .output) ---
            RedirectMatch 301 ^/\(site.name)$ /\(site.name)/
            Alias /\(site.name)/ "\(outputDir)/"
            <Directory "\(outputDir)">
                Options FollowSymLinks MultiViews
                AllowOverride All
                Require all granted

                RewriteEngine On
                RewriteCond %{REQUEST_FILENAME} -d
                RewriteRule ^(.+[^/])$ /\(site.name)/$1/ [R=301,L]
                RewriteCond %{REQUEST_FILENAME} -f [OR]
                RewriteCond %{REQUEST_FILENAME} -d
                RewriteRule . - [L]
                RewriteCond %{REQUEST_URI} !\\.html$ [NC]
                RewriteCond %{REQUEST_FILENAME}.html -f
                RewriteRule ^(.+)$ /\(site.name)/$1.html [L]
                RewriteRule . /\(site.name)/index.html [L]
            </Directory>
            ErrorLog  "\(logDir)/\(site.name)-error.log"
            CustomLog "\(logDir)/\(site.name)-access.log" combined
        """
    }

    /// Renders a server site's path-based Location/ProxyPass entry.
    ///
    /// Mirrors `server-site.conf.template`:
    /// - ProxyTimeout and pooling settings
    /// - Location block with ProxyPass/ProxyPassReverse
    /// - Forwarding headers for Cloudflare TLS termination
    /// - WebSocket upgrade rewrite rules
    private func renderServerPathEntry(for site: Site) throws -> String {
        guard let port = site.port else {
            throw ApacheConfigError.missingPort(siteName: site.name)
        }

        let logDir = apacheLogDirectory

        return """
            # --- \(site.name) (server binary, reverse proxy to :\(port)) ---

            # --- Proxy timeouts (tuned for dev) ---
            ProxyTimeout 300
            SetEnv proxy-initial-not-pooled 1

            <Location /\(site.name)/>
                ProxyPass        http://127.0.0.1:\(port)/
                ProxyPassReverse http://127.0.0.1:\(port)/

                # --- Forwarding headers (Cloudflare terminates TLS) ---
                RequestHeader set X-Forwarded-Proto "https"
                RequestHeader set X-Forwarded-Port "443"
                ProxyAddHeaders On

                Require all granted
            </Location>

            # --- \(site.name) WebSocket upgrade ---
            RewriteEngine On
            RewriteCond %{HTTP:Upgrade} websocket [NC]
            RewriteCond %{HTTP:Connection} upgrade [NC]
            RewriteRule ^/\(site.name)/(.*) ws://127.0.0.1:\(port)/$1 [P,L]

            ErrorLog  "\(logDir)/\(site.name)-error.log"
            CustomLog "\(logDir)/\(site.name)-access.log" combined
        """
    }

    // MARK: - Domain VirtualHost Blocks

    /// Renders a full VirtualHost block for domain/subdomain access.
    ///
    /// Static sites get a DocumentRoot VirtualHost.
    /// Server sites get a reverse-proxy VirtualHost with WebSocket support.
    private func renderVirtualHost(for site: Site) throws -> String {
        switch site.type {
        case .static:
            return renderStaticVirtualHost(for: site)
        case .server:
            return try renderServerVirtualHost(for: site)
        }
    }

    /// Renders a static site's domain VirtualHost.
    ///
    /// Mirrors `static-vhost.conf.template`:
    /// - DocumentRoot pointing to `.output/`
    /// - Directory block with rewrite rules for clean URLs
    private func renderStaticVirtualHost(for site: Site) -> String {
        let outputDir = "\(site.path)/.output"
        let logDir = apacheLogDirectory

        return """
        # --- \(site.name) (static, domain: \(site.hostname)) ---
        <VirtualHost *:80>
            ServerName \(site.hostname)
            DocumentRoot "\(outputDir)"

            <Directory "\(outputDir)">
                Options FollowSymLinks MultiViews
                AllowOverride All
                Require all granted

                RewriteEngine On
                RewriteCond %{REQUEST_FILENAME} -d
                RewriteRule ^(.+[^/])$ $1/ [R=301,L]
                RewriteCond %{REQUEST_FILENAME} -f [OR]
                RewriteCond %{REQUEST_FILENAME} -d
                RewriteRule . - [L]
                RewriteCond %{REQUEST_URI} !\\.html$ [NC]
                RewriteCond %{REQUEST_FILENAME}.html -f
                RewriteRule ^(.+)$ $1.html [L]
                RewriteRule . /index.html [L]
            </Directory>

            ErrorLog  "\(logDir)/\(site.name)-error.log"
            CustomLog "\(logDir)/\(site.name)-access.log" combined
        </VirtualHost>

        """
    }

    /// Renders a server site's domain VirtualHost.
    ///
    /// Mirrors `server-vhost.conf.template`:
    /// - ProxyPreserveHost and forwarding headers
    /// - ProxyPass/ProxyPassReverse to the assigned port
    /// - Proxy timeouts tuned for development
    /// - WebSocket upgrade support via mod_rewrite
    private func renderServerVirtualHost(for site: Site) throws -> String {
        guard let port = site.port else {
            throw ApacheConfigError.missingPort(siteName: site.name)
        }

        let logDir = apacheLogDirectory

        return """
        # --- \(site.name) (server, domain: \(site.hostname)) ---
        <VirtualHost *:80>
            ServerName \(site.hostname)

            ProxyPreserveHost On
            ProxyRequests Off

            # --- Forwarding headers (Cloudflare terminates TLS) ---
            RequestHeader set X-Forwarded-Proto "https"
            RequestHeader set X-Forwarded-Port "443"

            ProxyPass / http://127.0.0.1:\(port)/
            ProxyPassReverse / http://127.0.0.1:\(port)/
            ProxyAddHeaders On

            # --- Proxy timeouts (tuned for dev) ---
            ProxyTimeout 300
            SetEnv proxy-initial-not-pooled 1

            <Proxy *>
                Require all granted
            </Proxy>

            # --- WebSocket upgrade ---
            RewriteEngine On
            RewriteCond %{HTTP:Upgrade} websocket [NC]
            RewriteCond %{HTTP:Connection} upgrade [NC]
            RewriteRule ^/(.*) ws://127.0.0.1:\(port)/$1 [P,L]

            ErrorLog  "\(logDir)/\(site.name)-error.log"
            CustomLog "\(logDir)/\(site.name)-access.log" combined
        </VirtualHost>

        """
    }

    // MARK: - Rollback

    /// Restores the previous configuration file, or removes the broken one.
    ///
    /// Called when `apachectl configtest` fails after writing a new config.
    ///
    /// - Parameter previousConfig: The config content to restore, or `nil`
    ///   if there was no previous config (in which case the file is removed).
    private func rollback(previousConfig: String?) throws {
        if let previous = previousConfig {
            do {
                try configWriter.writeAtomically(previous, to: configPath)
                logger.info("Restored previous config", metadata: ["path": "\(configPath)"])
            } catch {
                logger.error(
                    "Rollback failed",
                    metadata: ["path": "\(configPath)", "error": "\(error)"]
                )
                throw ApacheConfigError.rollbackFailed(path: configPath, underlying: error)
            }
        } else {
            // No previous config — write an empty file to avoid leaving broken state
            do {
                try configWriter.writeAtomically(
                    "# Empty — cleared after failed validation\n",
                    to: configPath
                )
                logger.info("Cleared broken config (no previous to restore)")
            } catch {
                throw ApacheConfigError.rollbackFailed(path: configPath, underlying: error)
            }
        }
    }
}
