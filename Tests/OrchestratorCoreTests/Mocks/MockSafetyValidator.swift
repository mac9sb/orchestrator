@testable import OrchestratorCore

// MARK: - MockSafetyValidator

/// A mock validator that always returns success for testing.
struct MockSafetyValidator: SafetyValidating, Sendable {
    let preFlightErrors: [ValidationError]
    let buildErrors: [String: ValidationError]
    let startErrors: [String: ValidationError]

    init(
        preFlightErrors: [ValidationError] = [],
        buildErrors: [String: ValidationError] = [:],
        startErrors: [String: ValidationError] = [:]
    ) {
        self.preFlightErrors = preFlightErrors
        self.buildErrors = buildErrors
        self.startErrors = startErrors
    }

    func preFlightChecks() -> [ValidationError] {
        preFlightErrors
    }

    func validateSiteForBuild(_ site: Site) -> ValidationError? {
        buildErrors[site.name]
    }

    func validateSiteForStart(_ site: Site) -> ValidationError? {
        startErrors[site.name]
    }
}
