import Foundation
import Logging
import GRDB

/// SQLite database manager for orchestrator state using GRDB.
///
/// Provides type-safe access to the shared state database used across all
/// orchestrator components. Uses GRDB for battle-tested SQLite access.
///
/// The database uses WAL mode for safe concurrent access and maintains:
/// - **sites**: Discovered sites with classification and port assignment
/// - **servers**: Running server process state (PID, mtime, start time)
/// - **config**: Key-value store for global state
/// - **restart_queue**: Pending restart requests
///
/// Usage:
/// ```swift
/// let db = try Database(path: config.stateDatabase)
/// let port = try db.assignPort(for: "my-site")
/// ```
public final class Database: Sendable {
    private let dbQueue: DatabaseQueue
    private let logger: Logger
    
    /// Errors that can occur during database operations.
    public enum DatabaseError: Error, CustomStringConvertible {
        case invalidInput(String)
        case notFound(String)
        case operationFailed(String)
        
        public var description: String {
            switch self {
            case .invalidInput(let msg):
                return "Invalid input: \(msg)"
            case .notFound(let msg):
                return "Not found: \(msg)"
            case .operationFailed(let msg):
                return "Operation failed: \(msg)"
            }
        }
    }
    
    /// Creates a database instance.
    ///
    /// - Parameters:
    ///   - path: Path to the SQLite database file.
    ///   - logger: Logger for database operations.
    /// - Throws: If the database cannot be initialized.
    public init(path: String, logger: Logger = Logger(label: "com.mac9sb.orchestrator.database")) throws {
        self.logger = logger
        
        // Create directory if needed
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: nil
        )
        
        // Create database queue
        var config = GRDB.Configuration()
        config.busyMode = .timeout(5.0)
        self.dbQueue = try DatabaseQueue(path: path, configuration: config)
        
        // Initialize schema
        try initializeSchema()
        
