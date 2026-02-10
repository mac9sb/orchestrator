import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Test Helpers

/// Creates a test configuration for cloudflared tests.
private func makeConfig(
    primaryDomain: String = "maclong.dev"
) -> Configuration {
    Configuration(
        sitesRoot: "/test/sites",
        toolingRoot: "/test/tooling",
        stateDatabase: "/test/state.db",
        logDirectory: "/test/logs",
        primaryDomain: primaryDomain
    )
}

/// Creates a static site for cloudflared tests.
private func makeStaticSite(
    name: String = "maclong.dev",
    hostname: String = "maclong.dev"
) -> Site {
    Site(
        name: name,
        type: .static,
        path: "/test/sites/\(name)",
        hostname: hostname
    )
}

/// Creates a server site for cloudflared tests.
private func makeServerSite(
    name: String = "api",
    hostname: String = "api.maclong.dev",
    port: Int = 8001
) -> Site {
    Site(
        name: name,
        type: .server,
        path: "/test/sites/\(name)",
        hostname: hostname,
        port: port,
        executableName: "App"
    )
}

/// A sample cloudflared config template with an ingress section.
private let sampleCloudflaredConfig = """
tunnel: abc123
credentials-file: {{HOME}}/.cloudflared/maclong.json

# primary-domain: maclong.dev

ingress:
  - hostname: maclong.dev
    service: http://localhost:80
  - service: http_status:404
"""

/// A cloudflared config without an ingress section.
private let configWithoutIngress = """
tunnel: abc123
credentials-file: {{HOME}}/.cloudflared/maclong.json
"""

// MARK: - Ingress Rendering

@Suite("Cloudflared Ingress Rendering")
struct IngressRenderingTests {

    @Test("Empty sites list includes primary domain and fallback")
    func emptyIngress() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let result = generator.renderIngress([])
        #expect(result.contains("hostname: maclong.dev"))
        #expect(result.contains("service: http://localhost:80"))
        #expect(result.contains("service: http_status:404"))
    }

    @Test("Subdomain sites appear in ingress")
    func subdomainSitesIncluded() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeServerSite(name: "api", hostname: "api.maclong.dev"),
            makeServerSite(name: "dashboard", hostname: "dashboard.maclong.dev", port: 8002),
        ]

        let result = generator.renderIngress(sites)
        #expect(result.contains("hostname: api.maclong.dev"))
        #expect(result.contains("hostname: dashboard.maclong.dev"))
    }

    @Test("Primary domain appears once")
    func primaryDomainOnce() {
        let config = makeConfig(primaryDomain: "maclong.dev")
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeStaticSite(name: "maclong.dev", hostname: "maclong.dev"),
        ]

        let result = generator.renderIngress(sites)
        let count = result.components(separatedBy: "\n")
            .filter { $0.contains("hostname: maclong.dev") }
            .count
        #expect(count == 1)
    }

    @Test("Custom domain site produces ingress entry pointing to localhost:80")
    func customDomainIngress() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeStaticSite(name: "cool-app.com", hostname: "cool-app.com"),
        ]

        let result = generator.renderIngress(sites)
        #expect(result.contains("hostname: cool-app.com"))
        #expect(result.contains("service: http://localhost:80"))
    }

    @Test("Hostnames are sorted after the primary domain")
    func sortedHostnames() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeStaticSite(name: "zebra.io", hostname: "zebra.io"),
            makeStaticSite(name: "alpha.com", hostname: "alpha.com"),
            makeStaticSite(name: "middle.net", hostname: "middle.net"),
        ]

        let result = generator.renderIngress(sites)
        let lines = result.components(separatedBy: "\n")
        let hostnames = lines
            .filter { $0.contains("hostname:") }
            .compactMap { line -> String? in
                let parts = line.split(separator: ":")
                return parts.count >= 2
                    ? parts[1].trimmingCharacters(in: .whitespaces)
                    : nil
            }

        #expect(hostnames.first == "maclong.dev")
        #expect(hostnames.dropFirst() == ["alpha.com", "middle.net", "zebra.io"])
    }

    @Test("Mixed sites include subdomains and custom domains")
    func mixedSites() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeStaticSite(name: "maclong.dev", hostname: "maclong.dev"),
            makeServerSite(name: "api", hostname: "api.maclong.dev"),
            makeStaticSite(name: "cool-app.com", hostname: "cool-app.com"),
            makeServerSite(name: "other.io", hostname: "other.io", port: 8003),
        ]

        let result = generator.renderIngress(sites)
        #expect(result.contains("maclong.dev"))
        #expect(result.contains("api.maclong.dev"))
        #expect(result.contains("cool-app.com"))
        #expect(result.contains("other.io"))
    }

    @Test("Server custom domain sites also point to localhost:80")
    func serverCustomDomain() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeServerSite(name: "app.example.com", hostname: "app.example.com", port: 8005),
        ]

        let result = generator.renderIngress(sites)
        #expect(result.contains("hostname: app.example.com"))
        #expect(result.contains("service: http://localhost:80"))
    }

    @Test("Ingress YAML uses correct indentation")
    func correctIndentation() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let sites = [
            makeStaticSite(name: "example.com", hostname: "example.com"),
        ]

        let result = generator.renderIngress(sites)
        let lines = result.components(separatedBy: "\n")
        #expect(lines[0] == "  - hostname: maclong.dev")
        #expect(lines[1] == "    service: http://localhost:80")
    }
}

