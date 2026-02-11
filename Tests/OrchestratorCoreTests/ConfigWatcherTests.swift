import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Mock ConfigWatcher Delegate

/// Records all config change notifications for assertion.
private final class MockConfigWatcherDelegate: ConfigWatcherDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _receivedChanges: [[ConfigChange]] = []

    /// All batches of changes delivered to the delegate (thread-safe).
    var receivedChanges: [[ConfigChange]] {
        lock.withLock { _receivedChanges }
    }

    /// Flattened list of all individual changes received.
    var allChanges: [ConfigChange] {
        lock.withLock { _receivedChanges.flatMap { $0 } }
    }

    func configWatcherDidDetectChanges(_ changes: [ConfigChange]) async {
        lock.withLock { _receivedChanges.append(changes) }
    }
}

// MARK: - Test Helpers

private func makeConfigWatcher(
    cloudflaredPath: String = "/test/cloudflared/config.yml",
    envPath: String = "/test/.env.local",
    fsWatcher: MockFileSystemWatcher = MockFileSystemWatcher(),
    debounce: TimeInterval = 0.05
) -> (ConfigWatcher, MockFileSystemWatcher) {
    let watcher = ConfigWatcher(
        cloudflaredConfigPath: cloudflaredPath,
        envFilePath: envPath,
        fileSystemWatcher: fsWatcher,
        debounceInterval: debounce
    )
    return (watcher, fsWatcher)
}

private func waitForCondition(
    timeout: TimeInterval = 1.0,
    pollInterval: TimeInterval = 0.02,
    _ condition: @escaping () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return
        }
        let sleepMs = Int(pollInterval * 1000)
        try await Task.sleep(for: .milliseconds(sleepMs))
    }
}

// MARK: - ConfigChange Tests

@Suite("ConfigChange")
struct ConfigChangeTests {
    @Test("Raw values match expected strings")
    func rawValues() {
        #expect(ConfigChange.cloudflaredConfig.rawValue == "cloudflaredConfig")
        #expect(ConfigChange.envFile.rawValue == "envFile")
    }
}

// MARK: - Event Filtering Tests

@Suite("ConfigWatcher — Event Filtering")
struct ConfigWatcherFilteringTests {
    @Test("Events matching cloudflared config path produce .cloudflaredConfig")
    func cloudflaredConfigEvent() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            )
        ])

        // Wait for debounce + async delivery
        try await Task.sleep(for: .milliseconds(200))

        let changes = delegate.allChanges
        #expect(changes.contains(.cloudflaredConfig))
        #expect(!changes.contains(.envFile))

        watcher.stop()
    }

    @Test("Events matching env file path produce .envFile")
    func envFileEvent() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/.env.local",
                kind: .modified
            )
        ])

        try await Task.sleep(for: .milliseconds(200))

        let changes = delegate.allChanges
        #expect(changes.contains(.envFile))
        #expect(!changes.contains(.cloudflaredConfig))

        watcher.stop()
    }

    @Test("Events not matching either path are filtered out")
    func unrelatedEventsFiltered() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(path: "/test/cloudflared/other.yml", kind: .modified),
            FileSystemEvent(path: "/test/.env.production", kind: .created),
            FileSystemEvent(path: "/unrelated/path", kind: .modified),
        ])

        try await Task.sleep(for: .milliseconds(200))

        #expect(delegate.allChanges.isEmpty)

        watcher.stop()
    }

    @Test("Both changes in one batch are both reported")
    func bothChangesReported() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            ),
            FileSystemEvent(
                path: "/test/.env.local",
                kind: .modified
            ),
        ])

        try await Task.sleep(for: .milliseconds(200))

        let changes = delegate.allChanges
        #expect(changes.contains(.cloudflaredConfig))
        #expect(changes.contains(.envFile))

        watcher.stop()
    }

    @Test("Mixed events with unrelated paths only deliver matching changes")
    func mixedEventsFilterCorrectly() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(path: "/test/cloudflared/config.yml", kind: .modified),
            FileSystemEvent(path: "/unrelated/noise.txt", kind: .created),
            FileSystemEvent(path: "/test/.env.local", kind: .modified),
            FileSystemEvent(path: "/another/noise", kind: .removed),
        ])

        try await Task.sleep(for: .milliseconds(200))

        let changes = delegate.allChanges
        #expect(changes.count == 2)
        #expect(changes.contains(.cloudflaredConfig))
        #expect(changes.contains(.envFile))

        watcher.stop()
    }
}

