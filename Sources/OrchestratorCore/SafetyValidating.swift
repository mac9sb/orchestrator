import Foundation

/// A protocol for performing safety checks and validations.
public protocol SafetyValidating: Sendable {
    /// Performs all pre-flight checks before starting the daemon.
    ///
    /// - Returns: A list of validation failures. Empty list means all checks passed.
    func preFlightChecks() -> [ValidationError]

    /// Validates that a site can be safely built.
    ///
    /// - Parameter site: The site to validate.
    /// - Returns: A validation error if the site cannot be built, or nil if valid.
    func validateSiteForBuild(_ site: Site) -> ValidationError?

    /// Validates that a site can be safely started.
    ///
    
    /// - Parameter site: The site to validate.
    /// - Returns: A validation error if the site cannot be started, or nil if valid.
    func validateSiteForStart(_ site: Site) -> ValidationError?
}