        logger.debug("Database initialized", metadata: ["path": "\(path)"])
    }
    
    // MARK: - Schema Initialization
    
    private func initializeSchema() throws {
        try dbQueue.write { db in
            // Enable WAL mode and foreign keys
            try db.execute(sql: "PRAGMA journal_mode=WAL")
            try db.execute(sql: "PRAGMA foreign_keys=ON")
            
            // Sites table - using raw SQL for complex constraints
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS sites (
                    name TEXT PRIMARY KEY NOT NULL,
                    type TEXT NOT NULL CHECK (type IN ('static', 'server')),
                    port INTEGER,
                    updated_at TEXT NOT NULL DEFAULT (datetime('now'))
                )
            """)
            
            // Servers table
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS servers (
                    name TEXT PRIMARY KEY NOT NULL,
                    pid INTEGER NOT NULL,
                    binary_mtime INTEGER,
                    started_at INTEGER NOT NULL,
                    FOREIGN KEY (name) REFERENCES sites(name) ON DELETE CASCADE
                )
            """)
            
            // Config table
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS config (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                )
            """)
            
            // Restart queue table
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS restart_queue (
                    name TEXT PRIMARY KEY NOT NULL,
                    requested_at TEXT NOT NULL DEFAULT (datetime('now'))
                )
            """)
        }
    }
    
    // MARK: - Port Assignment
    
    private static let SERVER_PORT_START = 8000
    
    /// Get or assign a stable port for a server site.
    ///
    /// If the site already has a port, returns it. Otherwise, finds the next
    /// available port and assigns it atomically.
    ///
    /// - Parameter siteName: The site name.
    /// - Returns: The assigned port number.
    /// - Throws: If port assignment fails.
    public func assignPort(for siteName: String) throws -> Int {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        return try dbQueue.write { db in
            // Check for existing assignment
            if let existingPort = try Int.fetchOne(
                db,
                sql: "SELECT port FROM sites WHERE name = ? AND port IS NOT NULL",
                arguments: [siteName]
            ) {
                return existingPort
            }
            
            // Find next available port
            let maxPort = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(port), ?) FROM sites WHERE port IS NOT NULL",
                arguments: [Self.SERVER_PORT_START - 1]
            ) ?? (Self.SERVER_PORT_START - 1)
            
            let nextPort = maxPort + 1
            
            // Assign it atomically
            try db.execute(
                sql: """
                INSERT INTO sites (name, type, port, updated_at)
                VALUES (?, 'server', ?, datetime('now'))
                ON CONFLICT(name) DO UPDATE SET
                  port = ?,
                  updated_at = datetime('now')
                """,
                arguments: [siteName, nextPort, nextPort]
            )
            
            logger.debug("Assigned port", metadata: ["site": "\(siteName)", "port": "\(nextPort)"])
            
            return nextPort
        }
    }
    
    /// Get the port for a site without assigning one.
    ///
    /// - Parameter siteName: The site name.
    /// - Returns: The assigned port, or nil if none exists.
    /// - Throws: If the query fails.
    public func getPort(for siteName: String) throws -> Int? {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        return try dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT port FROM sites WHERE name = ? AND port IS NOT NULL",
                arguments: [siteName]
            )
        }
    }
    
    // MARK: - Site Management
    
    /// Save or update a site record.
    ///
    /// - Parameters:
    ///   - siteName: The site name.
    ///   - type: The site type (static or server).
    ///   - port: Optional port (auto-assigned for server sites if nil).
    /// - Throws: If the operation fails.
    public func saveSite(name siteName: String, type: SiteType, port: Int? = nil) throws {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        try dbQueue.write { db in
            let typeStr = type == .static ? "static" : "server"
            
            if type == .server {
                // Auto-assign port if not provided
                let assignedPort: Int
                if let port = port {
                    assignedPort = port
                } else {
                    assignedPort = try assignPort(for: siteName)
                }
                
                try db.execute(
                    sql: """
                    INSERT INTO sites (name, type, port, updated_at)
                    VALUES (?, ?, ?, datetime('now'))
                    ON CONFLICT(name) DO UPDATE SET
                      type = ?,
                      port = ?,
                      updated_at = datetime('now')
                    """,
                    arguments: [siteName, typeStr, assignedPort, typeStr, assignedPort]
                )
            } else {
                try db.execute(
                    sql: """
                    INSERT INTO sites (name, type, port, updated_at)
                    VALUES (?, ?, NULL, datetime('now'))
                    ON CONFLICT(name) DO UPDATE SET
                      type = ?,
                      port = NULL,
                      updated_at = datetime('now')
                    """,
                    arguments: [siteName, typeStr, typeStr]
                )
            }
        }
    }
    
    /// Remove a site record.
    ///
    /// - Parameter siteName: The site name.
    /// - Throws: If the operation fails.
    public func removeSite(name siteName: String) throws {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM sites WHERE name = ?", arguments: [siteName])
        }
    }
    
    /// Get all sites.
    ///
    /// - Returns: Array of site records.
    /// - Throws: If the query fails.
    public func getAllSites() throws -> [(name: String, type: SiteType, port: Int?)] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT name, type, port FROM sites ORDER BY name")
            return rows.map { row in
                let name: String = row["name"]
                let typeStr: String = row["type"]
                let type: SiteType = typeStr == "static" ? .static : .server
                let port: Int? = row["port"]
                return (name, type, port)
            }
        }
    }
    
    // MARK: - Server Process Tracking
    
    /// Record that a server process has been started.
    ///
    /// - Parameters:
    ///   - siteName: The site name.
    ///   - pid: Process ID.
    ///   - binaryMtime: Binary modification time (Unix timestamp).
    /// - Throws: If the operation fails.
    public func recordServerStart(name siteName: String, pid: Int32, binaryMtime: Int?) throws {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        try dbQueue.write { db in
            let startedAt = Int(Date().timeIntervalSince1970)
            try db.execute(
                sql: """
                INSERT INTO servers (name, pid, binary_mtime, started_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(name) DO UPDATE SET
                  pid = ?,
                  binary_mtime = ?,
                  started_at = ?
                """,
                arguments: [siteName, pid, binaryMtime, startedAt, pid, binaryMtime, startedAt]
            )
        }
    }
    
    /// Remove server process record.
    ///
    /// - Parameter siteName: The site name.
    /// - Throws: If the operation fails.
    public func removeServer(name siteName: String) throws {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM servers WHERE name = ?", arguments: [siteName])
        }
    }
    
    /// Get server process info.
    ///
    /// - Parameter siteName: The site name.
    /// - Returns: Server info (pid, binaryMtime, startedAt) or nil.
    /// - Throws: If the query fails.
    public func getServer(name siteName: String) throws -> (pid: Int32, binaryMtime: Int?, startedAt: Int)? {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        return try dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT pid, binary_mtime, started_at FROM servers WHERE name = ?",
                arguments: [siteName]
            ) else {
                return nil
            }
            
            let pid: Int32 = row["pid"]
            let binaryMtime: Int? = row["binary_mtime"]
            let startedAt: Int = row["started_at"]
            
            return (pid, binaryMtime, startedAt)
        }
    }
    
    // MARK: - Restart Queue
    
    /// Queue a site for restart.
    ///
    /// - Parameter siteName: The site name.
    /// - Throws: If the operation fails.
    public func queueRestart(for siteName: String) throws {
        guard isValidName(siteName) else {
            throw DatabaseError.invalidInput("Invalid site name: \(siteName)")
        }
        
        try dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO restart_queue (name, requested_at)
                VALUES (?, datetime('now'))
                ON CONFLICT(name) DO UPDATE SET requested_at = datetime('now')
                """,
                arguments: [siteName]
            )
        }
    }
    
    /// Get all queued restarts and clear the queue.
    ///
    /// - Returns: Array of site names to restart.
    /// - Throws: If the operation fails.
    public func dequeueRestarts() throws -> [String] {
        try dbQueue.write { db in
            let names = try String.fetchAll(
                db,
                sql: "SELECT name FROM restart_queue ORDER BY requested_at"
            )
            
            // Clear the queue
            try db.execute(sql: "DELETE FROM restart_queue")
            
            return names
        }
    }
    
    // MARK: - Config
    
    /// Set a config value.
    ///
    /// - Parameters:
    ///   - key: Config key.
    ///   - value: Config value.
    /// - Throws: If the operation fails.
    public func setConfig(key: String, value: String) throws {
        guard isValidName(key) else {
            throw DatabaseError.invalidInput("Invalid config key: \(key)")
        }
        
        try dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO config (key, value)
                VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = ?
                """,
                arguments: [key, value, value]
            )
        }
    }
    
    /// Get a config value.
    ///
    /// - Parameter key: Config key.
    /// - Returns: Config value or nil if not found.
    /// - Throws: If the query fails.
    public func getConfig(key: String) throws -> String? {
        guard isValidName(key) else {
            throw DatabaseError.invalidInput("Invalid config key: \(key)")
        }
        
        return try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM config WHERE key = ?", arguments: [key])
        }
    }
    
    // MARK: - Validation
    
    private func isValidName(_ name: String) -> Bool {
        // Only allow alphanumeric, dot, dash, underscore
        let pattern = "^[A-Za-z0-9._-]+$"
        return name.range(of: pattern, options: .regularExpression) != nil
    }
}
