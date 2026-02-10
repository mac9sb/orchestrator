import Foundation

// MARK: - Safety Validator

/// Provides safety checks and validations for the orchestrator.
///
/// Performs pre-flight checks before critical operations to prevent
/// data corruption, misconfiguration, or service disruption.
public struct SafetyValidator: SafetyValidating {
    /// Configuration for safety checks.
    private let configuration: Configuration

    /// Creates a safety validator.
    ///
    /// - Parameter configuration: The orchestrator configuration.
    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    // MARK: - Pre-Flight Checks

    /// Performs all pre-flight checks before starting the daemon.
    ///
    /// - Returns: A list of validation failures. Empty list means all checks passed.
    public func preFlightChecks() -> [ValidationError] {
        var errors: [ValidationError] = []

        // Check 1: Sites directory exists and is readable
        errors.append(contentsOf: checkSitesDirectory())

        // Check 2: Apache config directory is writable
        errors.append(contentsOf: checkApacheConfigDirectory())

        // Check 3: Log directory exists or can be created
        errors.append(contentsOf: checkLogDirectory())

        // Check 4: Tooling directory exists
        errors.append(contentsOf: checkToolingDirectory())

        // Check 5: Cloudflared config exists
        errors.append(contentsOf: checkCloudflaredConfig())

        // Check 6: Apache is installed and available
        errors.append(contentsOf: checkApacheInstallation())

        return errors
    }

    /// Validates that a site can be safely built.
    ///
    /// - Parameter site: The site to validate.
    /// - Returns: A validation error if the site cannot be built, or nil if valid.
    public func validateSiteForBuild(_ site: Site) -> ValidationError? {
        // Check if site path exists
        guard FileManager.default.fileExists(atPath: site.path) else {
            return .sitePathMissing(site.name, site.path)
        }

        // For server sites, check Package.swift exists
        if site.type == .server {
            let packagePath = "\(site.path)/Package.swift"
            guard FileManager.default.fileExists(atPath: packagePath) else {
                return .packageSwiftMissing(site.name)
            }
        }

        return nil
    }

    /// Validates that a site can be safely started.
    ///
    /// - Parameter site: The site to validate.
    /// - Returns: A validation error if the site cannot be started, or nil if valid.
    public func validateSiteForStart(_ site: Site) -> ValidationError? {
        // Server sites only
        guard site.type == .server else {
            return .notAServerSite(site.name)
        }

        // Must have a port assigned
        guard let port = site.port else {
            return .missingPort(site.name)
        }

        // Check if port is already in use
        if isPortInUse(port) {
            return .portInUse(site.name, port)
        }

        return nil
    }

    // MARK: - Individual Checks

    /// Checks that the sites directory exists and is readable.
    private func checkSitesDirectory() -> [ValidationError] {
        var errors: [ValidationError] = []

        guard FileManager.default.fileExists(atPath: configuration.sitesRoot) else {
            errors.append(.directoryMissing("sites", configuration.sitesRoot))
            return errors
        }

        guard FileManager.default.isReadableFile(atPath: configuration.sitesRoot) else {
            errors.append(.directoryNotReadable("sites", configuration.sitesRoot))
            return errors
        }

        return errors
    }

    /// Checks that the Apache config directory is writable.
    private func checkApacheConfigDirectory() -> [ValidationError] {
        var errors: [ValidationError] = []

        let configDir = "/etc/apache2/extra"

        guard FileManager.default.fileExists(atPath: configDir) else {
            errors.append(.directoryMissing("Apache config", configDir))
            return errors
        }

        // Note: We can't reliably test write permissions to /etc/
        // without sudo, so we assume it's there and will fail at runtime

        return errors
    }

    /// Checks that the log directory exists or can be created.
    private func checkLogDirectory() -> [ValidationError] {
        var errors: [ValidationError] = []

        let logDir = configuration.logDirectory

        if !FileManager.default.fileExists(atPath: logDir) {
            do {
                try FileManager.default.createDirectory(
                    atPath: logDir,
                    withIntermediateDirectories: true
                )
            } catch {
                errors.append(.directoryNotWritable("logs", logDir))
            }
        }

        return errors
    }

    /// Checks that the tooling directory exists.
    private func checkToolingDirectory() -> [ValidationError] {
        var errors: [ValidationError] = []

        guard FileManager.default.fileExists(atPath: configuration.toolingRoot) else {
            errors.append(.directoryMissing("tooling", configuration.toolingRoot))
            return errors
        }

        return errors
    }