// MARK: - Debounce Tests

@Suite("ConfigWatcher — Debouncing")
struct ConfigWatcherDebounceTests {
    @Test("Rapid events are coalesced into a single delivery")
    func debounceCoalesces() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(
            fsWatcher: fsWatcher,
            debounce: 0.1
        )
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        // Deliver multiple rapid bursts
        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            )
        ])

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            )
        ])

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/.env.local",
                kind: .modified
            )
        ])

        // Wait for debounce to flush, then ensure no extra batches arrive.
        try await waitForCondition(timeout: 2.0) { !delegate.receivedChanges.isEmpty }
        try await Task.sleep(for: .milliseconds(300))

        // Should have received exactly one batch with both changes
        let batches = delegate.receivedChanges
        #expect(batches.count == 1)
        #expect(batches[0].contains(.cloudflaredConfig))
        #expect(batches[0].contains(.envFile))

        watcher.stop()
    }

    @Test("Duplicate change types within debounce window are deduplicated")
    func duplicatesDeduped() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(
            fsWatcher: fsWatcher,
            debounce: 0.1
        )
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        // Same file changed multiple times
        for _ in 0..<5 {
            fsWatcher.deliver([
                FileSystemEvent(
                    path: "/test/cloudflared/config.yml",
                    kind: .modified
                )
            ])
            try await Task.sleep(for: .milliseconds(10))
        }

        try await waitForCondition { !delegate.allChanges.isEmpty }

        // Should have exactly one cloudflaredConfig change
        let changes = delegate.allChanges
        #expect(changes == [.cloudflaredConfig])

        watcher.stop()
    }
}

// MARK: - Lifecycle Tests

@Suite("ConfigWatcher — Lifecycle")
struct ConfigWatcherLifecycleTests {
    @Test("Stop cancels pending debounce and clears state")
    func stopCancelsPending() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(
            fsWatcher: fsWatcher,
            debounce: 1.0  // Long debounce
        )
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            )
        ])

        // Stop before debounce fires
        watcher.stop()

        try await Task.sleep(for: .milliseconds(200))

        // No changes should have been delivered
        #expect(delegate.allChanges.isEmpty)
    }

    @Test("No delegate means changes are dropped without crash")
    func noDelegate() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        // Intentionally no delegate set

        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            )
        ])

        try await Task.sleep(for: .milliseconds(200))

        // Should not crash — just silently drop
        watcher.stop()
    }

    @Test("Changes delivered after start, not before")
    func changesOnlyAfterStart() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        // Deliver before start — handler not yet registered
        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/cloudflared/config.yml",
                kind: .modified
            )
        ])

        try await Task.sleep(for: .milliseconds(200))
        #expect(delegate.allChanges.isEmpty)

        // Now start and deliver
        try watcher.start()

        fsWatcher.deliver([
            FileSystemEvent(
                path: "/test/.env.local",
                kind: .modified
            )
        ])

        try await Task.sleep(for: .milliseconds(200))
        #expect(delegate.allChanges == [.envFile])

        watcher.stop()
    }
}

// MARK: - Change Sorting Tests

@Suite("ConfigWatcher — Change Ordering")
struct ConfigWatcherOrderingTests {
    @Test("Changes are sorted alphabetically by raw value")
    func sortedAlphabetically() async throws {
        let fsWatcher = MockFileSystemWatcher()
        let (watcher, _) = makeConfigWatcher(fsWatcher: fsWatcher)
        let delegate = MockConfigWatcherDelegate()
        watcher.delegate = delegate

        try watcher.start()

        // Deliver env first, then cloudflared
        fsWatcher.deliver([
            FileSystemEvent(path: "/test/.env.local", kind: .modified),
            FileSystemEvent(path: "/test/cloudflared/config.yml", kind: .modified),
        ])

        try await Task.sleep(for: .milliseconds(200))

        let batches = delegate.receivedChanges
        #expect(batches.count == 1)
        // "cloudflaredConfig" < "envFile" alphabetically
        #expect(batches[0] == [.cloudflaredConfig, .envFile])

        watcher.stop()
    }
}
