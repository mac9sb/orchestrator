# Orchestrator

A unified Swift binary that manages the complete site lifecycle for my development environment.

## Overview

Orchestrator replaces multiple shell scripts with a single, type-safe Swift executable that handles site discovery, building, configuration generation, process supervision, and file watching. It runs as a launchd daemon with periodic reconciliation and signal handling.

## Architecture

The package is split into two targets:

- **OrchestratorCore** -- a library containing all domain logic: site discovery and classification, parallel Swift builds, Apache and cloudflared config generation with atomic writes, process supervision with health checks and auto-restart, FSEvents-based file watching, structured logging with daily rotation, and the main daemon event loop that coordinates everything.

- **OrchestratorCLI** -- the executable that exposes the library through subcommands (`status`, `discover`, `build`, `start`, `stop`, `restart`, `generate-config`, `daemon`, `install-daemon`) and bundles runtime resources like launchd plists, the cloudflared config template, the backup script, and the newsyslog config.

State is persisted in a single SQLite database (WAL mode, via GRDB) at `~/Library/Application Support/com.mac9sb/state.db`.

## Daemon Lifecycle

1. **Pre-flight** -- validates that required directories, commands, and configs exist.
2. **Initial reconciliation** -- discovers sites, builds servers in parallel, generates configs, validates with `apachectl configtest`, reloads Apache, and starts server processes.
3. **Watch loop** -- monitors `sites/` for additions, removals, and rebuilds; monitors the cloudflared template and `.env.local` for config changes. Changes trigger targeted or full reconciliation.
4. **Periodic reconciliation** -- every 30 seconds (configurable), checks for crashed processes and auto-restarts with backoff.
5. **Graceful shutdown** -- handles SIGINT/SIGTERM, stops watchers, terminates managed processes, and cleans up.

## Routing

Apache configuration is generated with both path-based and hostname-based routing:

- `http://localhost/site-name/` -- path-based access for all sites
- `site-name.maclong.dev` -- subdomain routing via cloudflared tunnel
- `custom-domain.com` -- custom domain routing for sites named with a TLD

Static sites are served via `Alias` directives; server sites are proxied to auto-assigned ports starting at 8000.

## Installation

```sh
cd ~/Developer/tooling/orchestrator
swift build -c release
.build/release/orchestrator install-daemon --replace-legacy
```

This builds the binary, removes any legacy launchd agents, and installs the orchestrator daemon.

## Usage

```sh
orchestrator status              # show all sites and their state
orchestrator build               # build all server sites
orchestrator restart <site>      # restart a specific server
orchestrator generate-config     # regenerate Apache and cloudflared configs
orchestrator daemon              # run in foreground (for debugging)
```

All commands accept `--verbose` for detailed output. `generate-config` accepts `--dry-run`.

## Daemon Management

```sh
launchctl list | grep orchestrator                   # check status
launchctl stop com.mac9sb.orchestrator               # stop
launchctl start com.mac9sb.orchestrator              # start
tail -f ~/Library/Logs/com.mac9sb/orchestrator-*.log # view logs
```

## Development

```sh
swift build            # debug build
swift build -c release # release build
swift test             # run all tests
swift test --filter "SiteDiscovery" # run specific suite
```

## Dependencies

- Swift 6.2+ (macOS 15.0+)
- [swift-argument-parser](https://github.com/apple/swift-argument-parser) 1.0+
- [swift-log](https://github.com/apple/swift-log) 1.6+
- [GRDB.swift](https://github.com/groue/GRDB.swift) 7.0+
