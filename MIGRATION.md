# Orchestrator Migration Guide

This guide documents the migration from the old script-based system to the unified Orchestrator Swift binary.

## Overview

The Orchestrator binary (`orchestrator`) replaces the following legacy shell scripts (now removed from the repo):

- `sites-watcher.sh` - Monitors sites directory for changes
- `server-manager.sh` - Manages server process lifecycle
- `restart-server.sh` - Restarts individual servers
- `db.sh` - Legacy database utilities (removed from repo)
- Launchd agents: `com.mac9sb.sites-watcher.plist`, `com.mac9sb.server-manager.plist`

## What Has Been Replaced

| Old Script/Component | New Orchestrator Component | Notes |
|----------------------|---------------------------|-------|
| `sites-watcher.sh` | `OrchestratorDaemon` + `SiteWatcher` | FSEvents-based, no polling |
| `server-manager.sh` | `ProcessSupervisor` | Native Swift process management |
| `restart-server.sh` | `orchestrator restart <site>` | Built-in subcommand |
| `db.sh` | `Database` (GRDB) | Shared SQLite state with WAL |
| `com.mac9sb.sites-watcher.plist` | `com.mac9sb.orchestrator.plist` | Single daemon for all functions |
| `com.mac9sb.server-manager.plist` | `com.mac9sb.orchestrator.plist` | Single daemon for all functions |

## Installation

### Quick Install

```bash
cd ~/Developer/tooling/orchestrator
swift build -c release
sudo .build/release/orchestrator install-daemon --replace-legacy
```

This will:

1. Build the orchestrator binary in release mode
2. Stop and remove old launchd agents
3. Install and load the new orchestrator daemon
4. Verify the installation

### Manual Install

If you need more control:

```bash
# 1. Build
cd ~/Developer/tooling/orchestrator
swift build -c release

# 2. Install/refresh the daemon
sudo .build/release/orchestrator install-daemon --replace-legacy
```

## Verification

After installation, verify everything is working:

```bash
# Check daemon is running
sudo launchctl list | grep orchestrator

# Check orchestrator status
orchestrator status

# Check logs
tail -f ~/Library/Logs/com.mac9sb/orchestrator-$(date +%Y-%m-%d).log
```

## Command Reference

The `orchestrator` CLI provides several subcommands:

### Status

```bash
orchestrator status
```
Shows all discovered sites, their types, ports, and hostnames.

### Discover

```bash
orchestrator discover
```
Scans the sites directory and shows detailed information about each site without taking action.

### Build

```bash
# Build all server sites
orchestrator build

# Build specific sites
orchestrator build site1 site2

# With custom concurrency
orchestrator build --concurrency 8
```

### Start/Stop/Restart

```bash
# Start all server processes
orchestrator start

# Stop all processes
orchestrator stop

# Restart a specific site
orchestrator restart my-site
```

### Generate Config

```bash
# Generate both Apache and cloudflared configs
orchestrator generate-config

# Dry-run (show without writing)
orchestrator generate-config --dry-run

# Generate only Apache config
orchestrator generate-config --apache-only

# Generate only cloudflared config
orchestrator generate-config --cloudflared-only
```

### Daemon

```bash
# Run in foreground (useful for debugging)
orchestrator daemon

# With custom reconcile interval (default 30 seconds)
orchestrator daemon --reconcile-interval 60

# Verbose logging
orchestrator daemon --verbose
```

### Global Options

All commands support:

```bash
# Verbose output
orchestrator status --verbose

# Show help
orchestrator --help
orchestrator build --help
```

## Logging

Orchestrator writes logs to `~/Library/Logs/com.mac9sb/`:

- `orchestrator-YYYY-MM-DD.log` - Daily log files with all daemon activity
- `orchestrator-stdout.log` - Standard output (from launchd)
- `orchestrator-stderr.log` - Standard error (from launchd)

View logs:

```bash
# Today's log
tail -f ~/Library/Logs/com.mac9sb/orchestrator-$(date +%Y-%m-%d).log

# All logs
ls -l ~/Library/Logs/com.mac9sb/

# Standard/error output
tail -f ~/Library/Logs/com.mac9sb/orchestrator-stdout.log
tail -f ~/Library/Logs/com.mac9sb/orchestrator-stderr.log
```

## Removing Old Scripts

Legacy scripts were removed from the repo. If you still have local copies from
older installs, you can delete them:

