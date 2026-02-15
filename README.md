# Orchestrator

A unified Swift binary that manages the complete site lifecycle for the mac9sb development environment.

## Overview

Orchestrator replaces multiple shell scripts with a single, type-safe Swift executable that handles:

- **Site Discovery**: Automatically scans and classifies sites (static vs. server)
- **Building**: Parallel Swift package builds with concurrency control
- **Configuration**: Generates Apache and cloudflared configs with atomic writes and validation
- **Process Supervision**: Manages server processes with auto-restart and health checks
- **File Watching**: FSEvents-based monitoring for sites and config changes
- **Daemon Mode**: Long-lived process with periodic reconciliation and signal handling

## Recent Features

### Initial Release
- Core Swift package with all essential components for site lifecycle management
- Site discovery and classification
- Parallel building system
- Configuration generation for Apache and cloudflared
- Process supervision with health checks
- File system watching with FSEvents
- Comprehensive CLI interface
- Unit tests for all core components

### Phase Implementation Tracking
- Added PLAN.md documenting completed Phase 1 & 2 implementations
- Foundation & read-only parity
- Write operations & full parity

### Daemon Installation Workflow
- Implemented `install-daemon` command for automated LaunchDaemon setup
- Bundled runtime resources (configs, scripts, plists) into the package
- Replaced legacy shell scripts with single daemon

### Testing Enhancements
- Increased test coverage to ~85% across 207 tests in 51 suites
- Full test coverage for core components
- Mock implementations for testability
- Removed unused markdown files to clean up the repository

## Architecture

### Core Components

#### OrchestratorCore (Library)

**Discovery**
- `SiteDiscovery`: Scans the sites directory and classifies each site
- `SiteClassifier`: Determines if a site is static or server-based
- `PackageParser`: Extracts executable names from Package.swift

**Building**
- `BuildManager`: Parallel Swift builds with bounded concurrency
- `ProcessExecutor`: Abstraction for running shell commands

**Configuration**
- `ApacheConfigGenerator`: Generates virtual hosts with path-based routing
- `CloudflaredConfigGenerator`: Manages cloudflared tunnel ingress rules
- `ConfigWriter`: Atomic file writes with rollback on validation failure

**Process Management**
- `ProcessSupervisor`: Launches, monitors, and auto-restarts server processes
- `HealthCheck`: HTTP health checks for graceful restarts

**Watchers**
- `FileSystemWatcher`: FSEvents abstraction
- `SiteWatcher`: Monitors sites directory with debounced change classification
- `ConfigWatcher`: Monitors cloudflared config and .env.local files

**Daemon**
- `OrchestratorDaemon`: Main event loop coordinating all components
- `DaemonConfiguration`: Tunable parameters for reconciliation and debouncing
- `PipelineExecutor`: Protocol abstracting orchestration stages for testability

**Safety & Validation**
- `SafetyValidator`: Pre-flight checks for directories, commands, and ports
- `ValidationError`: Structured error reporting with severity levels

**Logging**
- `FileLogHandler`: Daily-rotated log files in `~/Library/Logs/com.mac9sb/`
- `MultiplexLogHandler`: Fans out to both file and stderr (for launchd)
- `StderrLogHandler`: Console output for daemon mode

#### OrchestratorCLI (Executable)

Command-line interface with subcommands:

- `status`: Display current site status
- `discover`: Scan and show discovered sites
- `build`: Build server sites (parallel, with progress)
- `start`: Start all server processes
- `stop`: Stop all server processes
- `restart <site>`: Restart a specific site
- `generate-config`: Generate Apache and cloudflared configs
- `daemon`: Run as long-lived daemon
- `install-daemon`: Install/update the LaunchDaemon

## Installation

### Quick Install

```bash
cd ~/Developer/tooling/orchestrator
swift build -c release
sudo .build/release/orchestrator install-daemon --replace-legacy
```

This will:
1. Build the orchestrator binary in release mode
2. Stop and remove old launchd agents (sites-watcher, server-manager)
3. Install the new orchestrator daemon
4. Verify the installation

### Manual Install

```bash
# Build
swift build -c release

# Install/refresh the LaunchDaemon
sudo .build/release/orchestrator install-daemon --replace-legacy
```

## Usage

### CLI Commands

```bash
# Show all sites and their status
orchestrator status

# Scan for sites without taking action
orchestrator discover

# Build all server sites
orchestrator build

# Build specific sites
orchestrator build api dashboard

# Start all server processes
orchestrator start

# Stop all processes
orchestrator stop

# Restart a specific site
orchestrator restart api

# Generate configs (dry-run)
orchestrator generate-config --dry-run

# Generate configs and write to disk
orchestrator generate-config

# Run as daemon (foreground for debugging)
orchestrator daemon

# Run daemon with custom reconcile interval
orchestrator daemon --reconcile-interval 60

# Verbose output for any command
orchestrator status --verbose
```

### Daemon Management

