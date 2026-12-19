import CryptoKit
import Foundation
import GRDB

/// Claude's answers and the day's call count, so nothing is asked twice and the daily limit survives restarts.
extension MailCache {
    static func createAI(_ db: Database) throws {
        try db.create(table: "aiResult") { t in
            t.column("task", .text).notNull()
            t.column("inputHash", .text).notNull()
            t.column("result", .blob).notNull()
            t.column("createdAt", .datetime).notNull()
            t.primaryKey(["task", "inputHash"])
        }
        try db.create(table: "aiUsage") { t in
            t.column("day", .text).primaryKey()
            t.column("count", .integer).notNull()
        }
    }

    static func aiHash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func aiResult(task: String, key: String) throws -> Data? {
        try writer.read { db in
            try Data.fetchOne(db, sql: "SELECT result FROM aiResult WHERE task = ? AND inputHash = ?", arguments: [task, Self.aiHash(key)])
        }
    }

    /// Stores an answer and drops answers older than 60 days.
    public func storeAIResult(_ result: Data, task: String, key: String, now: Date) throws {
        try writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO aiResult (task, inputHash, result, createdAt) VALUES (?, ?, ?, ?)",
                           arguments: [task, Self.aiHash(key), result, now])
            try db.execute(sql: "DELETE FROM aiResult WHERE createdAt < ?", arguments: [now.addingTimeInterval(-60 * 86_400)])
        }
    }

    public func aiCalls(on day: String) throws -> Int {
        try writer.read { db in try Int.fetchOne(db, sql: "SELECT count FROM aiUsage WHERE day = ?", arguments: [day]) ?? 0 }
    }

    /// Counts a call against the day unless the limit is reached; false when it is.
    public func takeAICall(on day: String, limit: Int) throws -> Bool {
        try writer.write { db in
            let count = try Int.fetchOne(db, sql: "SELECT count FROM aiUsage WHERE day = ?", arguments: [day]) ?? 0
            guard count < limit else { return false }
            try db.execute(sql: "INSERT OR REPLACE INTO aiUsage (day, count) VALUES (?, ?)", arguments: [day, count + 1])
            try db.execute(sql: "DELETE FROM aiUsage WHERE day < ?", arguments: [day])
            return true
        }
    }
}