// MARK: - Ingress Block Replacement

@Suite("Cloudflared Ingress Block Replacement")
struct IngressBlockReplacementTests {

    @Test("Replaces ingress section content")
    func replacesBlock() throws {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let newBlock = "  - hostname: example.com\n    service: http://localhost:80"
        let result = try generator.updateIngress(in: sampleCloudflaredConfig, with: newBlock)

        #expect(result.contains("- hostname: example.com"))
        #expect(!result.contains("hostname: maclong.dev"))
    }

    @Test("Preserves content before ingress")
    func preservesSurroundingContent() throws {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let newBlock = "  - hostname: test.com\n    service: http://localhost:80"
        let result = try generator.updateIngress(in: sampleCloudflaredConfig, with: newBlock)

        #expect(result.contains("tunnel: abc123"))
        #expect(result.contains("credentials-file: {{HOME}}/.cloudflared/maclong.json"))
    }

    @Test("Throws when ingress section is missing")
    func throwsOnMissingIngress() {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        #expect(throws: CloudflaredConfigError.self) {
            try generator.updateIngress(in: configWithoutIngress, with: "  - service: http_status:404")
        }
    }

    @Test("Handles empty block replacement")
    func emptyBlockReplacement() throws {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let result = try generator.updateIngress(in: sampleCloudflaredConfig, with: "  - service: http_status:404")

        #expect(result.contains("ingress:"))
        #expect(result.contains("service: http_status:404"))
    }

    @Test("Multiple custom domains produce multi-line block")
    func multiLineBlock() throws {
        let config = makeConfig()
        let generator = CloudflaredConfigGenerator(configuration: config)

        let block = [
            "  - hostname: alpha.com",
            "    service: http://localhost:80",
            "  - hostname: beta.com",
            "    service: http://localhost:80",
        ].joined(separator: "\n")

        let result = try generator.updateIngress(in: sampleCloudflaredConfig, with: block)
        #expect(result.contains("- hostname: alpha.com"))
        #expect(result.contains("- hostname: beta.com"))
    }
}

// MARK: - Generate (Side-Effecting)

@Suite("Cloudflared Config Generation")
struct CloudflaredConfigGenerationTests {

    @Test("Writes updated source when ingress changes")
    func writesUpdatedSource() throws {
        let config = makeConfig()
        let writer = MockConfigWriter(existingFiles: [
            "/test/cloudflared/config.yml": sampleCloudflaredConfig,
        ])

        let generator = CloudflaredConfigGenerator(
            configuration: config,
            configWriter: writer,
            sourceConfigPath: "/test/cloudflared/config.yml",
            destinationConfigPath: "/test/.cloudflared/config.yml"
        )

        let sites = [
            makeStaticSite(name: "example.com", hostname: "example.com"),
        ]

        try generator.generate(sites)

        // Should have 2 writes: source update + destination render
        #expect(writer.writes.count == 2)
        #expect(writer.writes[0].path == "/test/cloudflared/config.yml")
        #expect(writer.writes[0].content.contains("hostname: example.com"))
        #expect(writer.writes[1].path == "/test/.cloudflared/config.yml")
    }

