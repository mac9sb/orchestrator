/// Describes how a site is served by the infrastructure.
///
/// The site type is determined by inspecting the site's directory
/// contents — the presence of a Swift package with an executable
/// target indicates a server site, while an `.output/` directory
/// indicates a static site.
public enum SiteType: String, Sendable, Equatable {
    /// A static site served directly by Apache from its `.output/` directory.
    case `static`

    /// A Swift server binary reverse-proxied through Apache.
    case server
}