```bash
# Check if daemon is running
sudo launchctl list | grep orchestrator

# Stop daemon
sudo launchctl bootout system /Library/LaunchDaemons/com.mac9sb.orchestrator.plist

# Start daemon
sudo launchctl bootstrap system /Library/LaunchDaemons/com.mac9sb.orchestrator.plist

# View logs
tail -f ~/Library/Logs/com.mac9sb/orchestrator-$(date +%Y-%m-%d).log
tail -f ~/Library/Logs/com.mac9sb/orchestrator-stdout.log
tail -f ~/Library/Logs/com.mac9sb/orchestrator-stderr.log
```

## Development

### Building

```bash
# Debug build (fast iteration)
swift build

# Release build (optimized)
swift build -c release

# Clean build
swift package clean
swift build -c release
```

### Testing

```bash
# Run all tests
swift test

# Run with coverage
swift test --enable-code-coverage

# Run specific test suite
swift test --filter "OrchestratorDaemon"

# Run specific test
swift test --filter "OrchestratorDaemon — handleSiteChanges"

# Verbose output
swift test --verbose
```

The test suite includes:
- **207 tests** across **51 test suites**
- Unit tests for all core components
- Integration tests for daemon lifecycle
- Mock implementations for testability

### Documentation

```bash
# Generate documentation
swift package generate-documentation

# Preview documentation
open .build/documentation/OrchestratorCore/index.html
```

## Configuration

### Daemon Configuration

The daemon supports several tunable parameters via `DaemonConfiguration`:

```swift
DaemonConfiguration(
    reconcileInterval: 30,           // Seconds between periodic checks
    siteWatcherDebounce: 1.0,       // Debounce for site changes
    configWatcherDebounce: 1.0,     // Debounce for config changes
    cloudflaredConfigPath: "...",   // Path to cloudflared config
    envFilePath: "..."              // Path to .env.local
)
```

### Orchestrator Configuration

Global configuration is loaded from `Configuration.load()`:

```swift
Configuration(
    sitesRoot: "~/Developer/sites",
    toolingRoot: "~/Developer/tooling",
    stateDatabase: "~/Library/Application Support/com.mac9sb/state.db",
    logDirectory: "~/Library/Logs/com.mac9sb",
    primaryDomain: "maclong.dev"
)
```

## Daemon Lifecycle

The orchestrator daemon follows a strict lifecycle:

### Phase 0: Pre-flight Safety Checks
- Validates sites directory exists and is readable
- Checks Apache config directory is writable
- Verifies `apachectl` command is available
- Validates log directory exists

### Phase 1: Initial Reconciliation
1. **Discover**: Scan sites directory
2. **Build**: Build all server sites in parallel
3. **Generate**: Create Apache and cloudflared configs
4. **Validate**: Run `apachectl configtest`
5. **Reload**: Gracefully reload Apache
6. **Start**: Launch all server processes

### Phase 2: Watch Loop
- **Site Watcher**: Monitors `sites/` for changes
  - New sites added → full reconciliation
  - Sites removed → stop processes, regenerate config
  - Build output changed → restart process
  - Source changed → wait for build
  
- **Config Watcher**: Monitors config files
  - `.env.local` changed → regenerate all configs
  - Cloudflared template changed → regenerate cloudflared config

### Phase 3: Periodic Reconciliation
- Every 30 seconds (configurable)
- Checks for crashed processes
- Auto-restarts with exponential backoff
- Logs all reconciliation events

### Phase 4: Graceful Shutdown
- Handles SIGINT and SIGTERM
- Stops all watchers
- Terminates all managed processes
- Cleans up resources

## Path-Based Routing

The orchestrator generates Apache configuration with path-based routing for localhost development:

```
http://localhost/site-name/
```

This works for both static and server sites:

**Static sites:**
```apache
Alias /site-name/ "/path/to/sites/site-name/.output/"
```

**Server sites:**
```apache
ProxyPass /site-name/ http://localhost:8001/
ProxyPassReverse /site-name/ http://localhost:8001/
```

Each site is also accessible via its hostname:
- `api.maclong.dev` (subdomain for `sites/api/`)
- `cool-app.com` (custom domain for `sites/cool-app.com/`)

## Logging

Structured logging with daily rotation:

**File Logs:**
- `~/Library/Logs/com.mac9sb/orchestrator-YYYY-MM-DD.log`
- Automatically rotates at midnight
- Includes timestamp, log level, source, and metadata

**Launchd Logs:**
- `~/Library/Logs/com.mac9sb/orchestrator-stdout.log`
- `~/Library/Logs/com.mac9sb/orchestrator-stderr.log`
- Captured by launchd for debugging

**Log Format:**
```
[2026-02-10T01:43:21+0000] [info] [com.mac9sb.orchestrator.daemon] Orchestrator daemon starting
[2026-02-10T01:43:21+0000] [info] [com.mac9sb.orchestrator.discovery] Discovered sites (count=3)
```

## Migration from Scripts

Orchestrator replaces:

