import Foundation

/// Global snapshot of Orkyn's autonomous scheduling loops and the Kill Switch state.
public struct AutonomyStatus: Codable, Equatable, Sendable {
    public let paused: Bool
    public let enabledBots: Int
    public let activePositions: Int
    public let queuedPositionEvents: Int
    public let pendingRepairs: Int
    public let pendingBotRuns: Int
}

extension ToolulaDatabase {
    static let autonomySchema = """
        ALTER TABLE agent_limits ADD COLUMN autonomy_paused INTEGER NOT NULL DEFAULT 0;
        """

    /// Shared across the desktop app, background helpers and `toolula serve`.
    public func autonomyPaused() throws -> Bool {
        try db.query("SELECT autonomy_paused FROM agent_limits WHERE id=1").first?.bool("autonomy_paused") ?? false
    }

    public func setAutonomyPaused(_ paused: Bool) throws {
        try db.run("""
            INSERT INTO agent_limits(id,capacity,autonomy_paused) VALUES (1,?,?)
            ON CONFLICT(id) DO UPDATE SET autonomy_paused=excluded.autonomy_paused
            """, [.int(Int64(AgentRuntime.defaultCapacity)), .int(paused ? 1 : 0)])
    }

    public func autonomyStatus() throws -> AutonomyStatus {
        let paused = try autonomyPaused()
        let enabledBots = Int(try db.query("SELECT COUNT(*) AS n FROM bots WHERE enabled=1").first?.int("n") ?? 0)
        let activePositions = (try? Positions(store: self).all().filter(\.active).count) ?? 0
        let queuedEvents = Int(try db.query("SELECT COUNT(*) AS n FROM position_events WHERE status='queued'").first?.int("n") ?? 0)
        let pendingRepairs = Int(try db.query("SELECT COUNT(*) AS n FROM github_repairs WHERE status IN ('pending','preparing')").first?.int("n") ?? 0)
        let pendingBotRuns = Int(try db.query("""
            SELECT COUNT(*) AS n FROM bot_runs b LEFT JOIN runtime_jobs j ON j.run_id=b.id
            WHERE b.status='queued' AND j.run_id IS NULL
            """).first?.int("n") ?? 0)
        return AutonomyStatus(
            paused: paused,
            enabledBots: enabledBots,
            activePositions: activePositions,
            queuedPositionEvents: queuedEvents,
            pendingRepairs: pendingRepairs,
            pendingBotRuns: pendingBotRuns
        )
    }
}
