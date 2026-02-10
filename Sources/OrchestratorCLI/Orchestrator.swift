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
            Daemon.self,
            InstallDaemon.self,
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
        
        /// Creates a database instance and port assigner.
        func makeDatabaseComponents(
            config: Configuration,
            logger: Logger
        ) throws -> (database: Database, portAssigner: DatabasePortAssigner) {
            let database = try Database(path: config.stateDatabase, logger: logger)
            let portAssigner = DatabasePortAssigner(database: database)
            return (database, portAssigner)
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
            let (_, portAssigner) = try options.makeDatabaseComponents(config: config, logger: logger)

            let discovery = SiteDiscovery(
                configuration: config,
                portAssigner: portAssigner,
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
            let (_, portAssigner) = try options.makeDatabaseComponents(config: config, logger: logger)

            let discovery = SiteDiscovery(
                configuration: config,
                portAssigner: portAssigner,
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
            let (_, portAssigner) = try options.makeDatabaseComponents(config: config, logger: logger)

            let discovery = SiteDiscovery(
                configuration: config,
                portAssigner: portAssigner,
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
            let (_, portAssigner) = try options.makeDatabaseComponents(config: config, logger: logger)

            let discovery = SiteDiscovery(
                configuration: config,
                portAssigner: portAssigner,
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
            let (_, portAssigner) = try options.makeDatabaseComponents(config: config, logger: logger)

            let discovery = SiteDiscovery(
                configuration: config,
                portAssigner: portAssigner,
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
            let (_, portAssigner) = try options.makeDatabaseComponents(config: config, logger: logger)

            let discovery = SiteDiscovery(
                configuration: config,
                portAssigner: portAssigner,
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

// MARK: - Daemon

extension Orchestrator {
    /// Runs the orchestrator as a long-lived daemon.
    ///
    /// Performs initial reconciliation (discover → build → generate configs →
    /// start processes), then watches for filesystem changes and reconciles
    /// periodically. Shuts down gracefully on SIGINT or SIGTERM.
    ///
    /// In daemon mode, logs are written to both daily-rotated files at
    /// `~/Library/Logs/com.mac9sb/orchestrator-YYYY-MM-DD.log` and to
    /// stderr (captured by launchd).
    struct Daemon: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run the orchestrator daemon for continuous site management."
        )

        @OptionGroup var options: GlobalOptions

        @Option(
            name: .long,
            help: "Interval in seconds between periodic reconciliation checks."
        )
        var reconcileInterval: Double = 30

        @Option(help: "Override the path to the sites directory.")
        var sitesRoot: String?

        @Option(help: "Override the path to the tooling directory.")
        var toolingRoot: String?

        @Option(help: "Override the path to the state database.")
        var stateDb: String?

        @Option(help: "Override the path to the log directory.")
        var logDir: String?

        @Option(help: "Override the primary domain.")
        var primaryDomain: String?

        @Option(help: "Override the path to the cloudflared config source.")
        var cloudflaredConfig: String?

        func run() async throws {
            // Bootstrap multiplexed file + stderr logging for daemon mode
            FileLogHandler.bootstrap(logLevel: options.verbose ? .debug : .info)

            let logger = options.makeLogger()
            
            // Use command-line overrides if provided, otherwise load from default
            let config: Configuration
            if let sitesRoot, let toolingRoot, let stateDb, let logDir, let primaryDomain {
                config = Configuration(
                    sitesRoot: sitesRoot,
                    toolingRoot: toolingRoot,
                    stateDatabase: stateDb,
                    logDirectory: logDir,
                    primaryDomain: primaryDomain
                )
            } else {
                config = try Configuration.load()
            }

            logger.info(
                "Daemon starting",
                metadata: [
                    "version": "0.1.0",
                    "primaryDomain": "\(config.primaryDomain)",
                    "sitesRoot": "\(config.sitesRoot)",
                    "reconcileInterval": "\(reconcileInterval)s",
                    "logDirectory": "\(config.logDirectory)",
                ]
            )

            // Initialize database and port assigner
            let database = try Database(path: config.stateDatabase, logger: logger)
            let portAssigner = DatabasePortAssigner(database: database)

            let pipeline = DefaultPipelineExecutor(
                configuration: config,
                portAssigner: portAssigner,
                cloudflaredConfigSourcePath: cloudflaredConfig,
                logger: logger
            )

            let daemonConfig = DaemonConfiguration(
                reconcileInterval: reconcileInterval
            )

            let validator = SafetyValidator(configuration: config)

            let daemon = OrchestratorDaemon(
                configuration: config,
                daemonConfig: daemonConfig,
                pipeline: pipeline,
                validator: validator,
                logger: logger
            )

            try await daemon.run()
        }
    }
}

// MARK: - Install

extension Orchestrator {
    /// Installs or updates the launchd daemon for the orchestrator.
    ///
    /// Copies the plist from the repository into `/Library/LaunchDaemons/`,
    /// unloads any existing daemon, and loads the new one. This replaces
    /// the old `sites-watcher` and `server-manager` agents with a single
    /// unified `com.mac9sb.orchestrator` daemon.
    struct InstallDaemon: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "install-daemon",
            abstract: "Install the orchestrator launchd daemon."
        )

        @OptionGroup var options: GlobalOptions

        @Flag(
            name: .long,
            help: "Unload the agent instead of loading it."
        )
        var unload = false

        @Flag(
            name: .long,
            help: "Also unload legacy sites-watcher and server-manager agents."
        )
        var replaceLegacy = false

        func run() async throws {
            let logger = options.makeLogger()

            guard getuid() == 0 else {
                print("Error: install-daemon requires root. Run with sudo.")
                throw ExitCode.failure
            }

            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let effectiveHome = ProcessInfo.processInfo.environment["SUDO_USER"]
                .flatMap { NSHomeDirectoryForUser($0) }
                ?? home
            let agentDir = "/Library/LaunchDaemons"
            let plistName = "com.mac9sb.orchestrator.plist"
            let destination = "\(agentDir)/\(plistName)"

            let label = "com.mac9sb.orchestrator"

            if unload {
                // Unload the agent
                print("Unloading \(label)...")
                let unloadResult = try? await DefaultProcessExecutor().run(
                    executablePath: "/bin/launchctl",
                    arguments: ["bootout", "system", destination],
                    workingDirectory: effectiveHome
                )
                if let result = unloadResult, result.exitCode == 0 {
                    print("Unloaded \(label) successfully.")
                } else {
                    print("Agent was not loaded (or already unloaded).")
                }
                return
            }

            // Unload legacy agents if requested
            if replaceLegacy {
                let legacyAgents = [
                    "com.mac9sb.sites-watcher",
                    "com.mac9sb.server-manager",
                ]
                for legacyLabel in legacyAgents {
                    let legacyPath = "\(effectiveHome)/Library/LaunchAgents/\(legacyLabel).plist"
                    let fm = FileManager.default
                    guard fm.fileExists(atPath: legacyPath) else { continue }

                    print("Unloading legacy agent: \(legacyLabel)...")
                    _ = try? await DefaultProcessExecutor().run(
                        executablePath: "/bin/launchctl",
                        arguments: ["bootout", "gui/\(getuid())", legacyPath],
                        workingDirectory: effectiveHome
                    )
                    logger.info(
                        "Unloaded legacy agent",
                        metadata: ["label": "\(legacyLabel)"]
                    )
                }
            }

            // Resolve the plist source — look relative to the binary's package
            let binaryPath = CommandLine.arguments[0]
            let binaryDir = (binaryPath as NSString).deletingLastPathComponent
            // The plist lives at the package root (two levels up from .build/…/release/)
            let candidatePaths = [
                // From .build/release/ or .build/<triple>/release/
                (binaryDir as NSString)
                    .deletingLastPathComponent  // release
                    .appending("/../../\(plistName)"),
                // From repo root directly
                "\(effectiveHome)/Developer/tooling/orchestrator/Sources/OrchestratorCLI/Resources/\(plistName)",
            ]

            var sourcePath: String?
            if let bundledPath = Bundle.module.path(
                forResource: "com.mac9sb.orchestrator",
                ofType: "plist"
            ) {
                sourcePath = bundledPath
            } else {
                for candidate in candidatePaths {
                    let resolved = (candidate as NSString).standardizingPath
                    if FileManager.default.fileExists(atPath: resolved) {
                        sourcePath = resolved
                        break
                    }
                }
            }

            guard let source = sourcePath else {
                print("Error: Cannot find \(plistName) in the repository.")
                print("Searched:")
                for p in candidatePaths {
                    print("  \((p as NSString).standardizingPath)")
                }
                throw ExitCode.failure
            }

            // Unload existing agent if present
            if FileManager.default.fileExists(atPath: destination) {
                _ = try? await DefaultProcessExecutor().run(
                    executablePath: "/bin/launchctl",
                    arguments: ["bootout", "system", destination],
                    workingDirectory: home
                )
            }

            // Copy the plist
            let fm = FileManager.default
            if fm.fileExists(atPath: destination) {
                try fm.removeItem(atPath: destination)
            }
            try fm.copyItem(atPath: source, toPath: destination)

            print("Installed \(plistName) to \(agentDir)/")

            // Load the agent
            let loadResult = try await DefaultProcessExecutor().run(
                executablePath: "/bin/launchctl",
                arguments: ["bootstrap", "system", destination],
                workingDirectory: effectiveHome
            )

            if loadResult.exitCode == 0 {
                print("Loaded \(label) successfully.")
                print("")
                print("The orchestrator daemon is now running.")
                print("View logs: tail -f ~/Library/Logs/com.mac9sb/orchestrator-*.log")
            } else {
                let message = loadResult.stderr.isEmpty
                    ? loadResult.stdout
                    : loadResult.stderr
                print("Warning: launchctl bootstrap returned \(loadResult.exitCode)")
                print("  \(message.trimmingCharacters(in: .whitespacesAndNewlines))")
                print("")
                print("The plist was installed. Try: launchctl load \(destination)")
            }

            if replaceLegacy {
                print("")
                print("Legacy agents unloaded. You can now remove their plists:")
                print("  rm ~/Library/LaunchAgents/com.mac9sb.sites-watcher.plist")
                print("  rm ~/Library/LaunchAgents/com.mac9sb.server-manager.plist")
            }
        }
    }
}