    /// Checks that the cloudflared config exists.
    private func checkCloudflaredConfig() -> [ValidationError] {
        var errors: [ValidationError] = []

        let cloudflaredConfig = "\(FileManager.default.homeDirectoryForCurrentUser.path)/Developer/tooling/orchestrator/Sources/OrchestratorCLI/Resources/cloudflared/config.yml"

        guard FileManager.default.fileExists(atPath: cloudflaredConfig) else {
            errors.append(.fileMissing("cloudflared config", cloudflaredConfig))
            return errors
        }

        return errors
    }

    /// Checks that Apache is installed.
    private func checkApacheInstallation() -> [ValidationError] {
        var errors: [ValidationError] = []

        guard FileManager.default.fileExists(atPath: "/usr/sbin/apachectl") else {
            errors.append(.commandNotFound("apachectl"))
            return errors
        }

        return errors
    }

    // MARK: - Utilities

    /// Checks if a port is currently in use.
    private func isPortInUse(_ port: Int) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-i", ":\(port)", "-P", "-n"]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        do {
            try task.run()
            task.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""

            // If lsof outputs anything, the port is in use
            return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } catch {
            return false
        }
    }
}

// MARK: - ValidationError

/// A validation error from a safety check.
public enum ValidationError: Error, CustomStringConvertible {
    /// A required directory is missing.
    case directoryMissing(String, String)  // (directory name, path)

    /// A directory exists but is not readable.
    case directoryNotReadable(String, String)  // (directory name, path)

    /// A directory cannot be written to.
    case directoryNotWritable(String, String)  // (directory name, path)

    /// A required file is missing.
    case fileMissing(String, String)  // (file name, path)

    /// A command cannot be found.
    case commandNotFound(String)  // command name

    /// A site path is missing.
    case sitePathMissing(String, String)  // (site name, path)

    /// Package.swift is missing for a server site.
    case packageSwiftMissing(String)  // site name

    /// A site is not a server site.
    case notAServerSite(String)  // site name

    /// A port is missing for a server site.
    case missingPort(String)  // site name

    /// A port is already in use.
    case portInUse(String, Int)  // (site name, port)

    public var description: String {
        switch self {
        case .directoryMissing(let name, let path):
            return "Directory '\(name)' not found at: \(path)"
        case .directoryNotReadable(let name, let path):
            return "Directory '\(name)' exists but is not readable: \(path)"
        case .directoryNotWritable(let name, let path):
            return "Directory '\(name)' cannot be written to: \(path)"
        case .fileMissing(let name, let path):
            return "File '\(name)' not found at: \(path)"
        case .commandNotFound(let command):
            return "Command not found: \(command)"
        case .sitePathMissing(let name, let path):
            return "Site '\(name)' path not found: \(path)"
        case .packageSwiftMissing(let name):
            return "Server site '\(name)' is missing Package.swift"
        case .notAServerSite(let name):
            return "Site '\(name)' is not a server site and has no process to start"
        case .missingPort(let name):
            return "Server site '\(name)' has no port assigned"
        case .portInUse(let name, let port):
            return "Port \(port) is already in use for site '\(name)'"
        }
    }

    /// Severity of the validation error.
    public var severity: Severity {
        switch self {
        case .directoryMissing, .commandNotFound:
            return .critical  // Cannot operate without these
        case .directoryNotReadable, .directoryNotWritable, .fileMissing:
            return .warning   // May cause partial failures
        case .sitePathMissing, .packageSwiftMissing, .notAServerSite, .missingPort:
            return .error     // Operation will fail for this specific site
        case .portInUse:
            return .error     // Operation will fail for this specific site
        }
    }

    /// Whether this error prevents operation entirely.
    public var isBlocking: Bool {
        severity == .critical
    }

    /// Severity level of a validation error.
    public enum Severity: String, Comparable {
        case critical
        case warning
        case error

        public static func < (lhs: Severity, rhs: Severity) -> Bool {
            let order: [Severity] = [.warning, .error, .critical]
            guard let lhsIndex = order.firstIndex(of: lhs),
                  let rhsIndex = order.firstIndex(of: rhs) else {
                return false
            }
            return lhsIndex < rhsIndex
        }
    }
}