    @Test("Renders {{HOME}} substitution in destination")
    func homeSubstitution() throws {
        let config = makeConfig()

        let template = """
        tunnel: abc123
        credentials-file: {{HOME}}/.cloudflared/maclong.json

        ingress:
          - hostname: maclong.dev
            service: http://localhost:80
          - service: http_status:404
        """

        let writer = MockConfigWriter(existingFiles: [
            "/test/cloudflared/config.yml": template,
        ])

        let generator = CloudflaredConfigGenerator(
            configuration: config,
            configWriter: writer,
            sourceConfigPath: "/test/cloudflared/config.yml",
            destinationConfigPath: "/test/.cloudflared/config.yml"
        )

        try generator.generate([])

        let destination = writer.writes.first { $0.path == "/test/.cloudflared/config.yml" }
        #expect(destination != nil)

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(destination!.content.contains("\(home)/.cloudflared/maclong.json"))
        #expect(!destination!.content.contains("{{HOME}}"))
    }

    @Test("Throws when source config is missing")
    func throwsOnMissingSource() {
        let config = makeConfig()
        let writer = MockConfigWriter()

        let generator = CloudflaredConfigGenerator(
            configuration: config,
            configWriter: writer,
            sourceConfigPath: "/nonexistent/config.yml",
            destinationConfigPath: "/test/.cloudflared/config.yml"
        )

        #expect(throws: CloudflaredConfigError.self) {
            try generator.generate([])
        }
    }

    @Test("Throws when source config lacks ingress section")
    func throwsOnMissingIngress() {
        let config = makeConfig()
        let writer = MockConfigWriter(existingFiles: [
            "/test/cloudflared/config.yml": configWithoutIngress,
        ])

        let generator = CloudflaredConfigGenerator(
            configuration: config,
            configWriter: writer,
            sourceConfigPath: "/test/cloudflared/config.yml",
            destinationConfigPath: "/test/.cloudflared/config.yml"
        )

        #expect(throws: CloudflaredConfigError.self) {
            try generator.generate([])
        }
    }

    @Test("Skips source write when content unchanged")
    func skipsUnchangedSource() throws {
        let config = makeConfig()

        // Source already matches the rendered ingress block
        let writer = MockConfigWriter(existingFiles: [
            "/test/cloudflared/config.yml": sampleCloudflaredConfig,
        ])

        let generator = CloudflaredConfigGenerator(
            configuration: config,
            configWriter: writer,
            sourceConfigPath: "/test/cloudflared/config.yml",
            destinationConfigPath: "/test/.cloudflared/config.yml"
        )

        try generator.generate([])

        // Only the destination render should be written (not the source)
        #expect(writer.writes.count == 1)
        #expect(writer.writes[0].path == "/test/.cloudflared/config.yml")
    }

    @Test("Propagates write error for source config")
    func propagatesSourceWriteError() {
        let config = makeConfig()

        struct WriteFailure: Error {}

        let writer = MockConfigWriter(existingFiles: [
            "/test/cloudflared/config.yml": sampleCloudflaredConfig,
        ])
        writer.writeError = WriteFailure()

        let generator = CloudflaredConfigGenerator(
            configuration: config,
            configWriter: writer,
            sourceConfigPath: "/test/cloudflared/config.yml",
            destinationConfigPath: "/test/.cloudflared/config.yml"
        )

        // This will try to write updated source (new custom domain) and fail
        let sites = [
            makeStaticSite(name: "example.com", hostname: "example.com"),
        ]

        #expect(throws: CloudflaredConfigError.self) {
            try generator.generate(sites)
        }
    }
}

// MARK: - Error Descriptions

@Suite("CloudflaredConfigError Descriptions")
struct CloudflaredConfigErrorDescriptionTests {

    @Test("missingSourceConfig includes path")
    func missingSourceConfig() {
        let error = CloudflaredConfigError.missingSourceConfig("/path/to/config.yml")
        #expect(error.description.contains("/path/to/config.yml"))
    }

    @Test("missingIngressMarkers includes path")
    func missingIngressMarkers() {
        let error = CloudflaredConfigError.missingIngressMarkers("/path/to/config.yml")
        #expect(error.description.contains("/path/to/config.yml"))
    }

    @Test("writeFailed includes path")
    func writeFailed() {
        struct TestError: Error {}
        let error = CloudflaredConfigError.writeFailed(
            path: "/path/to/config.yml",
            underlying: TestError()
        )
        #expect(error.description.contains("/path/to/config.yml"))
    }

    @Test("missingPort includes site name")
    func missingPort() {
        let error = CloudflaredConfigError.missingPort(siteName: "api")
        #expect(error.description.contains("api"))
    }
}
