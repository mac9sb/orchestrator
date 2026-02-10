import Foundation
import Logging

/// Port assigner backed by the SQLite database.
///
/// Implements the `PortAssigner` protocol by reading and writing port
/// assignments to the shared state database. Ensures stable port allocation
/// across daemon restarts and concurrent access.
///
/// Usage:
/// ```swift
/// let db = try Database(path: config.stateDatabase)
/// let assigner = DatabasePortAssigner(database: db)
/// let port = try assigner.assignPort(for: "my-site")
/// ```
public struct DatabasePortAssigner: PortAssigner {
    private let database: Database
    
    /// Creates a database-backed port assigner.
    ///
    /// - Parameter database: The database instance to use.
    public init(database: Database) {
        self.database = database
    }
    
    public func assignPort(for siteName: String) throws -> Int {
        try database.assignPort(for: siteName)
    }
}