| Old Script | New Component | Notes |
|------------|---------------|-------|
| `sites-watcher.sh` | `SiteWatcher` + `OrchestratorDaemon` | FSEvents-based, no polling |
| `server-manager.sh` | `ProcessSupervisor` | Native Swift process management |
| `restart-server.sh` | `orchestrator restart` | Built-in CLI command |
| `db.sh` | `Database` (GRDB) | Shared SQLite state with WAL |
| `com.mac9sb.sites-watcher.plist` | `com.mac9sb.orchestrator.plist` | Single LaunchDaemon |
| `com.mac9sb.server-manager.plist` | `com.mac9sb.orchestrator.plist` | Single LaunchDaemon |

See [MIGRATION.md](MIGRATION.md) for detailed migration instructions.

## Implementation Status

### ✅ Phase 1: Foundation & Read-Only Parity (Complete)
- Site discovery and classification
- Parallel build manager
- Apache and cloudflared config generation (dry-run)
- Comprehensive test coverage

### ✅ Phase 2: Write Operations & Full Parity (Complete)
- Atomic config writes with validation and rollback
- Process supervision with auto-restart
- Health checks and crash detection
- File system watchers with debouncing

### ✅ Phase 3: Supervision, Integration & Runtime Replacement (Complete)
- Daemon event loop with state management
- Watchers integration (SiteWatcher, ConfigWatcher)
- Path-based routing for localhost/site-name
- Structured logging with daily rotation
- Launchd migration (single daemon replaces all scripts)
- Pre-flight safety checks
- Graceful shutdown handling

### 📋 Phase 4: Hardening, Testing & Migration Completion (In Progress)
- ✅ 207 tests passing across 51 test suites
- ✅ Full test coverage for core components
- ✅ Mock implementations for testability
- 🔄 Production validation (pending deployment)
- 🔄 Documentation completion (this README)
- 🔄 Migration guide updates

## Project Structure

```
orchestrator/
├── Package.swift               # Swift Package Manager manifest
├── README.md                   # This file
├── MIGRATION.md               # Migration guide from scripts
├── PLAN.md                    # Implementation plan
├── Sources/OrchestratorCLI/Resources/com.mac9sb.orchestrator.plist  # Launchd configuration
├── Sources/OrchestratorCLI/Resources/cloudflared/config.yml         # Cloudflared template
├── Sources/OrchestratorCLI/Resources/launchd/backup.plist           # LaunchAgents templates
├── Sources/OrchestratorCLI/Resources/launchd/cloudflared.plist
├── Sources/OrchestratorCLI/Resources/newsyslog/com.mac9sb.conf       # Log rotation template
├── Sources/OrchestratorCLI/Resources/scripts/backup.sh              # Backup script
├── Sources/
│   ├── OrchestratorCLI/       # Executable target
│   │   └── Orchestrator.swift # CLI with subcommands
│   └── OrchestratorCore/      # Library target
│       ├── ApacheConfigGenerator.swift
│       ├── BuildManager.swift
│       ├── CloudflaredConfigGenerator.swift
│       ├── ConfigWatcher.swift
│       ├── Configuration.swift
│       ├── DefaultPipelineExecutor.swift
│       ├── FileLogHandler.swift
│       ├── FileSystemWatcher.swift
│       ├── OrchestratorDaemon.swift
│       ├── ProcessSupervisor.swift
│       ├── SafetyChecks.swift
│       ├── SafetyValidating.swift
│       ├── Site.swift
│       ├── SiteDiscovery.swift
│       ├── SiteType.swift
│       └── SiteWatcher.swift
└── Tests/
    └── OrchestratorCoreTests/  # Test suite (207 tests)
        ├── ApacheConfigGeneratorTests.swift
        ├── BuildManagerTests.swift
        ├── CloudflaredConfigGeneratorTests.swift
        ├── ConfigWatcherTests.swift
        ├── OrchestratorDaemonTests.swift
        ├── ProcessSupervisorTests.swift
        ├── SiteDiscoveryTests.swift
        ├── SiteWatcherTests.swift
        └── Mocks/
            └── MockSafetyValidator.swift
```

## Dependencies

- **Swift 6.2+** (macOS 15.0+)
- **swift-argument-parser 1.0+** (Apple official)
- **swift-log 1.6+** (Apple official)

All dependencies are from Apple's official Swift packages, ensuring long-term stability and compatibility.

## Contributing

This is a personal project for the mac9sb development environment. The architecture follows these principles:

1. **Type Safety**: Leverage Swift's type system for compile-time guarantees
2. **Testability**: All components have protocol abstractions for mocking
3. **Separation of Concerns**: Clear boundaries between discovery, building, config, and supervision
4. **Error Handling**: Structured errors with meaningful messages
5. **Logging**: Comprehensive structured logging at all levels
6. **Atomicity**: Config changes are atomic (write + validate + rollback on failure)

## License

This project is part of the mac9sb personal development environment and is not licensed for public use.

## Support

For issues or questions:
1. Check logs in `~/Library/Logs/com.mac9sb/`
2. Run commands with `--verbose` for detailed output
3. Review this README and [MIGRATION.md](MIGRATION.md)
4. Check the source code (all components are documented)

---

**Phase 3 Status**: ✅ **COMPLETE** — All daemon functionality implemented and tested.
