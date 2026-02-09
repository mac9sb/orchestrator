import Foundation

/// Represents a managed site within the development environment.
///
/// Sites are discovered from submodule directories under the sites root.
/// The directory name determines routing behavior — names containing a dot
/// are treated as custom domains, while plain names become subdomains
/// of the primary domain.
public struct Site: Sendable, Equatable {
    /// Unique identifier derived from the directory name.
    public let name: String

    /// The type of site, determining how it is served.
    public let type: SiteType

    /// Filesystem path to the site's root directory.
    public let path: String

    /// The resolved hostname for this site.
    ///
    /// For subdomain sites, this combines the name with the primary domain
    /// (e.g. `api` → `api.maclong.dev`). For custom domain sites, the
    /// directory name is used directly (e.g. `cool-app.com`).
    public let hostname: String

    /// The port assigned to this site's server process, if applicable.
    ///
    /// Only present for server-type sites that run a Swift binary.
    /// Static sites served directly by Apache have no port.
    public let port: Int?

    /// The executable target name parsed from `Package.swift`, if applicable.
    ///
    /// Present for sites that have a Swift package with an executable target.
    /// Used to locate the release binary under `.build/release/`.
    public let executableName: String?

    /// Creates a new site descriptor.
    ///
    /// - Parameters:
    ///   - name: Directory name of the site.
    ///   - type: How the site is served (static or server).
    ///   - path: Absolute filesystem path to the site root.
    ///   - hostname: The resolved hostname for routing.
    ///   - port: Assigned port for server sites, or nil for static.
    ///   - executableName: Executable target name from Package.swift, or nil.
    public init(
        name: String,
        type: SiteType,
        path: String,
        hostname: String,
        port: Int? = nil,
        executableName: String? = nil
    ) {
        self.name = name
        self.type = type
        self.path = path
        self.hostname = hostname
        self.port = port
        self.executableName = executableName
    }
}

// MARK: - CustomStringConvertible

extension Site: CustomStringConvertible {
    public var description: String {
        switch type {
        case .static:
            return "\(name) (static) → \(hostname)"
        case .server:
            let portInfo = port.map { ":\($0)" } ?? ""
            let execInfo = executableName.map { " [\($0)]" } ?? ""
            return "\(name) (server\(portInfo)\(execInfo)) → \(hostname)"
        }
    }
}
