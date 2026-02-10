import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - SiteWatcher Event Classification Tests

@Suite("SiteWatcher — classifyEvents")
struct SiteWatcherClassifyTests {
    private let sitesRoot = "/test/sites"

    private func makeWatcher() -> SiteWatcher {
        SiteWatcher(
            sitesRoot: sitesRoot,
            fileSystemWatcher: MockFileSystemWatcher(),
            debounceInterval: 0.01
        )
    }

    private func event(_ path: String, _ kind: FileSystemEvent.Kind) -> FileSystemEvent {
        FileSystemEvent(path: path, kind: kind)
    }

    // MARK: - Site Added / Removed

    @Test("Created directory at sites root classified as siteAdded")
    func siteAdded() {
        let watcher = makeWatcher()
        let events = [event("\(sitesRoot)/new-site", .created)]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .siteAdded(name: "new-site"))
    }

    @Test("Removed directory at sites root classified as siteRemoved")
    func siteRemoved() {
        let watcher = makeWatcher()
        let events = [event("\(sitesRoot)/old-site", .removed)]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .siteRemoved(name: "old-site"))
    }

    @Test("Renamed directory at sites root classified as siteAdded")
    func siteRenamed() {
        let watcher = makeWatcher()
        let events = [event("\(sitesRoot)/renamed-site", .renamed)]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .siteAdded(name: "renamed-site"))
    }

    @Test("Modified directory at sites root is skipped")
    func modifiedRootDir() {
        let watcher = makeWatcher()
        let events = [event("\(sitesRoot)/some-site", .modified)]

        let changes = watcher.classifyEvents(events)

        #expect(changes.isEmpty)
    }

    // MARK: - Build Output Changes

    @Test(".build/release/ paths classified as buildOutputChanged")
    func buildReleaseOutput() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/.build/release/App", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "api"))
    }

    @Test(".build/arm64-apple-macosx/release/ paths classified as buildOutputChanged")
    func buildTripleReleaseOutput() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/.build/arm64-apple-macosx/release/App", .created),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "api"))
    }

    @Test(".build/x86_64-apple-macosx/release/ paths classified as buildOutputChanged")
    func buildX86ReleaseOutput() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/.build/x86_64-apple-macosx/release/App", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "api"))
    }

    @Test(".output/ directory changes classified as buildOutputChanged")
    func staticOutputChanged() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/maclong.dev/.output/index.html", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "maclong.dev"))
    }

    @Test(".output directory itself classified as buildOutputChanged")
    func outputDirItself() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/maclong.dev/.output", .created),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "maclong.dev"))
    }

    // MARK: - Source Changes

    @Test("Intermediate .build/ paths classified as sourceChanged")
    func intermediateBuildPaths() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/.build/debug/App.o", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .sourceChanged(name: "api"))
    }

    @Test("Package.swift changes classified as sourceChanged")
    func packageSwiftChange() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/Package.swift", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .sourceChanged(name: "api"))
    }

    @Test("Package.resolved changes classified as sourceChanged")
    func packageResolvedChange() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/Package.resolved", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .sourceChanged(name: "api"))
    }

    @Test("Regular source file changes classified as sourceChanged")
    func regularSourceFile() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/Sources/App/main.swift", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .sourceChanged(name: "api"))
    }

    // MARK: - Filtering

    @Test("Hidden files at sites root are filtered out")
    func hiddenFilesFiltered() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/.DS_Store", .modified),
            event("\(sitesRoot)/.gitmodules", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.isEmpty)
    }

    @Test("Invalid site names are filtered out")
    func invalidNamesFiltered() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/site with spaces/file.txt", .modified),
            event("\(sitesRoot)/site@bad/file.txt", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.isEmpty)
    }

    @Test("Events outside sitesRoot are ignored")
    func outsideSitesRoot() {
        let watcher = makeWatcher()
        let events = [
            event("/other/path/file.txt", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.isEmpty)
    }

    // MARK: - Deduplication and Priority

    @Test("Multiple events for same site deduplicated to highest priority")
    func deduplication() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/Sources/main.swift", .modified),  // sourceChanged
            event("\(sitesRoot)/api/.build/release/App", .modified),  // buildOutputChanged
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "api"))
    }

    @Test("siteAdded has highest priority over other changes")
    func siteAddedHighestPriority() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/.build/release/App", .modified),  // buildOutputChanged
            event("\(sitesRoot)/api", .created),  // siteAdded
            event("\(sitesRoot)/api/Sources/main.swift", .modified),  // sourceChanged
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .siteAdded(name: "api"))
    }

    @Test("siteRemoved has higher priority than buildOutputChanged")
    func siteRemovedHigherThanBuild() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/.build/release/App", .modified),  // buildOutputChanged
            event("\(sitesRoot)/api", .removed),  // siteRemoved
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .siteRemoved(name: "api"))
    }

    @Test("buildOutputChanged has higher priority than sourceChanged")
    func buildOutputHigherThanSource() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/Sources/main.swift", .modified),
            event("\(sitesRoot)/api/.build/release/App", .created),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .buildOutputChanged(name: "api"))
    }

    @Test("Changes from multiple sites are all reported")
    func multipleSites() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/api/Sources/main.swift", .modified),
            event("\(sitesRoot)/dashboard/.build/release/App", .modified),
            event("\(sitesRoot)/maclong.dev/.output/index.html", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 3)
        // Sorted alphabetically by site name
        #expect(changes[0] == .sourceChanged(name: "api"))
        #expect(changes[1] == .buildOutputChanged(name: "dashboard"))
        #expect(changes[2] == .buildOutputChanged(name: "maclong.dev"))
    }

    @Test("Results are sorted alphabetically by site name")
    func sortedResults() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/zebra/file.txt", .modified),
            event("\(sitesRoot)/alpha/file.txt", .modified),
            event("\(sitesRoot)/middle/file.txt", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 3)
        #expect(changes[0] == .sourceChanged(name: "alpha"))
        #expect(changes[1] == .sourceChanged(name: "middle"))
        #expect(changes[2] == .sourceChanged(name: "zebra"))
    }

    // MARK: - Edge Cases

    @Test("Custom domain site names (with dots) are valid")
    func customDomainNames() {
        let watcher = makeWatcher()
        let events = [
            event("\(sitesRoot)/cool-app.com/Sources/main.swift", .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .sourceChanged(name: "cool-app.com"))
    }

    @Test("Sites root with trailing slash works correctly")
    func trailingSlash() {
        let watcher = SiteWatcher(
            sitesRoot: "/test/sites/",
            fileSystemWatcher: MockFileSystemWatcher(),
            debounceInterval: 0.01
        )

        let events = [
            FileSystemEvent(path: "/test/sites/api/file.txt", kind: .modified),
        ]

        let changes = watcher.classifyEvents(events)

        #expect(changes.count == 1)
        #expect(changes[0] == .sourceChanged(name: "api"))
    }

    @Test("Empty events produce empty changes")
    func emptyEvents() {
        let watcher = makeWatcher()
        let changes = watcher.classifyEvents([])
        #expect(changes.isEmpty)
    }
}

// MARK: - SiteChange Tests

@Suite("SiteChange")
struct SiteChangeTests {
    @Test("Equatable works for all variants")
    func equatable() {
        #expect(SiteChange.siteAdded(name: "a") == SiteChange.siteAdded(name: "a"))
        #expect(SiteChange.siteAdded(name: "a") != SiteChange.siteAdded(name: "b"))
        #expect(SiteChange.siteAdded(name: "a") != SiteChange.siteRemoved(name: "a"))
        #expect(SiteChange.buildOutputChanged(name: "x") == SiteChange.buildOutputChanged(name: "x"))
        #expect(SiteChange.sourceChanged(name: "y") == SiteChange.sourceChanged(name: "y"))
    }
}
