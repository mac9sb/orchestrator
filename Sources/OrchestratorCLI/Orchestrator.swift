import ArgumentParser
import Foundation
import Logging
import OrchestratorCore

/// The main entry point for the orchestrator CLI.
///
/// Manages site lifecycle operations including discovery, building,
/// process supervision, and infrastructure configuration.
@main
struct Orchestrator: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "orchestrator",
        abstract: "Manages site lifecycle and infrastructure configuration.",
        version: "0.1.0",
        subcommands: [
            Status.self,
            Discover.self,
            Build.self,
            Start.self,
            Stop.self,
            Restart.self,
            GenerateConfig.self,
        ],
        defaultSubcommand: Status.self
    )
}

// MARK: - Shared Options

extension Orchestrator {
    /// Common options shared across subcommands.
    struct GlobalOptions: ParsableArguments {
        @Flag(name: .shortAndLong, help: "Enable verbose logging output.")
        var verbose = false

        /// Creates a logger configured with the appropriate log level.
        func makeLogger(label: String = "com.mac9sb.orchestrator") -> Logger {
            var logger = Logger(label: label)
            logger.logLevel = verbose ? .debug : .info
            return logger
        }
    }
}

// MARK: - Status

extension Orchestrator {
    /// Displays the current status of all managed sites.
    ///
    /// Discovers sites, classifies them by type, and displays a
    /// formatted summary including hostnames, ports, and site types.
    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Display status of managed sites."
        )

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let logger = options.makeLogger()
            let config = try Configuration.load()

            let discovery = SiteDiscovery(
                configuration: config,
                logger: logger
            )

            let sites = try discovery.discoverSites()

            if sites.isEmpty {
                print("No sites discovered.")
                return
            }

            print("Orchestrator v0.1.0")
            print("Primary domain: \(config.primaryDomain)")
            print("Sites root: \(config.sitesRoot)")
            print("")

            let staticSites = sites.filter { $0.type == .static }
            let serverSites = sites.filter { $0.type == .server }

            if !staticSites.isEmpty {
                print("Static sites (\(staticSites.count)):")
                for site in staticSites {
                    print("  \(site.name) → \(site.hostname)")
                }
                print("")
            }

            if !serverSites.isEmpty {
                print("Server sites (\(serverSites.count)):")
                for site in serverSites {
                    let portInfo = site.port.map { ":\($0)" } ?? " (no port)"
                    print("  \(site.name) → \(site.hostname)\(portInfo)")
                }
                print("")
            }

            print("Total: \(sites.count) sites (\(staticSites.count) static, \(serverSites.count) server)")
        }
    }
}

// MARK: - Discover

extension Orchestrator {
    /// Scans the sites directory and displays discovered sites.
    ///
    /// Useful for verifying what the orchestrator sees without taking
    /// any action. Displays detailed classification including executable
    /// names and resolved hostnames.
    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Scan and display discovered sites without taking action."
        )

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let logger = options.makeLogger()
            let config = try Configuration.load()

            let discovery = SiteDiscovery(
                configuration: config,
                logger: logger
            )

            let sites = try discovery.discoverSites()

            if sites.isEmpty {
                print("No sites discovered in \(config.sitesRoot)")
                return
            }

            print("Discovered \(sites.count) sites in \(config.sitesRoot):")
            print("")

            for site in sites {
                print("  \(site.name)")
                print("    Type:     \(site.type.rawValue)")
                print("    Path:     \(site.path)")
                print("    Hostname: \(site.hostname)")
                if let port = site.port {
                    print("    Port:     \(port)")
                }
                if let exec = site.executableName {
                    print("    Exec:     \(exec)")
                }
                print("")
            }
        }
    }
}

// MARK: - Build

extension Orchestrator {
    /// Builds all server-type sites using `swift build -c release`.
    ///
    /// Static sites are skipped. Builds run in parallel with bounded
    /// concurrency. Results are displayed with timing information.
    struct Build: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Build all server-type sites in release mode."
        )

        @OptionGroup var options: GlobalOptions

        @Option(
            name: .shortAndLong,
            help: "Maximum number of concurrent builds."
        )
        var concurrency: Int = 4

        @Argument(help: "Specific site names to build. If omitted, builds all.")
        var sites: [String] = []

        func run() async throws {
            let logger = options.makeLogger()
            let config = try Configuration.load()

            let discovery = SiteDiscovery(
                configuration: config,
                logger: logger
            )

            var discovered = try discovery.discoverSites()

            // Filter to requested sites if specified
            if !sites.isEmpty {
                let requested = Set(sites)
                discovered = discovered.filter { requested.contains($0.name) }

                let found = Set(discovered.map(\.name))
                for name in sites where !found.contains(name) {
                    print("Warning: site '\(name)' not found")
                }
            }

            let serverSites = discovered.filter { $0.type == .server }

            if serverSites.isEmpty {
                print("No server sites to build.")
                return
            }

            print("Building \(serverSites.count) server sites (concurrency: \(concurrency))...")
            print("")

            let manager = BuildManager(
                maxConcurrency: concurrency,
                logger: logger
            )

            let results = try await manager.buildAll(discovered)

            // Display results
            for result in results {
                let icon: String
                switch result.status {
                case .success: icon = "✓"
                case .failure: icon = "✗"
                case .skipped: icon = "–"
                }

                let time = String(format: "%.1fs", result.duration)

                switch result.status {
                case .success:
                    print("  \(icon) \(result.site.name) (\(time))")
                case .failure:
                    print("  \(icon) \(result.site.name) (\(time))")
                    if !result.log.isEmpty {
                        let indented = result.log
                            .components(separatedBy: "\n")
                            .map { "      \($0)" }
                            .joined(separator: "\n")
                        print(indented)
                    }
                case .skipped:
                    if options.verbose {
                        print("  \(icon) \(result.site.name) (skipped)")
                    }
                }
            }

            print("")

            let succeeded = results.filter { $0.status == .success }.count
            let failed = results.filter { $0.status == .failure }.count
            let skipped = results.filter { $0.status == .skipped }.count

            print("Results: \(succeeded) succeeded, \(failed) failed, \(skipped) skipped")

            if failed > 0 {
                throw ExitCode.failure
            }
        }
    }
}