### Remove Launchd Symlinks

```bash
rm ~/Library/LaunchAgents/com.mac9sb.sites-watcher.plist
rm ~/Library/LaunchAgents/com.mac9sb.server-manager.plist
```

### Remove Old Script Files

```bash
rm -f ~/Developer/utilities/scripts/sites-watcher.sh
rm -f ~/Developer/utilities/launchd/sites-watcher.plist
rm -f ~/Developer/utilities/scripts/server-manager.sh
rm -f ~/Developer/utilities/launchd/server-manager.plist
rm -f ~/Developer/utilities/scripts/restart-server.sh
rm -f ~/Developer/utilities/scripts/db.sh
```

### Cleanup Old Logs

Old log files can be archived or removed:

```bash
# Archive old logs
mkdir -p ~/Library/Logs/com.mac9sb/archive
mv ~/Library/Logs/com.mac9sb/sites-watcher.log* ~/Library/Logs/com.mac9sb/archive/
mv ~/Library/Logs/com.mac9sb/server-manager.log* ~/Library/Logs/com.mac9sb/archive/

# Or remove if not needed
rm ~/Library/Logs/com.mac9sb/sites-watcher.log*
rm ~/Library/Logs/com.mac9sb/server-manager.log*
```

## Troubleshooting

### Daemon Won't Start

```bash
# Check launchd logs
log show --predicate 'process == "launchd"' --last 1m --info

# Check orchestrator logs
tail ~/Library/Logs/com.mac9sb/orchestrator-stderr.log

# Try running manually to see errors
cd ~/Developer/tooling/orchestrator
.build/release/orchestrator daemon --verbose
```

### Build Failing

```bash
# Build with verbose output
cd ~/Developer/tooling/orchestrator
swift build -c release -v

# Check specific site
orchestrator build my-site --verbose
```

### Apache Config Issues

```bash
# Check Apache config
sudo apachectl configtest

# Test Apache
sudo apachectl -t -D DUMP_VHOSTS

# Reload Apache manually
sudo apachectl graceful
```

### Process Not Starting

```bash
# Check if port is in use
lsof -i :8080

# Check process status
orchestrator status

# Restart specific site
orchestrator restart my-site
```

### Rollback to Old System

If you need to roll back:

```bash
# Stop orchestrator
sudo launchctl bootout system /Library/LaunchDaemons/com.mac9sb.orchestrator.plist

# Restore old launchd agents (if you backed them up)
# Or recreate them from templates
```

## Architecture

The Orchestrator consists of several Swift modules:

### OrchestratorCore

Core business logic and services:

- **Models**: `Site`, `SiteType`, `Configuration`
- **Discovery**: `SiteDiscovery`, `SiteClassifier`, `PackageParser`
- **Building**: `BuildManager`, `BuildResult`
- **Apache**: `ApacheConfigGenerator`, `ConfigWriter`
- **Services**: `ProcessSupervisor`, `HealthCheck`, `DefaultPipelineExecutor`
- **Watchers**: `FileSystemWatcher`, `SiteWatcher`, `ConfigWatcher`
- **Daemon**: `OrchestratorDaemon`, `DaemonConfiguration`, `PipelineExecutor`
- **Utilities**: `FileLogHandler`, `Shell`, `PortAllocator`

### OrchestratorCLI

Command-line interface built with ArgumentParser:

- Subcommands: `status`, `discover`, `build`, `start`, `stop`, `restart`, `generate-config`, `daemon`
- Global options: `--verbose`
- Integration with OrchestratorCore

## Development

### Building

```bash
# Debug build (faster)
swift build

# Release build (optimized)
swift build -c release

# Run tests
swift test

# Run tests with coverage
swift test --enable-code-coverage
```

### Testing

```bash
# Run all tests
swift test

# Run specific test
swift test --filter testName

# Verbose test output
swift test --verbose
```

### Documentation

```bash
# Generate documentation
swift package generate-documentation

# Preview documentation
swift package generate-documentation --disable-indexing \
  --target OrchestratorCore \
  --output-format html \
  --transform-for-static-hosting \
  --hosting-base-path OrchestratorCore \
  --output-path docs
```

## Support

For issues or questions:

1. Check logs in `~/Library/Logs/com.mac9sb/`
2. Run with `--verbose` flag for more details
3. Use `orchestrator --help` for command reference
4. Review source code in `~/Developer/tooling/orchestrator/`
