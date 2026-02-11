import Foundation
import Testing

@testable import OrchestratorCore

// MARK: - Test Helpers

private func makeTemporaryDatabasePath() -> String {
    let tempDir = FileManager.default.temporaryDirectory
    let fileName = "orchestrator-db-\(UUID().uuidString).sqlite"
    return tempDir.appendingPathComponent(fileName).path
}

// MARK: - Database Tests

@Suite("Database")
struct DatabaseTests {
    @Test("assignPort returns stable values and increments")
    func assignPortStable() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        let first = try db.assignPort(for: "api")
        let second = try db.assignPort(for: "api")
        let third = try db.assignPort(for: "web")

        #expect(first == second)
        #expect(third == first + 1)
    }

    @Test("getPort returns nil when unassigned")
    func getPortMissing() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        let port = try db.getPort(for: "missing")
        #expect(port == nil)
    }

    @Test("saveSite stores static sites without ports")
    func saveStaticSite() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        try db.saveSite(name: "docs", type: .static)
        let sites = try db.getAllSites()

        #expect(sites.count == 1)
        #expect(sites[0].name == "docs")
        #expect(sites[0].type == .static)
        #expect(sites[0].port == nil)
    }

    @Test("saveSite stores server sites with explicit ports")
    func saveServerSiteWithPort() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        try db.saveSite(name: "app", type: .server, port: 9001)

        let port = try db.getPort(for: "app")
        #expect(port == 9001)
    }

    @Test("recordServerStart persists process info")
    func recordServerStart() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        try db.saveSite(name: "api", type: .server, port: 8001)
        try db.recordServerStart(name: "api", pid: 4242, binaryMtime: 123)
        let server = try db.getServer(name: "api")

        #expect(server != nil)
        #expect(server?.pid == 4242)
        #expect(server?.binaryMtime == 123)
        #expect((server?.startedAt ?? 0) > 0)

        try db.removeServer(name: "api")
        let removed = try db.getServer(name: "api")
        #expect(removed == nil)
    }

    @Test("queueRestart and dequeueRestarts return ordered names and clear queue")
    func restartQueue() async throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        try db.queueRestart(for: "alpha")
        try await Task.sleep(for: .milliseconds(10))
        try db.queueRestart(for: "beta")

        let queued = try db.dequeueRestarts()
        #expect(queued == ["alpha", "beta"])

        let empty = try db.dequeueRestarts()
        #expect(empty.isEmpty)
    }

    @Test("setConfig and getConfig store key/value")
    func configRoundTrip() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        try db.setConfig(key: "region", value: "us-east")
        let value = try db.getConfig(key: "region")

        #expect(value == "us-east")
    }

    @Test("invalid names throw errors")
    func invalidNames() throws {
        let db = try Database(path: makeTemporaryDatabasePath())

        #expect(throws: Database.DatabaseError.self) {
            try db.assignPort(for: "bad name")
        }

        #expect(throws: Database.DatabaseError.self) {
            try db.setConfig(key: "not ok", value: "value")
        }
    }
}