// MARK: - Start

extension Orchestrator {
    /// Starts all server-type site processes.
    ///
    /// Discovers sites, then launches server binaries as child processes.
    /// Static sites are skipped. The command runs in the foreground —
    /// use the daemon mode for continuous supervision.
    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Start all server-type site processes."
        )

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let logger = options.makeLogger()
            let config = try Configuration.load()

            let discovery = SiteDiscovery(
                configuration: config,
                logger: logger
            )

            let sites = try discovery.discoverSites()
            let serverSites = sites.filter { $0.type == .server }

            if serverSites.isEmpty {
                print("No server sites to start.")
                return
            }

            print("Starting \(serverSites.count) server sites...")

            let supervisor = ProcessSupervisor(logger: logger)
            let started = await supervisor.startAll(sites)

            print("")
            print("Started \(started.count)/\(serverSites.count) server sites.")

            if started.count < serverSites.count {
                let failed = Set(serverSites.map(\.name)).subtracting(started)
                for name in failed.sorted() {
                    print("  ✗ \(name) failed to start")
                }
            }

            for name in started.sorted() {
                print("  ✓ \(name)")
            }
        }
    }
}

// MARK: - Stop

extension Orchestrator {
    /// Stops all managed server processes.
    ///
    /// Sends SIGTERM to each running server process for graceful shutdown.
    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stop all managed server processes."
        )

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let logger = options.makeLogger()

            let supervisor = ProcessSupervisor(logger: logger)
            await supervisor.stopAll()

            print("All server processes stopped.")
        }
    }
}

// MARK: - Restart

extension Orchestrator {
    /// Restarts a specific site's server process.
    ///
    /// Stops the existing process (if running), resets the crash counter,
    /// and launches a fresh instance.
    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restart a specific site's server process."
        )

        @OptionGroup var options: GlobalOptions

        @Argument(help: "The site name to restart.")
        var siteName: String

        func run() async throws {
            let logger = options.makeLogger()
            let config = try Configuration.load()

            let discovery = SiteDiscovery(
                configuration: config,
                logger: logger
            )

            let sites = try discovery.discoverSites()
            guard let site = sites.first(where: { $0.name == siteName }) else {
                print("Error: site '\(siteName)' not found.")
                print("Available sites: \(sites.map(\.name).joined(separator: ", "))")
                throw ExitCode.failure
            }

            guard site.type == .server else {
                print("Error: '\(siteName)' is a static site and has no process to restart.")
                throw ExitCode.failure
            }

            let supervisor = ProcessSupervisor(logger: logger)

            // Start the site first (since this is a fresh supervisor instance,
            // we need to launch rather than restart)
            try await supervisor.restart(site)

            print("Restarted \(siteName) successfully.")
        }
    }
}

// MARK: - GenerateConfig

extension Orchestrator {
    /// Generates infrastructure configuration files.
    ///
    /// Discovers sites and generates both Apache and cloudflared
    /// configuration from the current site list. Apache config is
    /// validated with `apachectl configtest` and rolled back on failure.
    struct GenerateConfig: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "generate-config",
            abstract: "Generate Apache and cloudflared configuration."
        )

        @OptionGroup var options: GlobalOptions

        @Flag(
            name: .long,
            help: "Only render config to stdout without writing to disk."
        )
        var dryRun = false

        @Flag(
            name: .long,
            help: "Only generate Apache config (skip cloudflared)."
        )
        var apacheOnly = false

        @Flag(
            name: .long,
            help: "Only generate cloudflared config (skip Apache)."
        )
        var cloudflaredOnly = false

        func run() async throws {
            let logger = options.makeLogger()
            let config = try Configuration.load()

            let discovery = SiteDiscovery(
                configuration: config,
                logger: logger
            )

            let sites = try discovery.discoverSites()

            let generateApache = !cloudflaredOnly
            let generateCloudflared = !apacheOnly

            // Apache config
            if generateApache {
                let apacheGenerator = ApacheConfigGenerator(
                    configuration: config,
                    logger: logger
                )

                if dryRun {
                    let rendered = try apacheGenerator.render(sites)
                    print("# --- Apache Configuration (dry run) ---")
                    print(rendered)
                } else {
                    let rendered = try await apacheGenerator.generate(sites)
                    print("Apache config written and validated.")
                    if options.verbose {
                        print(rendered)
                    }
                }
            }

            // Cloudflared config
            if generateCloudflared {
                let cloudflaredGenerator = CloudflaredConfigGenerator(
                    configuration: config,
                    logger: logger
                )

                if dryRun {
                    let rendered = cloudflaredGenerator.renderIngress(sites)
                    print("# --- Cloudflared Ingress (dry run) ---")
                    print(rendered)
                } else {
                    try cloudflaredGenerator.generate(sites)
                    print("Cloudflared config generated.")
                }
            }
        }
    }
}
